"""以精确白名单和持久 fence 执行一次固定出租车对话。"""

import json
import os
from dataclasses import dataclass
from pathlib import Path
from typing import cast

from . import dialogs
from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, require_input_idle
from .snapshot import collect
from .ui_workflow import Operation, Outcome, Workflow


@dataclass(frozen=True)
class FixedTaxiPolicy:
    source_map: int
    target_map: int
    npc_id: int
    fare: int
    choice_id: int
    introduction_lines: tuple[str, ...]
    menu_lines: tuple[str, ...]
    choices: tuple[tuple[int, str], ...]
    confirmation_lines: tuple[str, ...]


POLICIES = {
    "henesys-ellinia": FixedTaxiPolicy(
        source_map=100000000,
        target_map=101000000,
        npc_id=1012000,
        fare=800,
        choice_id=2,
        introduction_lines=(
            "你好，我开着普通出租车。如果你想安全快速地从一个城镇",
            "到另一个城镇，那就乘坐我们的出租车吧。我们很乐意以实",
            "惠的价格带你到达目的地。",
        ),
        menu_lines=(
            "选择您的目的地，因为费用将因地点而异。",
            "明珠港 (1000 金币)",
            "勇士部落 (1000 金币)",
            "魔法密林 (800 金币)",
            "废弃都市 (1000 金币)",
            "诺特勒斯号码头 (800 金币)",
        ),
        choices=(
            (0, "明珠港 (1000 金币)"),
            (1, "勇士部落 (1000 金币)"),
            (2, "魔法密林 (800 金币)"),
            (3, "废弃都市 (1000 金币)"),
            (4, "诺特勒斯号码头 (800 金币)"),
        ),
        confirmation_lines=(
            "你在这里没有其他事情要做了，是吗？你真的想去魔法密林",
            "吗？这将花费你800金币。",
        ),
    )
}


@dataclass(frozen=True)
class _Page:
    label: str
    dialog_type: int
    lines: tuple[str, ...]
    choices: tuple[tuple[int, str], ...] = ()

    def matches(self, raw: JsonObject, npc_id: int) -> bool:
        return (
            raw.get("dialog_open") is True
            and raw.get("npc_id") == npc_id
            and raw.get("dialog_type") == self.dialog_type
            and tuple(cast(list[str], raw.get("lines", []))) == self.lines
            and tuple(
                (choice.get("link_id"), choice.get("text")) for choice in cast(list[JsonObject], raw.get("choices", []))
            )
            == self.choices
        )


def _pending_path(backend: Backend) -> Path:
    root = backend.root
    if root.parent.name == backend.instance and root.parent.parent.name == "runtime":
        return root.parent / "fixed-taxi-pending.json"
    return backend.paths.runtime_directory / "fixed-taxi-pending.json"


def _write_pending(path: Path, record: JsonObject) -> None:
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(record, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def _unknown(path: Path, message: str, record: JsonObject) -> ClientError:
    return ClientError("taxi_result_unknown", message, {"taxi_result": "unknown", "pending": str(path), **record})


def status(backend: Backend) -> JsonObject:
    pending = _pending_path(backend)
    if not pending.exists():
        return {"status": "idle", "pending": None}
    try:
        record = json.loads(pending.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ClientError("taxi_pending_invalid", "固定出租车 pending fence 无法读取；请保留现场。") from error
    if not isinstance(record, dict):
        raise ClientError("taxi_pending_invalid", "固定出租车 pending fence 格式无效；请保留现场。")
    return {"status": "unknown", "pending": record}


def fixed(backend: Backend, policy_id: str) -> JsonObject:
    policy = POLICIES.get(policy_id)
    if policy is None:
        raise ClientError("taxi_policy_unsupported", "只支持已经真实验证的固定出租车策略。", {"policy": policy_id})
    pending = _pending_path(backend)
    if pending.exists():
        try:
            previous = json.loads(pending.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            previous = {"policy": "unknown"}
        if not isinstance(previous, dict):
            previous = {"policy": "unknown"}
        raise _unknown(pending, "已有固定出租车事务结果未确认；请核对现场，勿重放。", previous)

    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    state = bridge.snapshot()
    require_input_idle(bridge, state["instance_id"], state["run_id"])
    scene = collect(backend, all_entities=True)
    character = scene.get("character")
    native_character = state.get("character")
    if state.get("ready") is not True or state.get("map_id") != policy.source_map:
        raise ClientError("taxi_source_mismatch", "当前地图不匹配固定出租车策略，未点击NPC。")
    if (
        not isinstance(character, dict)
        or not isinstance(native_character, dict)
        or character.get("id") != native_character.get("id")
    ):
        raise ClientError("taxi_identity_unavailable", "角色身份无法用于固定出租车事务。")
    job = character.get("job")
    if type(job) is not int or job <= 0:
        raise ClientError("taxi_fare_variant_unsupported", "职业未知或初学者费用分支尚未验证，未点击NPC。")
    mesos = character.get("mesos")
    if type(mesos) is not int or mesos < policy.fare:
        raise ClientError("taxi_fare_unavailable", "金币不足或读数未知，未点击NPC。")
    if cast(JsonObject, scene["dialog"]).get("open") or backend.read("shop").get("open"):
        raise ClientError("taxi_window_blocked", "已有对话或商店窗口，未点击NPC。")
    npcs = [npc for npc in cast(list[JsonObject], scene.get("npcs", [])) if npc.get("template_id") == policy.npc_id]
    if len(npcs) != 1:
        raise ClientError("taxi_npc_unavailable", "当前场景没有唯一的已验证出租车NPC。", {"candidates": npcs})
    npc = npcs[0]
    dx, dy = npc.get("dx"), npc.get("dy")
    if (
        npc.get("visible") is not True
        or type(dx) not in (int, float)
        or type(dy) not in (int, float)
        or dx * dx + dy * dy > 10000
    ):
        raise ClientError("taxi_npc_not_ready", "出租车NPC必须在画面内且距离角色不超过100像素。", {"npc": npc})

    record: JsonObject = {
        "protocol": 1,
        "policy": policy_id,
        "instance_id": state["instance_id"],
        "run_id": state["run_id"],
        "character_id": character["id"],
        "source_map": policy.source_map,
        "target_map": policy.target_map,
        "source_generation": state["scene_generation"],
        "mesos_before": mesos,
        "fare": policy.fare,
        "stage": "reserved",
    }
    reserved = False

    def reserve() -> None:
        nonlocal reserved
        try:
            with pending.open("x", encoding="utf-8") as handle:
                json.dump(record, handle, ensure_ascii=False)
                handle.write("\n")
        except FileExistsError as error:
            raise _unknown(pending, "固定出租车事务同时被其他请求占用；勿重放。", record) from error
        reserved = True

    intro = _Page("介绍页", 0, policy.introduction_lines)
    menu = _Page("目的地菜单", 4, policy.menu_lines, policy.choices)
    confirmation = _Page("确认页", 1, policy.confirmation_lines)

    def require_page(raw: JsonObject, page: _Page) -> None:
        if not page.matches(raw, policy.npc_id):
            raise _unknown(pending, f"出租车{page.label}与白名单不匹配；已停止点击。", record)

    def turn_page(source: _Page, target: _Page, action: str, selector: str | None = None) -> Operation[JsonObject]:
        def observe() -> JsonObject:
            raw = backend.read("dialog")
            # 原版翻页会先返回空帧或只有部分选项的菜单。只观察，等完整目标页才继续。
            if raw.get("npc_id") not in (None, policy.npc_id):
                raise _unknown(pending, "出租车对话已切换到其他 NPC。", record)
            return raw

        def turn(_: JsonObject) -> None:
            dialogs._dispatch(
                backend,
                backend.read("dialog"),
                action,
                selector,
                before_dispatch=lambda page: require_page(page, source),
            )

        return Operation(
            f"taxi_{action}",
            observe,
            lambda raw: target.matches(raw, policy.npc_id),
            turn,
            ("taxi_result_unknown", f"未确认出租车{target.label}；勿重放。"),
        )

    dialogs.talk(backend, str(policy.npc_id), before_dispatch=reserve)
    if not reserved:
        raise ClientError("taxi_window_changed", "出租车窗口在首次点击前已变化，未继续事务。")
    record["stage"] = "npc_opened"
    _write_pending(pending, record)
    raw = backend.read("dialog")
    require_page(raw, intro)

    def confirm(_: JsonObject | None) -> None:
        require_input_idle(bridge, record["instance_id"], record["run_id"])
        live = bridge.snapshot()
        live_character = live.get("character")
        wallet = collect(backend, all_entities=True).get("character")
        if (
            live.get("instance_id") != record["instance_id"]
            or live.get("run_id") != record["run_id"]
            or live.get("ready") is not True
            or not isinstance(live_character, dict)
            or live_character.get("id") != record["character_id"]
            or live.get("scene_generation") != record["source_generation"]
            or live.get("map_id") != policy.source_map
            or not isinstance(wallet, dict)
            or wallet.get("id") != record["character_id"]
            or wallet.get("mesos") != mesos
        ):
            raise _unknown(pending, "最终确认前场景、角色或金币已经变化；已停止点击。", record)
        record["stage"] = "confirmation_sent"
        _write_pending(pending, record)
        dialogs._dispatch(
            backend, backend.read("dialog"), "yes", before_dispatch=lambda page: require_page(page, confirmation)
        )

    def arrival() -> JsonObject | None:
        if record["stage"] != "confirmation_sent":
            return None
        live = bridge.snapshot(max_age=5)
        if live.get("instance_id") != record["instance_id"] or live.get("run_id") != record["run_id"]:
            raise _unknown(pending, "出租车结果观察期间客户端会话身份已经变化；勿重放。", record)
        live_character = live.get("character")
        if live.get("ready") is not True or not isinstance(live_character, dict):
            return None
        if live_character.get("id") != record["character_id"]:
            raise _unknown(pending, "出租车结果观察期间角色身份已经变化；勿重放。", record)
        generation = live.get("scene_generation")
        if generation != record["source_generation"]:
            if (
                type(generation) is not int
                or generation <= record["source_generation"]
                or live.get("map_id") != policy.target_map
            ):
                raise _unknown(pending, "出租车换图目标或场景代次与策略不匹配；勿重放。", record)
            arrived = collect(backend, all_entities=True)
            arrived_character = arrived.get("character")
            if (
                isinstance(arrived_character, dict)
                and arrived_character.get("id") is not None
                and arrived_character.get("id") != record["character_id"]
            ):
                raise _unknown(pending, "出租车到图快照角色身份已经变化；勿重放。", record)
            arrived_map = arrived.get("map")
            if (
                isinstance(arrived_map, dict)
                and arrived_map.get("id") == policy.target_map
                and isinstance(arrived_character, dict)
            ):
                after = arrived_character.get("mesos")
                if arrived_character.get("id") == record["character_id"] and after == mesos - policy.fare:
                    return {
                        "status": "completed",
                        "policy": policy_id,
                        "source_map": policy.source_map,
                        "target_map": policy.target_map,
                        "source_generation": record["source_generation"],
                        "scene_generation": live["scene_generation"],
                        "mesos_before": mesos,
                        "mesos_after": after,
                        "fare": policy.fare,
                    }
        return None

    flow = Workflow({}, lambda: None)
    ride = Operation(
        "taxi_confirm",
        arrival,
        lambda result: result is not None,
        confirm,
        ("taxi_result_unknown", "出租车确认后未观察到确定换图结果；勿重放。"),
    )
    try:
        opened = flow.ensure(turn_page(intro, menu, "next"), initial=Outcome(raw, 0), wait=2.0)
        record["stage"] = "menu_opened"
        _write_pending(pending, record)
        # 选目的地只进入确认页。原版菜单已绘制但首击未生效时，仅在仍为同一菜单时再选一次。
        flow.ensure(
            turn_page(menu, confirmation, "select", str(policy.choice_id)),
            initial=opened,
            attempts=2,
            wait=1.0,
            retry_if=lambda page: menu.matches(page, policy.npc_id),
        )
        record["stage"] = "confirmation_opened"
        _write_pending(pending, record)
        result = flow.ensure(ride, wait=4.0).state
    except ClientError as error:
        if error.code == "taxi_result_unknown" and "taxi_result" not in error.details:
            error.details.update(taxi_result="unknown", pending=str(pending), **record)
        raise
    assert result is not None
    pending.unlink()
    return result
