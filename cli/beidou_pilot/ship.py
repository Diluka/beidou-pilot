"""以精确白名单完成船票、检票和定时船安全航行事务。"""

import json
import os
import time
from collections.abc import Callable
from contextlib import AbstractContextManager
from dataclasses import dataclass
from pathlib import Path
from typing import cast

from . import dialogs
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .snapshot import collect
from .strategies import compile_strategy
from .strategy_scene import scene_context


@dataclass(frozen=True)
class ScheduledShipPolicy:
    source_map: int
    target_map: int
    ticket_npc_id: int
    gate_npc_id: int
    ticket_item_id: int
    fare: int
    ticket_lines: tuple[str, ...]
    gate_open_lines: tuple[str, ...]
    gate_closed_lines: tuple[str, ...]
    gate_rejected_lines: tuple[str, ...]
    waiting_map: int
    deck_map: int
    cabin_map: int
    cabin_portal_name: str
    cabin_portal_target_name: str
    cabin_portal_x: int
    cabin_portal_y: int


POLICIES = {
    "ellinia-orbis": ScheduledShipPolicy(
        source_map=101000300,
        target_map=200000100,
        ticket_npc_id=1032007,
        gate_npc_id=1032008,
        ticket_item_id=4031045,
        fare=5000,
        ticket_lines=(
            "你好，我负责出售前往神秘岛-天空之城的船票。前往天空",
            "之城的船每15分钟出发一次，从整点开始，票价为5000金币",
            "。你确定要购买开往天空之城的船票（一般）吗？",
        ),
        gate_open_lines=("你想去天空之城吗？",),
        gate_closed_lines=("飞往天空之城的船只已经启程，请耐心等待下一班。",),
        gate_rejected_lines=("飞往天空之城的船已经准备好起飞了，请耐心等待下一班。",),
        waiting_map=101000301,
        deck_map=200090010,
        cabin_map=200090011,
        cabin_portal_name="in00",
        cabin_portal_target_name="st01",
        cabin_portal_x=-2,
        cabin_portal_y=164,
    )
}

_GUARD_SOURCE = Path(__file__).with_name("lua") / "scheduled_ship_guard.lua"
_GUARD_PACKAGE_ROOT = "/opt/beidou-pilot/ship-guard"


def _pending_path(backend: Backend) -> Path:
    root = backend.root
    if root.parent.name == backend.instance and root.parent.parent.name == "runtime":
        return root.parent / "scheduled-ship-pending.json"
    return backend.paths.runtime_directory / "scheduled-ship-pending.json"


def _write_pending(path: Path, record: JsonObject) -> None:
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(record, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def _read_pending(path: Path) -> JsonObject:
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ClientError("ship_pending_invalid", "定时船 pending fence 无法读取；请保留现场。") from error
    if not isinstance(record, dict):
        raise ClientError("ship_pending_invalid", "定时船 pending fence 格式无效；请保留现场。")
    required_types = {
        "policy": str,
        "operation": str,
        "instance_id": str,
        "run_id": str,
        "character_id": int,
        "source_map": int,
        "target_map": int,
        "source_generation": int,
        "ticket_before": int,
        "stage": str,
    }
    if (
        record.get("protocol") != 1
        or record.get("operation") not in {"ticket", "board"}
        or any(type(record.get(key)) is not expected for key, expected in required_types.items())
    ):
        raise ClientError("ship_pending_invalid", "定时船 pending fence 缺少受支持的精确字段；请保留现场。")
    return record


def _unknown(path: Path, message: str, record: JsonObject) -> ClientError:
    return ClientError("ship_result_unknown", message, {"ship_result": "unknown", "pending": str(path), **record})


def _policy(policy_id: str) -> ScheduledShipPolicy:
    policy = POLICIES.get(policy_id)
    if policy is None:
        raise ClientError("ship_policy_unsupported", "只支持已经真实验证的定时船策略。", {"policy": policy_id})
    return policy


def _ticket_quantity(scene: JsonObject, item_id: int) -> int:
    quantity = 0
    for item in cast(list[JsonObject], scene.get("inventory", [])):
        if item.get("item_id") == item_id:
            value = item.get("quantity")
            if type(value) is not int or value < 0:
                raise ClientError("ship_inventory_unavailable", "船票数量读数无效，未发送输入。")
            quantity += value
    return quantity


def _record_ticket_before(pending: Path, record: JsonObject) -> int:
    value = record.get("ticket_before")
    if type(value) is not int or value < 1:
        raise _unknown(pending, "定时船 fence 缺少精确船票基线；请保留现场。", record)
    return value


def _require_page(
    pending: Path,
    record: JsonObject,
    raw: JsonObject,
    npc_id: int,
    dialog_type: int,
    lines: tuple[str, ...],
    message: str,
) -> None:
    if (
        raw.get("dialog_open") is not True
        or raw.get("npc_id") != npc_id
        or raw.get("dialog_type") != dialog_type
        or tuple(cast(list[str], raw.get("lines", []))) != lines
        or raw.get("choices") != []
    ):
        raise _unknown(pending, message, record)


def _reserve(path: Path, record: JsonObject) -> None:
    try:
        with path.open("x", encoding="utf-8") as handle:
            json.dump(record, handle, ensure_ascii=False)
            handle.write("\n")
    except FileExistsError as error:
        raise _unknown(path, "定时船事务同时被其他请求占用；勿重放。", record) from error


def _require_identity(pending: Path, record: JsonObject, live: JsonObject, message: str) -> JsonObject:
    character = live.get("character")
    if (
        live.get("instance_id") != record["instance_id"]
        or live.get("run_id") != record["run_id"]
        or live.get("ready") is not True
        or not isinstance(character, dict)
        or character.get("id") != record["character_id"]
    ):
        raise _unknown(pending, message, record)
    return character


def _require_npc(scene: JsonObject, npc_id: int, code: str, label: str) -> None:
    npcs = [npc for npc in cast(list[JsonObject], scene.get("npcs", [])) if npc.get("template_id") == npc_id]
    if len(npcs) != 1:
        raise ClientError(code, f"当前场景没有唯一的已验证{label}。", {"candidates": npcs})
    npc = npcs[0]
    dx, dy = npc.get("dx"), npc.get("dy")
    if (
        npc.get("visible") is not True
        or type(dx) not in (int, float)
        or type(dy) not in (int, float)
        or dx * dx + dy * dy > 10000
    ):
        raise ClientError(code, f"{label}必须在画面内且距离角色不超过100像素。", {"npc": npc})


def _guard_entry(live: JsonObject, script_id: object) -> JsonObject | None:
    if type(script_id) is not str:
        return None
    return next((item for item in live.get("scripts", []) if item.get("id") == script_id), None)


def _guard_status(live: JsonObject, script_id: object) -> str | None:
    script = _guard_entry(live, script_id)
    return cast(str | None, script.get("status") if script is not None else None)


def _require_safe_deck(pending: Path, record: JsonObject, live: JsonObject, policy: ScheduledShipPolicy) -> None:
    if live.get("map_id") != policy.deck_map:
        return
    monsters = live.get("monsters")
    if not isinstance(monsters, list) or any(
        not isinstance(monster, dict) or type(monster.get("template_id")) is not int for monster in monsters
    ):
        raise _unknown(pending, "甲板怪物观察未知，未自动移动；请保留现场。", record)
    if any(monster["template_id"] == 8150000 for monster in monsters):
        raise _unknown(pending, "甲板已经出现蝙蝠魔，未自动移动；请保留现场。", record)


def _close_rejected_gate(
    backend: Backend,
    bridge: BridgeClient,
    pending: Path,
    record: JsonObject,
    policy: ScheduledShipPolicy,
    live: JsonObject,
    scene: JsonObject,
) -> bool:
    dialog = scene.get("dialog")
    if not (
        isinstance(dialog, dict)
        and dialog.get("open") is True
        and dialog.get("npc_id") == policy.gate_npc_id
        and dialog.get("type") == 0
        and tuple(cast(list[str], dialog.get("lines", []))) == policy.gate_rejected_lines
        and dialog.get("choices") == []
    ):
        return False
    _require_identity(pending, record, live, "检票拒绝页核对时客户端或角色身份已经变化；请保留现场。")
    ticket_before = _record_ticket_before(pending, record)
    if (
        live.get("map_id") != policy.source_map
        or live.get("scene_generation") != record["source_generation"]
        or _ticket_quantity(scene, policy.ticket_item_id) != ticket_before
    ):
        raise _unknown(pending, "检票拒绝页的场景或船票结果不匹配；请保留现场。", record)
    dialogs.act(
        backend,
        "end",
        before_dispatch=lambda current: _require_page(
            pending,
            record,
            current,
            policy.gate_npc_id,
            0,
            policy.gate_rejected_lines,
            "检票拒绝页在关闭前变化；已停止点击。",
        ),
    )
    closed_live = bridge.snapshot(max_age=5)
    _require_identity(pending, record, closed_live, "关闭检票拒绝页后客户端或角色身份已经变化；请保留现场。")
    closed_scene = collect(backend, all_entities=True)
    closed_map = closed_scene.get("map")
    if (
        closed_live.get("map_id") != policy.source_map
        or closed_live.get("scene_generation") != record["source_generation"]
        or not isinstance(closed_map, dict)
        or closed_map.get("id") != policy.source_map
        or _ticket_quantity(closed_scene, policy.ticket_item_id) != ticket_before
        or cast(JsonObject, closed_scene.get("dialog", {})).get("open")
    ):
        raise _unknown(pending, "关闭检票拒绝页后的场景、窗口或船票未共同确认；请保留现场。", record)
    pending.unlink()
    return True


def _start_guard(
    backend: Backend,
    bridge: BridgeClient,
    pending: Path,
    record: JsonObject,
    policy: ScheduledShipPolicy,
    admission_control: AbstractContextManager[None] | None = None,
) -> JsonObject:
    live = bridge.snapshot(max_age=5)
    _require_identity(pending, record, live, "启动定时船安全 guard 时客户端或角色身份已经变化；勿重放检票。")
    current_map = live.get("map_id")
    if current_map not in (policy.waiting_map, policy.deck_map, policy.cabin_map):
        raise _unknown(pending, "安全 guard 只能从候船室、已验证甲板或船舱启动。", record)
    _require_safe_deck(pending, record, live, policy)
    running = [item for item in live.get("scripts", []) if item.get("status") == "running"]
    if running:
        if len(running) == 1 and running[0].get("id") == record.get("guard_script_id"):
            return running[0]
        raise _unknown(pending, "另一个 Lua 脚本正在控制角色，未启动定时船安全 guard。", record)
    try:
        source = _GUARD_SOURCE.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        raise _unknown(pending, "无法读取内置定时船安全 guard；航行 fence 已保留。", record) from error
    try:
        request = bridge.run_script(
            code=compile_strategy(
                source,
                {
                    "instance_id": record["instance_id"],
                    "character_id": record["character_id"],
                    "waiting_map": policy.waiting_map,
                    "deck_map": policy.deck_map,
                    "cabin_map": policy.cabin_map,
                    "target_map": policy.target_map,
                    "portal_name": policy.cabin_portal_name,
                    "portal_target_name": policy.cabin_portal_target_name,
                    "portal_x": policy.cabin_portal_x,
                    "portal_y": policy.cabin_portal_y,
                    "balrog_id": 8150000,
                },
                scene_context(live),
            ),
            package_root=_GUARD_PACKAGE_ROOT,
            seconds=None,
            timeout=5,
            wait_for_start=True,
            admission_control=admission_control,
        )
    except ClientError as error:
        raise _unknown(pending, "定时船安全 guard 启动失败；航行 fence 已保留。", record) from error
    script_id = request.get("script_id")
    if type(script_id) is not str or request.get("status") != "running":
        raise _unknown(pending, "定时船安全 guard 未确认启动；航行 fence 已保留。", record)
    record["guard_script_id"] = script_id
    record["stage"] = "guard_running"
    _write_pending(pending, record)
    return request


def status(backend: Backend) -> JsonObject:
    pending = _pending_path(backend)
    if not pending.exists():
        return {"status": "idle", "pending": None}
    record = _read_pending(pending)
    stage = record.get("stage")
    state = "in_progress" if stage in ("boarded", "guard_running") else "unknown"
    return {"status": state, "pending": record}


def ticket(backend: Backend, policy_id: str) -> JsonObject:
    policy = _policy(policy_id)
    pending = _pending_path(backend)
    if pending.exists():
        record = _read_pending(pending)
        if record.get("policy") != policy_id or record.get("operation") != "ticket":
            raise _unknown(pending, "已有另一项定时船事务结果未确认；请保留现场。", record)
        if record.get("stage") != "ticket_confirmation_sent":
            raise _unknown(pending, "购票对话已经开始但结果不能自动确认；请核对现场，勿重放。", record)
        mesos_before, ticket_before = record.get("mesos_before"), record.get("ticket_before")
        if type(mesos_before) is not int or type(ticket_before) is not int:
            raise _unknown(pending, "购票 fence 缺少精确票据或金币基线；请保留现场。", record)
        bridge = BridgeClient(backend.root, backend.name, backend.instance)
        live = bridge.snapshot(max_age=5)
        _require_identity(pending, record, live, "购票结果核对时客户端或角色身份已经变化；勿重放。")
        if live.get("map_id") != policy.source_map or live.get("scene_generation") != record.get("source_generation"):
            raise _unknown(pending, "购票结果核对时地图或场景代次已经变化；勿重放。", record)
        scene = collect(backend, all_entities=True)
        character = scene.get("character")
        map_info = scene.get("map")
        if (
            isinstance(character, dict)
            and isinstance(map_info, dict)
            and character.get("id") == record.get("character_id")
            and map_info.get("id") == policy.source_map
            and character.get("mesos") == mesos_before - policy.fare
            and _ticket_quantity(scene, policy.ticket_item_id) == ticket_before + 1
            and not cast(JsonObject, scene.get("dialog", {})).get("open")
        ):
            pending.unlink()
            return {
                "status": "ticket_purchased",
                "policy": policy_id,
                "ticket_item_id": policy.ticket_item_id,
                "ticket_before": ticket_before,
                "ticket_after": ticket_before + 1,
                "mesos_before": mesos_before,
                "mesos_after": mesos_before - policy.fare,
                "fare": policy.fare,
                "reconciled": True,
            }
        raise _unknown(pending, "购票确认后的票据或金币结果未知；勿重放。", record)

    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    live = bridge.snapshot()
    require_input_idle(bridge, live["instance_id"], live["run_id"])
    scene = collect(backend, all_entities=True)
    character = scene.get("character")
    native_character = live.get("character")
    if live.get("ready") is not True or live.get("map_id") != policy.source_map:
        raise ClientError("ship_source_mismatch", "当前地图不匹配定时船策略，未点击售票员。")
    if (
        not isinstance(character, dict)
        or not isinstance(native_character, dict)
        or character.get("id") != native_character.get("id")
    ):
        raise ClientError("ship_identity_unavailable", "角色身份无法用于定时船事务。")
    mesos = character.get("mesos")
    if type(mesos) is not int or mesos < policy.fare:
        raise ClientError("ship_fare_unavailable", "金币不足或读数未知，未点击售票员。")
    quantity = _ticket_quantity(scene, policy.ticket_item_id)
    if quantity != 0:
        raise ClientError("ship_ticket_already_present", "首版策略只在没有同类船票时购买一张，未发送输入。")
    inventory = backend.read("inventory", "--type", "4")
    capacities = inventory.get("capacities")
    capacity = capacities.get("4") if isinstance(capacities, dict) else None
    occupied = len(
        {
            slot
            for item in cast(list[JsonObject], inventory.get("items", []))
            if type(slot := item.get("slot")) is int and slot > 0
        }
    )
    if inventory.get("checksums_valid") is not True or type(capacity) is not int or occupied >= capacity:
        raise ClientError("ship_ticket_space_unavailable", "其他栏容量未知或已满，未点击售票员。")
    if cast(JsonObject, scene["dialog"]).get("open") or backend.read("shop").get("open"):
        raise ClientError("ship_window_blocked", "已有对话或商店窗口，未点击售票员。")
    _require_npc(scene, policy.ticket_npc_id, "ship_ticket_npc_unavailable", "售票员")

    record: JsonObject = {
        "protocol": 1,
        "policy": policy_id,
        "operation": "ticket",
        "instance_id": live["instance_id"],
        "run_id": live["run_id"],
        "character_id": character["id"],
        "source_map": policy.source_map,
        "target_map": policy.target_map,
        "source_generation": live["scene_generation"],
        "ticket_item_id": policy.ticket_item_id,
        "ticket_before": quantity,
        "mesos_before": mesos,
        "fare": policy.fare,
        "stage": "ticket_reserved",
    }
    reserved = False

    def reserve() -> None:
        nonlocal reserved
        _reserve(pending, record)
        reserved = True

    dialogs.talk(backend, str(policy.ticket_npc_id), before_dispatch=reserve)
    if not reserved:
        raise ClientError("ship_window_changed", "售票窗口在首次点击前已变化，未继续事务。")
    record["stage"] = "ticket_npc_opened"
    _write_pending(pending, record)
    _require_page(
        pending,
        record,
        backend.read("dialog"),
        policy.ticket_npc_id,
        1,
        policy.ticket_lines,
        "购票确认页与白名单不匹配；已停止点击。",
    )
    require_input_idle(bridge, record["instance_id"], record["run_id"])
    final = bridge.snapshot()
    _require_identity(pending, record, final, "购票确认前客户端或角色身份已经变化；已停止点击。")
    wallet = collect(backend, all_entities=True)
    wallet_character = wallet.get("character")
    if (
        final.get("map_id") != policy.source_map
        or final.get("scene_generation") != record["source_generation"]
        or not isinstance(wallet_character, dict)
        or wallet_character.get("id") != record["character_id"]
        or wallet_character.get("mesos") != mesos
        or _ticket_quantity(wallet, policy.ticket_item_id) != quantity
    ):
        raise _unknown(pending, "购票最终确认前场景、票据或金币已经变化；已停止点击。", record)
    record["stage"] = "ticket_confirmation_sent"
    _write_pending(pending, record)
    dialogs.act(
        backend,
        "yes",
        before_dispatch=lambda raw: _require_page(
            pending,
            record,
            raw,
            policy.ticket_npc_id,
            1,
            policy.ticket_lines,
            "购票确认页在最终点击前已变化；已停止点击。",
        ),
    )

    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        current = bridge.snapshot(max_age=5)
        _require_identity(pending, record, current, "购票结果观察期间客户端或角色身份已经变化；勿重放。")
        if current.get("map_id") != policy.source_map or current.get("scene_generation") != record["source_generation"]:
            raise _unknown(pending, "购票后地图或场景代次意外变化；勿重放。", record)
        result = collect(backend, all_entities=True)
        result_character = result.get("character")
        result_map = result.get("map")
        if (
            isinstance(result_character, dict)
            and isinstance(result_map, dict)
            and result_character.get("id") == record["character_id"]
            and result_map.get("id") == policy.source_map
            and result_character.get("mesos") == mesos - policy.fare
            and _ticket_quantity(result, policy.ticket_item_id) == quantity + 1
            and not cast(JsonObject, result.get("dialog", {})).get("open")
        ):
            pending.unlink()
            return {
                "status": "ticket_purchased",
                "policy": policy_id,
                "ticket_item_id": policy.ticket_item_id,
                "ticket_before": quantity,
                "ticket_after": quantity + 1,
                "mesos_before": mesos,
                "mesos_after": mesos - policy.fare,
                "fare": policy.fare,
                "reconciled": False,
            }
        time.sleep(0.05)
    raise _unknown(pending, "购票确认后未观察到确定的票据与金币结果；勿重放。", record)


def board(backend: Backend, policy_id: str) -> JsonObject:
    policy = _policy(policy_id)
    pending = _pending_path(backend)
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    if pending.exists():
        record = _read_pending(pending)
        if record.get("policy") != policy_id or record.get("operation") != "board":
            raise _unknown(pending, "已有另一项定时船事务结果未确认；请保留现场。", record)
        if record.get("stage") not in ("gate_confirmation_sent", "boarded", "guard_running"):
            raise _unknown(pending, "检票对话已经开始但结果不能自动确认；请核对现场，勿重放。", record)
        live = bridge.snapshot(max_age=5)
        _require_identity(pending, record, live, "检票结果核对时客户端或角色身份已经变化；勿重放。")
        if live.get("map_id") == policy.target_map:
            return {"status": "arrived_unreconciled", "policy": policy_id, "pending": record}
        if live.get("map_id") == policy.source_map:
            scene = collect(backend, all_entities=True)
            if record.get("stage") == "gate_confirmation_sent" and _close_rejected_gate(
                backend, bridge, pending, record, policy, live, scene
            ):
                return {"status": "boarding_unavailable", "policy": policy_id, "ticket_retained": True}
            raise _unknown(pending, "检票确认后的源图结果不属于已验证拒绝页；勿重放。", record)
        if live.get("map_id") not in (policy.waiting_map, policy.deck_map, policy.cabin_map):
            raise _unknown(pending, "检票后没有观察到允许的候船或航行地图；勿重放。", record)
        scene = collect(backend, all_entities=True)
        ticket_before = _record_ticket_before(pending, record)
        if _ticket_quantity(scene, policy.ticket_item_id) != ticket_before - 1:
            raise _unknown(pending, "检票后的船票消耗尚未确认；勿重放。", record)
        if record.get("stage") == "gate_confirmation_sent":
            record["stage"] = "boarded"
            record["boarding_generation"] = live["scene_generation"]
            _write_pending(pending, record)
        guard = _start_guard(backend, bridge, pending, record, policy)
        return {
            "status": "boarded",
            "policy": policy_id,
            "map_id": live["map_id"],
            "scene_generation": live["scene_generation"],
            "guard_script_id": guard.get("script_id", guard.get("id")),
            "reconciled": True,
        }

    live = bridge.snapshot()
    require_input_idle(bridge, live["instance_id"], live["run_id"])
    scene = collect(backend, all_entities=True)
    character = scene.get("character")
    native_character = live.get("character")
    if live.get("ready") is not True or live.get("map_id") != policy.source_map:
        raise ClientError("ship_source_mismatch", "当前地图不匹配定时船策略，未点击检票员。")
    if (
        not isinstance(character, dict)
        or not isinstance(native_character, dict)
        or character.get("id") != native_character.get("id")
    ):
        raise ClientError("ship_identity_unavailable", "角色身份无法用于定时船事务。")
    quantity = _ticket_quantity(scene, policy.ticket_item_id)
    if quantity != 1:
        raise ClientError("ship_ticket_required", "首版策略要求恰有一张绑定船票，未点击检票员。")
    if cast(JsonObject, scene["dialog"]).get("open") or backend.read("shop").get("open"):
        raise ClientError("ship_window_blocked", "已有对话或商店窗口，未点击检票员。")
    _require_npc(scene, policy.gate_npc_id, "ship_gate_npc_unavailable", "检票员")

    record: JsonObject = {
        "protocol": 1,
        "policy": policy_id,
        "operation": "board",
        "instance_id": live["instance_id"],
        "run_id": live["run_id"],
        "character_id": character["id"],
        "source_map": policy.source_map,
        "target_map": policy.target_map,
        "source_generation": live["scene_generation"],
        "ticket_item_id": policy.ticket_item_id,
        "ticket_before": quantity,
        "allowed_maps": [policy.waiting_map, policy.deck_map, policy.cabin_map, policy.target_map],
        "stage": "gate_reserved",
    }
    reserved = False

    def reserve() -> None:
        nonlocal reserved
        _reserve(pending, record)
        reserved = True

    dialogs.talk(backend, str(policy.gate_npc_id), before_dispatch=reserve)
    if not reserved:
        raise ClientError("ship_window_changed", "检票窗口在首次点击前已变化，未继续事务。")
    record["stage"] = "gate_npc_opened"
    _write_pending(pending, record)
    raw = backend.read("dialog")
    if (
        raw.get("dialog_open") is True
        and raw.get("npc_id") == policy.gate_npc_id
        and raw.get("dialog_type") == 0
        and tuple(cast(list[str], raw.get("lines", []))) == policy.gate_closed_lines
        and raw.get("choices") == []
    ):
        dialogs.act(
            backend,
            "end",
            before_dispatch=lambda current: _require_page(
                pending,
                record,
                current,
                policy.gate_npc_id,
                0,
                policy.gate_closed_lines,
                "已启程页面在关闭前变化；已停止点击。",
            ),
        )
        closed_live = bridge.snapshot(max_age=5)
        _require_identity(pending, record, closed_live, "关闭已启程页面后客户端或角色身份已经变化；请保留现场。")
        closed_scene = collect(backend, all_entities=True)
        closed_map = closed_scene.get("map")
        if (
            closed_live.get("map_id") != policy.source_map
            or closed_live.get("scene_generation") != record["source_generation"]
            or not isinstance(closed_map, dict)
            or closed_map.get("id") != policy.source_map
            or _ticket_quantity(closed_scene, policy.ticket_item_id) != quantity
            or cast(JsonObject, closed_scene.get("dialog", {})).get("open")
        ):
            raise _unknown(pending, "已启程页面关闭后的场景、窗口或船票未共同确认；请保留现场。", record)
        pending.unlink()
        return {"status": "boarding_unavailable", "policy": policy_id, "ticket_retained": True}
    _require_page(
        pending,
        record,
        raw,
        policy.gate_npc_id,
        1,
        policy.gate_open_lines,
        "检票确认页与白名单不匹配；已停止点击。",
    )
    record["stage"] = "gate_confirmation_opened"
    _write_pending(pending, record)
    require_input_idle(bridge, record["instance_id"], record["run_id"])
    final = bridge.snapshot()
    _require_identity(pending, record, final, "检票确认前客户端或角色身份已经变化；已停止点击。")
    final_scene = collect(backend, all_entities=True)
    if (
        final.get("map_id") != policy.source_map
        or final.get("scene_generation") != record["source_generation"]
        or _ticket_quantity(final_scene, policy.ticket_item_id) != quantity
    ):
        raise _unknown(pending, "检票最终确认前场景或船票已经变化；已停止点击。", record)
    record["stage"] = "gate_confirmation_sent"
    _write_pending(pending, record)
    dialogs.act(
        backend,
        "yes",
        before_dispatch=lambda current: _require_page(
            pending,
            record,
            current,
            policy.gate_npc_id,
            1,
            policy.gate_open_lines,
            "检票确认页在最终点击前已变化；已停止点击。",
        ),
    )

    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        current = bridge.snapshot(max_age=5)
        if current.get("instance_id") != record["instance_id"] or current.get("run_id") != record["run_id"]:
            raise _unknown(pending, "检票结果观察期间客户端会话身份已经变化；勿重放。", record)
        current_character = current.get("character")
        if current.get("ready") is not True or not isinstance(current_character, dict):
            time.sleep(0.05)
            continue
        if current_character.get("id") != record["character_id"]:
            raise _unknown(pending, "检票结果观察期间角色身份已经变化；勿重放。", record)
        generation = current.get("scene_generation")
        if generation == record["source_generation"] and current.get("map_id") == policy.source_map:
            raw = backend.read("dialog")
            if (
                raw.get("dialog_open") is True
                and raw.get("npc_id") == policy.gate_npc_id
                and raw.get("dialog_type") == 0
                and tuple(cast(list[str], raw.get("lines", []))) == policy.gate_rejected_lines
                and raw.get("choices") == []
            ):
                rejected_scene = collect(backend, all_entities=True)
                if _close_rejected_gate(backend, bridge, pending, record, policy, current, rejected_scene):
                    return {"status": "boarding_unavailable", "policy": policy_id, "ticket_retained": True}
        if generation != record["source_generation"]:
            if (
                type(generation) is not int
                or generation <= record["source_generation"]
                or current.get("map_id") != policy.waiting_map
            ):
                raise _unknown(pending, "检票换图目标或场景代次与策略不匹配；勿重放。", record)
            boarded_scene = collect(backend, all_entities=True)
            boarded_character = boarded_scene.get("character")
            boarded_map = boarded_scene.get("map")
            if (
                isinstance(boarded_character, dict)
                and isinstance(boarded_map, dict)
                and boarded_character.get("id") == record["character_id"]
                and boarded_map.get("id") == policy.waiting_map
                and _ticket_quantity(boarded_scene, policy.ticket_item_id) == quantity - 1
                and not cast(JsonObject, boarded_scene.get("dialog", {})).get("open")
            ):
                record["stage"] = "boarded"
                record["boarding_generation"] = generation
                _write_pending(pending, record)
                guard = _start_guard(backend, bridge, pending, record, policy)
                return {
                    "status": "boarded",
                    "policy": policy_id,
                    "waiting_map": policy.waiting_map,
                    "source_generation": record["source_generation"],
                    "scene_generation": generation,
                    "ticket_before": quantity,
                    "ticket_after": quantity - 1,
                    "guard_script_id": guard.get("script_id", guard.get("id")),
                    "reconciled": False,
                }
        time.sleep(0.05)
    raise _unknown(pending, "检票确认后未观察到确定的候船室与船票结果；勿重放。", record)


def await_arrival(
    backend: Backend,
    policy_id: str,
    seconds: float = 1200,
    control_factory: Callable[[], AbstractContextManager[None]] | None = None,
) -> JsonObject:
    policy = _policy(policy_id)
    if not 0 < seconds <= 1800:
        raise ClientError("ship_wait_invalid", "定时船等待时长须大于0且不超过1800秒。")
    pending = _pending_path(backend)
    if not pending.exists():
        raise ClientError("ship_pending_missing", "没有待完成的定时船航行事务。")
    record = _read_pending(pending)
    if record.get("policy") != policy_id or record.get("operation") != "board":
        raise _unknown(pending, "pending fence 不属于这条定时船检票事务；请保留现场。", record)
    if record.get("stage") not in ("boarded", "guard_running"):
        raise _unknown(pending, "定时船事务尚未共同确认登船；勿重放检票。", record)
    ticket_before = _record_ticket_before(pending, record)
    source_generation = record.get("source_generation")
    if type(source_generation) is not int:
        raise _unknown(pending, "定时船 fence 缺少精确源场景代次；请保留现场。", record)

    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        live = bridge.snapshot(max_age=5)
        if live.get("instance_id") != record["instance_id"] or live.get("run_id") != record["run_id"]:
            raise _unknown(pending, "航行等待期间客户端会话身份已经变化；勿重放。", record)
        character = live.get("character")
        if live.get("ready") is not True or not isinstance(character, dict):
            time.sleep(0.25)
            continue
        if character.get("id") != record["character_id"]:
            raise _unknown(pending, "航行等待期间角色身份已经变化；勿重放。", record)
        map_id = live.get("map_id")
        generation = live.get("scene_generation")
        if type(generation) is not int or generation < source_generation:
            raise _unknown(pending, "航行场景代次无效；请保留现场。", record)
        if map_id == policy.target_map:
            scene = collect(backend, all_entities=True)
            arrived_character = scene.get("character")
            arrived_map = scene.get("map")
            guard_status = _guard_status(live, record.get("guard_script_id"))
            if guard_status == "running":
                time.sleep(0.25)
                continue
            if (
                isinstance(arrived_character, dict)
                and isinstance(arrived_map, dict)
                and arrived_character.get("id") == record["character_id"]
                and arrived_map.get("id") == policy.target_map
                and _ticket_quantity(scene, policy.ticket_item_id) == ticket_before - 1
                and not cast(JsonObject, scene.get("dialog", {})).get("open")
            ):
                pending.unlink()
                return {
                    "status": "completed",
                    "policy": policy_id,
                    "source_map": policy.source_map,
                    "target_map": policy.target_map,
                    "source_generation": source_generation,
                    "boarding_generation": record.get("boarding_generation"),
                    "scene_generation": generation,
                    "ticket_before": ticket_before,
                    "ticket_after": ticket_before - 1,
                    "guard_script_id": record.get("guard_script_id"),
                }
            raise _unknown(pending, "目标站快照、船票或窗口状态尚未共同确认；请保留现场。", record)
        if map_id not in (policy.waiting_map, policy.deck_map, policy.cabin_map):
            raise _unknown(pending, "航行进入了白名单之外的地图；请保留现场。", record)
        _require_safe_deck(pending, record, live, policy)
        guard = _guard_entry(live, record.get("guard_script_id"))
        if guard is None or guard.get("status") != "running":
            if guard is not None and (
                guard.get("status") == "completed"
                or guard.get("reason") == "script_error"
                or guard.get("error") is not None
            ):
                raise _unknown(
                    pending,
                    "定时船安全 guard 在允许地图内异常结束；已停止输入并保留航行 fence。",
                    {**record, "guard_terminal": guard},
                )
            admission = control_factory() if control_factory is not None else None
            _start_guard(backend, bridge, pending, record, policy, admission)
        time.sleep(0.25)
    return {
        "status": "in_progress",
        "policy": policy_id,
        "pending": record,
        "waited_seconds": seconds,
    }
