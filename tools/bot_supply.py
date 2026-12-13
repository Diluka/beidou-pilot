#!/usr/bin/env python3
"""养成补给与装备管理：动态选药、四组补货、卖无用垃圾、装备建议。

子命令：
- `status WORKBENCH`：按当前最大 HP/MP 和武器计算四组补给缺口，输出 JSON。
- `restock WORKBENCH [--dry-run]`：默认直接按共同完成比例购买并同步机器人配置（需要 GUI）。
- `junk WORKBENCH [--dry-run]`：默认按保护规则自动清理普通杂物；显式物品/槽位只作可选筛选。
- `gear WORKBENCH`：按等级输出武器/防具升级建议。
"""

from __future__ import annotations

import argparse
from collections.abc import Iterator
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import asdict, dataclass
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import TYPE_CHECKING, cast

if TYPE_CHECKING:
    from beidou_pilot.workflow_window import WorkflowWindow

if __package__:
    from .shop_index import load_index
    from .shop_selection import Shop, route_evidence, shops_at
else:
    from shop_index import load_index
    from shop_selection import Shop, route_evidence, shops_at

WORKTREE = Path(__file__).resolve().parents[1]
CLIENT_ROOT = Path(os.environ["BOT_SUPPLY_CLIENT_ROOT"]).resolve() if "BOT_SUPPLY_CLIENT_ROOT" in os.environ else None
REPO_ROOT = (
    CLIENT_ROOT
    if CLIENT_ROOT is not None
    else Path(os.environ["BOT_SUPPLY_ROOT"])
    if "BOT_SUPPLY_ROOT" in os.environ
    else Path(
        subprocess.check_output(
            ["git", "-C", str(WORKTREE), "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True
        ).strip()
    ).parent
)

WORKFLOW_CHARACTER_ENV = "BEIDOU_CONTROL_LEASE_CHARACTER_ID"
SCOPED_SUPPLY_ENV = "BEIDOU_SCOPED_SUPPLY"
SCOPED_SUPPLY_HANDOFF_ENV = "BEIDOU_SCOPED_SUPPLY_HANDOFF_ID"
_SCOPED_SUPPLY_WINDOW: ContextVar[WorkflowWindow | None] = ContextVar("scoped_supply_window", default=None)

SUPPLY_STACKS = 4
RETURN_SCROLL_ITEM = 2030000
RETURN_SCROLL_TARGET = 10
DEFAULT_CONSUME_STACK = 100
PURCHASE_CHUNK = 1000
IMAGE_BOT_ROOT = Path("/opt/beidou-pilot/bot")
CLEANUP_MAX_COUNT = 100
CLEANUP_MAX_PROCEEDS = 100_000
CLEANUP_PENDING = "cleanup-pending.json"


@dataclass(frozen=True)
class CleanupPolicy:
    # Empty item_ids means "every item the protection rules allow"; listing ids only narrows the
    # automatic policy and is never required to run cleanup.
    item_ids: frozenset[int]
    max_count: int
    max_proceeds: int

    @classmethod
    def parse(cls, raw: object) -> CleanupPolicy:
        if not isinstance(raw, dict) or set(raw) - {"item_ids", "max_count", "max_proceeds"}:
            raise SystemExit("清包配置无效")
        item_ids = raw.get("item_ids", [])
        max_count = raw.get("max_count", CLEANUP_MAX_COUNT)
        max_proceeds = raw.get("max_proceeds", CLEANUP_MAX_PROCEEDS)
        if (
            not isinstance(item_ids, list)
            or any(type(item) is not int or item // 1_000_000 not in (1, 2, 4) for item in item_ids)
            or type(max_count) is not int
            or max_count < 1
            or type(max_proceeds) is not int
            or not 1 <= max_proceeds <= 0xFFFFFFFF
        ):
            raise SystemExit("清包物品 ID、数量或金币上限无效")
        return cls(frozenset(item_ids), max_count, max_proceeds)


@dataclass(frozen=True)
class CleanupSale:
    item_id: int
    slot: int
    quantity: int
    subject_fingerprint: str | None = None
    dominator_slot: int | None = None
    dominator_fingerprint: str | None = None


class CleanupUnconfirmed(SystemExit):
    pass


class CliCommandError(SystemExit):
    def __init__(self, message: str, error: object):
        super().__init__(message)
        self.error = error


class RestockError(SystemExit):
    def __init__(self, message: str, report: dict[str, object]):
        super().__init__(message)
        self.report = report


class CycleError(SystemExit):
    def __init__(self, message: str, *, retain_lease: bool):
        super().__init__(message)
        self.retain_lease = retain_lease


def _retain_resume_lease(error: BaseException, cancelled: bool) -> bool:
    return (isinstance(error, CycleError) and error.retain_lease) or not cancelled


AMMO_ITEMS = {
    "bow": {2060000, 2060001},
    "crossbow": {2061000, 2061001},
}
AMMO_BY_WEAPON_TYPE = {145: "bow", 146: "crossbow", 147: "throwing_star", 149: "bullet"}
UNSUPPORTED_RECHARGE_AMMO = {"throwing_star": "飞镖", "bullet": "子弹"}

# etc 类中绝不卖的物品（任务道具/任务卷轴），其余 etc 视为垃圾可卖
PROTECTED_ETC = {4000003, 4000004, 4000008, 4000010, 4000016, 4030000, 4161001}

# 任务/收藏装备不卖（可扩展）；已装备的由 equipped 动态排除
PROTECTED_EQUIPMENT: set[int] = set()

GEAR_TABLE: dict[int, list[tuple[int, str, str]]] = {
    3: [
        (15, "1452000 猎人弓 / 15 级弓", "武器店购买或任务"),
        (25, "1452001 战弓", "武器店购买"),
        (35, "1452002 火焰弓", "商店/任务"),
    ],
    4: [(20, "1332003 短剑", "武器店购买"), (30, "1332006 弯刀", "武器店购买")],
}
DEFAULT_GEAR = [(20, "20 级通用武器", "武器店购买"), (30, "30 级通用武器", "武器店购买")]


def role_directory(workbench_name: str) -> Path:
    return CLIENT_ROOT if CLIENT_ROOT is not None else REPO_ROOT / "private/workbenches" / workbench_name


def bot_directory(workbench_name: str) -> Path:
    if CLIENT_ROOT is not None and "BEIDOU_BOT_ROOT" in os.environ:
        return Path(os.environ["BEIDOU_BOT_ROOT"])
    return role_directory(workbench_name) / "bot"


def workbench(workbench_name: str, *arguments: str) -> subprocess.CompletedProcess[str]:
    command = (
        ["/usr/local/bin/beidou-pilot", "--json", *arguments]
        if CLIENT_ROOT is not None
        else [str(REPO_ROOT / "workbenches/workbench"), workbench_name, *arguments]
    )
    return subprocess.run(command, cwd=REPO_ROOT, text=True, capture_output=True, check=False)


@dataclass(frozen=True)
class LocalBotCommand:
    command_id: str
    slot: int
    path: Path


def _command_id(path: Path) -> str | None:
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            key, separator, value = line.partition("=")
            if separator and key == "id":
                return value
    except OSError:
        return None
    return None


def send_local_bot_command(
    workbench_name: str,
    kind: str,
    *,
    ttl_seconds: int = 2,
    session_id: str | None = None,
    character_id: str | None = None,
) -> LocalBotCommand:
    queue = bot_directory(workbench_name) / "queue"
    created_ns = time.time_ns()
    created_ms = created_ns // 1_000_000
    command_id = f"supply_{created_ns}_{os.getpid()}"
    temporary = queue / (command_id + ".tmp")
    identity = f"session_id={session_id}\ncharacter_id={character_id}\n" if character_id is not None else ""
    temporary.write_text(
        f"id={command_id}\nkind={kind}\nttl={ttl_seconds}\nsource=host\ncreated_ms={created_ms}\n{identity}",
        encoding="utf-8",
    )
    command: LocalBotCommand | None = None
    try:
        for slot in range(1, 9):
            path = queue / f"slot{slot}.cmd"
            try:
                os.link(temporary, path)
            except FileExistsError:
                continue
            command = LocalBotCommand(command_id, slot, path)
            break
        else:
            raise SystemExit("机器人命令邮箱已满，未恢复打猎")
    finally:
        temporary.unlink(missing_ok=True)
    assert command is not None
    deadline = time.monotonic() + 3
    done = queue / "done" / command_id
    rejected = queue / "rejected" / command_id
    while time.monotonic() < deadline:
        if done.is_file():
            return command
        if rejected.is_file():
            raise CycleError("机器人拒绝恢复打猎命令", retain_lease=False)
        time.sleep(0.05)
    if done.is_file():
        return command
    if rejected.is_file():
        raise CycleError("机器人拒绝恢复打猎命令", retain_lease=False)
    pending_id = _command_id(command.path)
    processing_id = _command_id(queue / f"slot{command.slot}.processing")
    if done.is_file():
        return command
    if rejected.is_file():
        raise CycleError("机器人拒绝恢复打猎命令", retain_lease=False)
    if pending_id == command.command_id:
        raise CycleError("恢复打猎命令已过期但仍在待领取槽，结果未知", retain_lease=True)
    if processing_id == command.command_id:
        raise CycleError("恢复打猎命令已被领取但结果未知", retain_lease=True)
    raise CycleError("恢复打猎命令槽位身份或结果未知", retain_lease=True)


def _started_session(data: dict[str, object]) -> str | None:
    for value in (data.get("script"), data.get("command")):
        if isinstance(value, dict):
            session_id = value.get("id") or value.get("script_id")
            if isinstance(session_id, str) and session_id:
                return session_id
    return None


def _local_session_released(workbench_name: str, session_id: str) -> bool:
    status = cli_json(workbench_name, "script", "status", "--session", session_id)
    script, scripts = status.get("script"), status.get("scripts")
    terminal = {"completed", "cancelled", "failed", "rejected"}
    return (
        isinstance(script, dict)
        and script.get("id") == session_id
        and script.get("status") in terminal
        and script.get("control_released") is True
        and isinstance(scripts, list)
        and all(
            isinstance(entry, dict) and entry.get("status") in terminal and entry.get("control_released") is True
            for entry in scripts
        )
        and status.get("held_keys") == []
    )


def _cancel_local_session(workbench_name: str, session_id: str, survival_id: str | None = None) -> bool:
    try:
        cli_json(workbench_name, "script", "cancel", "--session", session_id)
        if survival_id is not None:
            cli_json(workbench_name, "script", "cancel", "--session", survival_id)
        return _local_session_released(workbench_name, session_id)
    except (SystemExit, OSError, ValueError):
        return False


def _local_bot_resumed(
    workbench_name: str, session_id: str, timeout: float = 5, *, expected_mode: str = "hunt"
) -> bool:
    deadline = time.monotonic() + timeout
    state_path = bot_directory(workbench_name) / "state.json"
    while True:
        status = cli_json(workbench_name, "script", "status", "--session", session_id)
        script = status.get("script")
        try:
            state = json.loads(state_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            state = None
        if (
            isinstance(script, dict)
            and script.get("id") == session_id
            and script.get("status") == "running"
            and isinstance(state, dict)
            and state.get("session_id") == session_id
            and state.get("mode") == expected_mode
        ):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(min(0.2, max(0, deadline - time.monotonic())))


def cli_json(workbench_name: str, *arguments: str) -> dict[str, object]:
    result = workbench(workbench_name, *arguments)
    if result.returncode != 0:
        try:
            failed = json.loads(result.stdout)
        except json.JSONDecodeError:
            failed = None
        error = failed.get("error") if isinstance(failed, dict) else None
        raise CliCommandError(f"CLI 命令失败（{arguments}）：{result.stdout or result.stderr}", error)
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SystemExit(f"CLI 返回无效 JSON（{arguments}）：{result.stdout[:300]}") from error
    if not isinstance(payload, dict) or not isinstance(payload.get("data"), dict):
        raise SystemExit(f"CLI 返回缺少 data（{arguments}）：{result.stdout[:300]}")
    return payload["data"]


@contextmanager
def _use_scoped_supply_window(window: WorkflowWindow | None) -> Iterator[None]:
    token = _SCOPED_SUPPLY_WINDOW.set(window)
    try:
        yield
    finally:
        _SCOPED_SUPPLY_WINDOW.reset(token)


@contextmanager
def _shop_interaction(workbench_name: str) -> Iterator[None]:
    window = _SCOPED_SUPPLY_WINDOW.get()
    if window is None:
        yield
        return
    from beidou_pilot.errors import ClientError

    try:
        status = cli_json(workbench_name, "script", "status", "--session", window.controller)
        window.project(status, seconds=25, expected_scene=status.get("scene_generation"))
        deadline = time.monotonic() + 5
        while True:
            if window.ready(
                cli_json(workbench_name, "script", "status", "--session", window.controller), interaction=True
            ):
                break
            if time.monotonic() >= deadline:
                raise CycleError("原版商店交互窗口未确认，保留补给交接", retain_lease=True)
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))
        with window.interaction():
            yield
    except (ClientError, OSError) as error:
        raise CycleError(str(error), retain_lease=True) from error


def _scoped_supply_window(
    workbench_name: str, session_id: str, handoff_id: str, arrived: dict[str, object]
) -> WorkflowWindow:
    from beidou_pilot.control_lease import TOKEN_ENV
    from beidou_pilot.errors import ClientError
    from beidou_pilot.workflow_window import WorkflowWindow

    token = os.environ.get(TOKEN_ENV)
    character_id = os.environ.get(WORKFLOW_CHARACTER_ENV)
    if (
        not token
        or not character_id
        or not re.fullmatch(re.escape(session_id) + r"-[0-9]+", handoff_id)
        or arrived.get("handoff_mode") != "scoped"
        or arrived.get("handoff_id") != handoff_id
    ):
        raise CycleError("补给交接缺少精确私有身份，未移动、未购买", retain_lease=True)
    try:
        status = cli_json(workbench_name, "script", "status", "--session", session_id)
        script = status.get("script")
        window = WorkflowWindow.from_status(bot_directory(workbench_name), "supply", token, status)
        if (
            window is None
            or window.controller != session_id
            or str(window.character) != character_id
            or arrived.get("character_id") != window.character
            or type(arrived.get("scene_generation")) is not int
            or not isinstance(script, dict)
            or script.get("id") != session_id
            or script.get("status") != "running"
            or script.get("control_released") is not True
        ):
            raise CycleError("当前原生主控与补给私有身份不一致，未移动、未购买", retain_lease=True)
        window.project(status, expected_scene=arrived.get("scene_generation"))
        deadline = time.monotonic() + 5
        while True:
            if window.ready(cli_json(workbench_name, "script", "status", "--session", session_id)):
                return window
            if time.monotonic() >= deadline:
                raise CycleError("补给驻留窗口未确认 ready，保留交接", retain_lease=True)
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))
    except (ClientError, OSError) as error:
        raise CycleError(str(error), retain_lease=True) from error


def read_character(workbench_name: str) -> dict[str, int | str | None]:
    data = cli_json(workbench_name, "inspect", "character")
    character = data.get("character") if isinstance(data.get("character"), dict) else {}
    wallet = cli_json(workbench_name, "inspect", "skills")
    expected = os.environ.get(WORKFLOW_CHARACTER_ENV)
    if expected is not None and (str(character.get("id")) != expected or str(wallet.get("character_id")) != expected):
        raise SystemExit("当前角色已变化，停止补给编排。")
    return {
        "id": character.get("id"),
        "level": character.get("level"),
        "job": character.get("job"),
        "hp": character.get("hp"),
        "max_hp": character.get("max_hp"),
        "mp": character.get("mp"),
        "max_mp": character.get("max_mp"),
        "strength": character.get("strength"),
        "dexterity": character.get("dexterity"),
        "intelligence": character.get("intelligence"),
        "luck": character.get("luck"),
        "pop": character.get("pop") if character.get("pop") is not None else character.get("fame"),
        "mesos": wallet.get("mesos") if wallet.get("mesos_checksum_valid") is True else None,
        "map_id": data.get("map_id"),
    }


def read_inventory(workbench_name: str) -> dict[str, object]:
    data = cli_json(workbench_name, "inspect", "inventory")
    if (
        data.get("native_values_valid") is not True
        or data.get("checksums_valid") is not True
        or data.get("unavailable") not in (None, [])
        or not isinstance(data.get("items"), list)
        or not isinstance(data.get("equipped"), list)
        or not isinstance(data.get("capacities"), dict)
    ):
        raise SystemExit("背包原生观察不完整，未规划或购买")
    return data


def read_items(workbench_name: str) -> list[dict[str, object]]:
    return cast(list[dict[str, object]], read_inventory(workbench_name)["items"])


def counted(items: list[dict[str, object]], item_id: int) -> int:
    return sum(
        int(item["quantity"]) for item in items if item.get("item_id") == item_id and type(item.get("quantity")) is int
    )


def item_facts(workbench_name: str, item_id: int) -> dict[str, object]:
    data = cli_json(workbench_name, "inspect", "item", str(item_id))
    if data.get("source_kind") == "unavailable" or data.get("unavailable") not in (None, []):
        raise SystemExit(f"物品资料不可用：{item_id}")
    info = data.get("info") if isinstance(data.get("info"), dict) else {}
    spec = data.get("spec") if isinstance(data.get("spec"), dict) else {}
    recovery: dict[str, float] = {}
    for key in ("hp", "mp", "hpR", "mpR"):
        value = spec.get(key)
        if value is None:
            recovery[key] = 0.0
        elif type(value) in (int, float) and value >= 0:
            recovery[key] = float(value)
        else:
            raise SystemExit(f"物品恢复属性无效：{item_id}.{key}")
    configured_slot_max = info.get("slotMax")
    slot_max = configured_slot_max
    if slot_max is None and 2000000 <= item_id < 3000000:
        slot_max = DEFAULT_CONSUME_STACK
    if type(slot_max) is not int or slot_max < 1:
        raise SystemExit(f"物品最大堆叠未知：{item_id}")
    return {
        "item_id": item_id,
        "name": data.get("name"),
        "info": info,
        "recovery": recovery,
        "stack_max": slot_max,
        "stack_max_explicit": type(configured_slot_max) is int and configured_slot_max > 0,
    }


def weapon_category(equipped: list[dict[str, object]]) -> int:
    weapons = [item for item in equipped if item.get("slot") == -11]
    if len(weapons) > 1:
        raise SystemExit("武器槽观察不唯一，无法选择弹药")
    if not weapons:
        return 0
    weapon_id = weapons[0].get("item_id")
    if type(weapon_id) is not int or weapon_id <= 0:
        raise SystemExit("武器未知，无法选择弹药")
    return weapon_id // 10000


def ammo_requirement(equipped: list[dict[str, object]]) -> str | None:
    return AMMO_BY_WEAPON_TYPE.get(weapon_category(equipped))


def supply_plan(
    workbench_name: str,
    shop_maps: set[int] | None = None,
    *,
    prefer_general: bool = False,
    planning_map: int | None = None,
    resume_map: int | None = None,
) -> dict[str, object]:
    character = read_character(workbench_name)
    max_hp, max_mp, level = character.get("max_hp"), character.get("max_mp"), character.get("level")
    if type(max_hp) is not int or max_hp < 1 or type(max_mp) is not int or max_mp < 1 or type(level) is not int:
        raise SystemExit("角色最大 HP/MP 或等级未知，无法选择补给")
    inventory = read_inventory(workbench_name)
    shop_origin = character if planning_map is None else {**character, "map_id": planning_map}
    shop_map, shop = nearest_potion_shop(
        workbench_name, shop_origin, inventory, shop_maps, prefer_general=prefer_general, resume_map=resume_map
    )
    selected = shop["selected"]
    unfulfilled_ammo = shop.get("unfulfilled_ammo")
    items = inventory["items"]
    category = weapon_category(cast(list[dict[str, object]], inventory["equipped"]))
    aggregate: dict[int, dict[str, object]] = {}
    roles: dict[str, dict[str, object]] = {}
    for role, facts in selected.items():
        item_id = int(facts["item_id"])
        stack_max = int(facts["stack_max"])
        entry = aggregate.setdefault(
            item_id,
            {"item_id": item_id, "name": facts.get("name"), "stack_max": stack_max, "target": 0, "low": 0},
        )
        target = stack_max * SUPPLY_STACKS
        low = (target + 19) // 20
        entry["target"] = int(entry["target"]) + target
        entry["low"] = int(entry["low"]) + low
        roles[role] = {
            **facts,
            "target": target,
            "low": low,
            "have": counted(items, item_id),
        }
    for entry in aggregate.values():
        item_id = int(entry["item_id"])
        entry["have"] = counted(items, item_id)
        entry["gap"] = max(0, int(entry["target"]) - int(entry["have"]))
    for role in roles.values():
        role["safe"] = int(role["have"]) >= int(role["low"])
    for entry in aggregate.values():
        entry["safe"] = all(role["safe"] for role in roles.values() if role["item_id"] == entry["item_id"])
    scroll_have = counted(items, RETURN_SCROLL_ITEM)
    return_scroll = {
        "item_id": RETURN_SCROLL_ITEM,
        "target": RETURN_SCROLL_TARGET,
        "have": scroll_have,
        "gap": max(0, RETURN_SCROLL_TARGET - scroll_have),
        "shop_available": isinstance(shop.get("return_scroll"), dict),
    }
    if isinstance(shop.get("return_scroll"), dict):
        return_scroll.update(cast(dict[str, object], shop["return_scroll"]))
    return {
        "character_id": character.get("id"),
        "level": character["level"],
        "job": character["job"],
        "hp": character["hp"],
        "max_hp": max_hp,
        "mp": character["mp"],
        "max_mp": max_mp,
        "mesos": character["mesos"],
        "map_id": character["map_id"],
        "shop_map": shop_map,
        "shop": shop.get("npc"),
        "shop_npc_id": shop.get("npc_id"),
        "shop_id": shop.get("shop_id"),
        "route_evidence": shop.get("route_evidence"),
        "accepted_inventory_types": shop.get("accepted_inventory_types", []),
        "roles": roles,
        "items": aggregate,
        "gaps": {str(item_id): int(entry["gap"]) for item_id, entry in aggregate.items()},
        "return_scroll": return_scroll,
        "unfulfilled_ammo": unfulfilled_ammo,
        "weapon_category": category,
        "complete": unfulfilled_ammo is None and all(int(entry["gap"]) == 0 for entry in aggregate.values()),
        "safe_to_resume": unfulfilled_ammo is None and all(bool(role["safe"]) for role in roles.values()),
    }


def read_equipped(workbench_name: str) -> set[int]:
    result: set[int] = set()
    for slot in cast(list[dict[str, object]], read_inventory(workbench_name)["equipped"]):
        item_id = slot.get("item_id") if isinstance(slot, dict) else None
        if isinstance(item_id, int):
            result.add(item_id)
    return result


def junk_list(workbench_name: str, include_equipment: bool = False) -> list[dict[str, object]]:
    """预览未命中保护规则的 ETC；装备实例属性未知，不列为可出售候选。"""
    items = read_items(workbench_name)
    result: list[dict[str, object]] = []
    for item in items:
        item_id = item.get("item_id")
        quantity = item.get("quantity")
        kind = item.get("inventory_type")
        if not isinstance(item_id, int) or not isinstance(quantity, int) or quantity <= 0:
            continue
        if kind == 4 and not is_protected(item_id):
            result.append({"item_id": item_id, "quantity": quantity})
    return result


def is_protected(item_id: int) -> bool:
    """任务/卷轴/图鉴类保护；4000xxx 普通 etc 掉落不保护（除名单）。"""
    return item_id in PROTECTED_ETC or item_id in PROTECTED_EQUIPMENT or (4030000 <= item_id < 4100000)


def gear_advice(workbench_name: str) -> dict[str, object]:
    character = read_character(workbench_name)
    level = character.get("level")
    job = character.get("job")
    if not isinstance(level, int) or not isinstance(job, int):
        raise SystemExit("角色等级/职业未知，无法给出装备建议")
    rows = GEAR_TABLE.get(job // 100, DEFAULT_GEAR)
    suggestions = [{"level": row[0], "item": row[1], "source": row[2]} for row in rows if row[0] <= level + 5]
    return {"level": level, "job": job, "suggestions": suggestions}


class WorldRouteUnavailable(SystemExit):
    def __init__(self, start: int, goal: int, reason: object):
        super().__init__(f"world-map 无路线：{start} -> {goal}（{reason}）")
        self.reason = reason


def route_legs(workbench_name: str, start: int, goal: int) -> list[dict[str, object]]:
    data = cli_json(workbench_name, "world-map", "route", str(start), str(goal))
    legs = data.get("legs")
    if data.get("status") != "ok" or not isinstance(legs, list) or (start != goal and not legs):
        raise WorldRouteUnavailable(start, goal, data.get("error") or "route_evidence_missing")
    return legs


def indexed_route(workbench_name: str, start: int, goal: int) -> list[dict[str, object]] | None:
    if start == goal:
        return []
    try:
        return route_legs(workbench_name, start, goal)
    except WorldRouteUnavailable as error:
        if error.reason in ("no_route", "route_too_long", "target_map_unknown"):
            return None
        raise


def indexed_shops(workbench_name: str) -> list[Shop]:
    expected = os.environ.get("BEIDOU_SHOP_SERVER_VERSION")
    if not expected and CLIENT_ROOT is None:
        expected = cli_json(workbench_name, "plan").get("shop_server_version")
    if not isinstance(expected, str) or not re.fullmatch(r"beidou-server-[0-9]+\.[0-9]+(?:\.[0-9]+)?", expected):
        raise SystemExit("当前服务器版本未知，无法选择店铺索引；未移动、未交易")
    configured = os.environ.get("BEIDOU_SHOP_INDEX")
    if configured:
        path = Path(configured)
    elif CLIENT_ROOT is not None:
        raise SystemExit("容器未指定店铺索引；未移动、未交易")
    else:
        path = REPO_ROOT / "private/bot-data/shops" / f"{expected}.json"
    try:
        index = load_index(path)
    except (OSError, ValueError) as error:
        raise SystemExit(f"店铺索引不可用：{path}（{error}）；未移动、未交易") from error
    actual = index["source_versions"].get("shops")
    if actual != expected:
        raise SystemExit(f"店铺索引来源版本 {actual} 与当前服务器版本 {expected} 不符；未移动、未交易")
    placements = index["source_metadata"].get("placements") or {}
    maps = (placements.get("coverage") or {}).get("maps_without_static_mobs")
    if not isinstance(maps, list):
        raise SystemExit("店铺地图安全覆盖未知；请重新生成索引，未移动、未交易")
    return [shop for shop in shops_at(index) if shop.map_id in maps]


def current_shop_origin(workbench_name: str, map_id: int) -> tuple[int, int] | None:
    scene = cli_json(workbench_name, "inspect", "scene")
    player = scene.get("player")
    if (
        scene.get("map_id") == map_id
        and scene.get("unavailable") in (None, [])
        and type(scene.get("scene_generation")) is int
        and isinstance(player, dict)
        and type(player.get("x")) is int
        and type(player.get("y")) is int
    ):
        return player["x"], player["y"]
    return None


def sale_shop(workbench_name: str, inventory_types: set[int]) -> tuple[Shop, list[dict]]:
    current = read_character(workbench_name).get("map_id")
    if type(current) is not int:
        raise SystemExit("出售时当前地图未知，未移动、未出售")
    candidates = []
    unknown_near = []
    routes: dict[int, list[dict] | None] = {current: []}
    start = current_shop_origin(workbench_name, current)
    for shop in indexed_shops(workbench_name):
        accepts = shop.accepts(inventory_types)
        unconfirmed = shop.entry != "ordinary" or shop.buys["status"] == "unknown"
        if not accepts and not unconfirmed:
            continue
        if shop.map_id not in routes:
            routes[shop.map_id] = indexed_route(workbench_name, current, shop.map_id)
        legs = routes[shop.map_id]
        if legs is None:
            continue
        if accepts:
            count, geometry = route_evidence(legs, start=start, end=shop.point)
            candidates.append(
                (count, geometry is None, geometry or 0, shop.map_id, shop.npc_id, shop.shop_id, shop, legs)
            )
        elif len(legs) <= 1:
            unknown_near.append(shop.shop_id)
    result = min(candidates, default=None, key=lambda row: row[:-2])
    if unknown_near and (result is None or result[0] > 1):
        raise SystemExit(f"附近店铺收购条件未知：{sorted(set(unknown_near))}；未移动、未出售")
    if result is not None and result[0] > 1 and start is None:
        raise SystemExit("当前站位未确认，不会为了出售前往远店；未移动、未出售")
    if result is None:
        raise SystemExit("没有可达且已知收购这些库存类别的普通商店；未移动、未出售")
    return result[-2], result[-1]


def nearest_potion_shop(
    workbench_name: str,
    character: dict[str, int | str | None] | None = None,
    inventory: dict[str, object] | None = None,
    shop_maps: set[int] | None = None,
    *,
    prefer_general: bool = False,
    resume_map: int | None = None,
) -> tuple[int, dict[str, object]]:
    character = character or read_character(workbench_name)
    inventory = inventory or read_inventory(workbench_name)
    current, max_hp, max_mp = character.get("map_id"), character.get("max_hp"), character.get("max_mp")
    if type(current) is not int or type(max_hp) is not int or type(max_mp) is not int:
        raise SystemExit("当前地图或最大 HP/MP 未知")
    equipped = inventory["equipped"]
    if not isinstance(equipped, list):
        raise SystemExit("装备观察无效")
    ammo_kind = ammo_requirement(equipped)
    unfulfilled_ammo = UNSUPPORTED_RECHARGE_AMMO.get(ammo_kind) if ammo_kind is not None else None
    facts_cache: dict[int, dict[str, object] | None] = {}
    stacks = cast(list[dict[str, object]], inventory.get("items", []))
    stocked = {
        item["item_id"]
        for item in stacks
        if item.get("inventory_type") == 2 and type(item.get("item_id")) is int and 2000000 <= item["item_id"] < 3000000
    }
    best: tuple[int, dict[str, object]] | None = None
    best_rank: tuple[int, bool, bool, float, int, int] | None = None
    reasons: list[str] = []
    nearby_unknown: list[int] = []
    routes: dict[tuple[int, int], list[dict] | None] = {}
    start = current_shop_origin(workbench_name, current)

    def route(source: int, destination: int) -> list[dict] | None:
        key = source, destination
        if key not in routes:
            routes[key] = indexed_route(workbench_name, source, destination)
        return routes[key]

    for shop in indexed_shops(workbench_name):
        shop_map = shop.map_id
        if shop_maps is not None and shop_map not in shop_maps:
            continue
        legs = route(current, shop_map)
        if legs is None:
            continue
        if shop.entry != "ordinary" or shop.items is None:
            if len(legs) <= 1:
                nearby_unknown.append(shop.shop_id)
            continue
        shop_items = shop.items
        selected: dict[str, dict[str, object]] = {}
        missing: list[str] = []
        for role, maximum, fixed_key, percent_key in (
            ("hp", max_hp, "hp", "hpR"),
            ("mp", max_mp, "mp", "mpR"),
        ):
            candidates: list[tuple[tuple[bool, float, int], dict[str, object]]] = []
            for item_id in sorted(item_id for item_id in shop_items | stocked if 2000000 <= item_id < 3000000):
                if item_id not in facts_cache:
                    try:
                        facts_cache[item_id] = item_facts(workbench_name, item_id)
                    except SystemExit:
                        facts_cache[item_id] = None
                facts = facts_cache[item_id]
                if facts is None:
                    continue
                recovery = facts["recovery"]
                if not isinstance(recovery, dict):
                    continue
                amount = float(recovery[fixed_key]) + maximum * float(recovery[percent_key]) / 100
                if amount * 2 < maximum:
                    continue
                in_stock = counted(stacks, item_id) >= int(facts["stack_max"]) * SUPPLY_STACKS
                if item_id in shop_items or in_stock:
                    candidates.append(((item_id not in shop_items, amount, item_id), facts))
            if not candidates:
                missing.append(role)
                continue
            (_, amount, _), facts = min(candidates, key=lambda candidate: candidate[0])
            selected[role] = {**facts, "recovery_value": amount}
        if ammo_kind is not None and ammo_kind in AMMO_ITEMS:
            ammo_candidates = []
            for item_id in sorted((shop_items | stocked) & AMMO_ITEMS[ammo_kind]):
                facts = facts_cache.get(item_id)
                if facts is None:
                    facts = item_facts(workbench_name, item_id)
                    facts_cache[item_id] = facts
                if item_id not in shop_items and counted(stacks, item_id) < int(facts["stack_max"]) * SUPPLY_STACKS:
                    continue
                if facts.get("stack_max_explicit") is not True:
                    raise SystemExit(f"弹药最大堆叠未显式提供：{item_id}")
                info = facts["info"]
                attack = info.get("incPAD", 0) if isinstance(info, dict) else 0
                ammo_candidates.append(
                    (item_id in shop_items, int(attack) if type(attack) is int else 0, item_id, facts)
                )
            if not ammo_candidates:
                missing.append("ammo")
            else:
                _, _, _, selected["ammo"] = max(ammo_candidates, key=lambda candidate: candidate[:3])
        uncovered = {}
        for facts in selected.values():
            item_id = int(facts["item_id"])
            if item_id not in shop_items:
                uncovered[item_id] = uncovered.get(item_id, 0) + int(facts["stack_max"]) * SUPPLY_STACKS
        missing.extend(str(item) for item, target in uncovered.items() if counted(stacks, item) < target)
        if missing:
            reasons.append(f"{shop_map}:{','.join(missing)}")
            if len(legs) <= 1 and any(
                item_id in facts_cache and facts_cache[item_id] is None for item_id in shop_items
            ):
                nearby_unknown.append(shop.shop_id)
            continue
        return_legs = [] if resume_map is None or unfulfilled_ammo else route(shop_map, resume_map)
        if return_legs is None:
            continue
        portal_count, lower_bound = route_evidence(legs, start=start, end=shop.point)
        return_scroll = (
            {"item_id": RETURN_SCROLL_ITEM, "name": "回城卷轴", "stack_max": DEFAULT_CONSUME_STACK}
            if RETURN_SCROLL_ITEM in shop_items
            else None
        )
        candidate = {
            "shop_id": shop.shop_id,
            "npc": shop.name,
            "npc_id": shop.npc_id,
            "selected": selected,
            "return_scroll": return_scroll,
            "legs": legs,
            "unfulfilled_ammo": unfulfilled_ammo,
            "accepted_inventory_types": shop.buys["inventory_types"] if shop.buys["status"] == "yes" else [],
            "route_evidence": {
                "outbound_portals": portal_count,
                "onward_portals": len(return_legs),
                "outbound_straight_line_lower_bound": lower_bound,
            },
        }
        rank = (
            portal_count + len(return_legs),
            prefer_general and not shop.accepts({4}),
            lower_bound is None,
            lower_bound or 0,
            shop_map,
            shop.npc_id,
        )
        if best_rank is None or rank < best_rank:
            best_rank, best = rank, (shop_map, candidate)
    if nearby_unknown and (best is None or len(cast(list, best[1]["legs"])) > 1):
        raise SystemExit(f"附近店铺资料不完整：{sorted(set(nearby_unknown))}；不会改走远店，未移动、未交易")
    if best is not None and len(cast(list, best[1]["legs"])) > 1 and start is None:
        raise SystemExit("当前站位未确认，不会为了补给前往远店；未移动、未交易")
    if best is None:
        detail = "; ".join(reasons) if reasons else "全部不可达"
        raise SystemExit(f"没有可达且能完整供应本轮物品的商店：{detail}")
    return best


def route_payload(workbench_name: str, start: int, goal: int) -> dict[str, object]:
    waypoints = []
    for leg in route_legs(workbench_name, start, goal):
        portal_at = leg.get("portal_at") if isinstance(leg, dict) else None
        if (
            not isinstance(portal_at, list)
            or not portal_at
            or not isinstance(portal_at[0], list)
            or len(portal_at[0]) != 2
        ):
            raise SystemExit("world-map 路线缺少有效传送门坐标")
        waypoints.append(
            {"map": leg.get("from"), "portal": leg.get("portal"), "x": portal_at[0][0], "y": portal_at[0][1]}
        )
    return {"from": start, "goal": goal, "legs": waypoints}


def write_route(workbench_name: str, start: int, goal: int) -> Path:
    route_path = role_directory(workbench_name) / "bot/route.supply.json"
    route_path.parent.mkdir(parents=True, exist_ok=True)
    if CLIENT_ROOT is not None:
        route_path.write_text(
            json.dumps(route_payload(workbench_name, start, goal), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        return route_path
    result = subprocess.run(
        [
            sys.executable,
            str(WORKTREE / "tools/bot_route.py"),
            workbench_name,
            str(start),
            str(goal),
            "--output",
            str(route_path),
        ],
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        raise SystemExit(f"生成航点失败：{result.stderr[-300:]}")
    return route_path


def travel(workbench_name: str, goal: int, timeout_seconds: int, route_prepared: bool = False) -> None:
    if not route_prepared:
        write_route(workbench_name, read_character(workbench_name).get("map_id"), goal)
    result = workbench(
        workbench_name,
        "script",
        "run",
        str(IMAGE_BOT_ROOT / "legacy" / "supply_travel.lua"),
        "--seconds",
        str(timeout_seconds),
    )
    if result.returncode != 0:
        raise SystemExit(
            f"跨图失败，尚未购买；请先核对会话终态和当前位置，勿盲目重试。\nstdout: {result.stdout}\nstderr: {result.stderr}"
        )
    if read_character(workbench_name).get("map_id") != goal:
        raise SystemExit("跨图终态未确认到达目标，尚未购买；请核对会话和当前位置，勿盲目重试。")


def open_shop(workbench_name: str, npc_id: int, shop_map: int) -> None:
    """Approach an exact NPC, then use the native shop lifecycle command."""
    if npc_id <= 0 or shop_map <= 0:
        raise SystemExit("商店 NPC 或地图无效")
    bot_dir = bot_directory(workbench_name)
    target = bot_dir / "shop_target.conf"
    temporary = target.with_name(f".{target.name}.{os.getpid()}.tmp")
    temporary.write_text(f"map_id={shop_map}\nnpc_id={npc_id}\n", encoding="utf-8")
    os.replace(temporary, target)
    result = cli_json(
        workbench_name, "script", "run", str(IMAGE_BOT_ROOT / "legacy" / "shop_approach.lua"), "--seconds", "40"
    )
    script = result.get("script")
    if (
        result.get("status") != "completed"
        or not isinstance(script, dict)
        or script.get("control_released") is not True
    ):
        raise SystemExit(f"NPC 接近未确认完成与放键，尚未交易；请核对位置和会话：{result}")
    scene = cli_json(workbench_name, "inspect", "scene")
    player = scene.get("player")
    npcs = scene.get("npcs")
    matches = (
        [npc for npc in npcs if isinstance(npc, dict) and npc.get("template_id") == npc_id]
        if isinstance(npcs, list)
        else []
    )
    if (
        scene.get("map_id") != shop_map
        or scene.get("unavailable") not in (None, [])
        or not isinstance(scene.get("instance_id"), str)
        or type(scene.get("scene_generation")) is not int
        or not isinstance(player, dict)
        or len(matches) != 1
    ):
        raise SystemExit("接近后场景或精确 NPC 身份无法唯一确认，尚未交易")
    npc = matches[0]
    object_id = npc.get("object_id")
    coordinates = (player.get("x"), player.get("y"), npc.get("x"), npc.get("y"))
    if type(object_id) is not int or object_id <= 0 or any(type(value) not in (int, float) for value in coordinates):
        raise SystemExit("接近后 NPC object_id 或坐标不可用，尚未交易")
    player_x, player_y, npc_x, npc_y = cast(tuple[float, float, float, float], coordinates)
    if (player_x - npc_x) ** 2 + (player_y - npc_y) ** 2 > 100**2:
        raise SystemExit("接近后角色仍超出 NPC 安全交互距离，尚未交易")
    with _shop_interaction(workbench_name):
        opened = cli_json(
            workbench_name,
            "shop",
            "open",
            "--npc-object-id",
            str(object_id),
            "--npc-template-id",
            str(npc_id),
        )
    shop = read_shop(workbench_name)
    if (
        opened.get("opened") is not True
        or opened.get("changed") is not True
        or opened.get("already_open") is not False
        or shop.get("open") is not True
        or shop.get("npc_id") != npc_id
    ):
        raise SystemExit("原生商店必须由本次精确对象请求新打开且 NPC 身份确认，尚未交易")


def read_shop(workbench_name: str) -> dict[str, object]:
    return cli_json(workbench_name, "shop", "read")


def buy(workbench_name: str, item_id: int, count: int) -> dict[str, object]:
    with _shop_interaction(workbench_name):
        return cli_json(workbench_name, "shop", "buy", str(item_id), "--count", str(count))


def sell(
    workbench_name: str,
    item_id: int,
    count: int,
    slot: int | None = None,
    *,
    subject_fingerprint: str | None = None,
    dominator_slot: int | None = None,
    dominator_fingerprint: str | None = None,
    max_proceeds: int | None = None,
) -> dict[str, object]:
    arguments = ["shop", "sell", str(item_id), "--count", str(count)]
    if max_proceeds is not None:
        arguments.extend(["--max-proceeds", str(max_proceeds)])
    if slot is not None:
        arguments.extend(["--slot", str(slot)])
    if any(value is not None for value in (subject_fingerprint, dominator_slot, dominator_fingerprint)):
        if (
            not isinstance(subject_fingerprint, str)
            or type(dominator_slot) is not int
            or not isinstance(dominator_fingerprint, str)
        ):
            raise SystemExit("装备出售身份门禁参数不完整")
        arguments.extend(
            [
                "--subject-fingerprint",
                subject_fingerprint,
                "--dominator-slot",
                str(dominator_slot),
                "--dominator-fingerprint",
                dominator_fingerprint,
            ]
        )
    with _shop_interaction(workbench_name):
        return cli_json(workbench_name, *arguments)


def close_shop(workbench_name: str) -> None:
    with _shop_interaction(workbench_name):
        result = workbench(workbench_name, "shop", "close")
    if result.returncode != 0:
        raise SystemExit(f"关闭商店失败，保持停手并核对现场，交易可能已发生：{result.stdout} {result.stderr}")
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SystemExit("商店关闭结果不可读，保持停手并核对现场；交易可能已发生") from error
    if (
        not isinstance(payload, dict)
        or not isinstance(payload.get("data"), dict)
        or payload["data"].get("closed") is not True
    ):
        raise SystemExit("商店关闭未确认，保持停手并核对现场；交易可能已发生")


EQUIPMENT_STAT_FIELDS = (
    "strength",
    "dexterity",
    "intelligence",
    "luck",
    "max_hp",
    "max_mp",
    "weapon_attack",
    "magic_attack",
    "weapon_defense",
    "magic_defense",
    "accuracy",
    "avoidability",
    "hands",
    "speed",
    "jump",
)


def _atomic_json(path: Path, payload: dict[str, object]) -> None:
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(payload, ensure_ascii=False, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def _json_integer(value: object) -> int | None:
    if type(value) is int:
        return value
    if type(value) is float and value.is_integer():
        return int(value)
    return None


def _equipment_fingerprint(item: dict[str, object]) -> str | None:
    equipment = item.get("equipment")
    value = equipment.get("instance_fingerprint") if isinstance(equipment, dict) else None
    return value if isinstance(value, str) and re.fullmatch(r"[0-9a-f]{32}", value) else None


def _equipment_reference_identity(reference: object) -> tuple[str, str, str, str, str, str] | None:
    if not isinstance(reference, str):
        return None
    fields = reference.split("|")
    if (
        len(fields) != 9
        or fields[0] != "eq1"
        or not all(fields[index] for index in (1, 2, 3, 4, 7, 8))
        or re.fullmatch(r"[0-9a-f]{32}", fields[7]) is None
        or re.fullmatch(r"[0-9a-fA-F]+", fields[8]) is None
    ):
        return None
    return fields[1], fields[2], fields[3], fields[4], fields[7], fields[8].lower()


def _equipment_item_identity(item: dict[str, object]) -> tuple[str, str, str, str, str, str] | None:
    equipment = item.get("equipment")
    return _equipment_reference_identity(equipment.get("object_ref") if isinstance(equipment, dict) else None)


def _freeze_purchase_fence(bot_dir: Path, session_id: str, error: str) -> None:
    done = bot_dir / "equipment-purchases/done" / f"{session_id}.json"
    if not done.is_file():
        return
    fence = json.loads(done.read_text(encoding="utf-8"))
    if not isinstance(fence, dict):
        return
    fence.update({"status": "unknown", "error": error})
    _atomic_json(done, fence)
    unknown = bot_dir / "equipment-purchases/unknown" / done.name
    unknown.parent.mkdir(parents=True, exist_ok=True)
    os.replace(done, unknown)


def sell_ready_equipment(workbench_name: str, apply: bool) -> dict[str, object]:
    """Consume resident dominance proofs only against an already-open ordinary shop."""
    bot_dir = bot_directory(workbench_name)
    root = bot_dir / "equipment-sales"
    directories = {status: root / status for status in ("ready", "pending", "done", "unknown")}
    ready = sorted(directories["ready"].glob("*.json")) if directories["ready"].is_dir() else []
    blocked = sorted((*directories["pending"].glob("*.json"), *directories["unknown"].glob("*.json")))
    report: dict[str, object] = {
        "ready": [path.stem for path in ready],
        "blocked": [path.stem for path in blocked],
        "dry_run": not apply,
        "results": [],
    }
    if blocked:
        raise SystemExit("存在未决或未知装备出售，禁止继续自动交易：" + ", ".join(path.stem for path in blocked))
    if not apply:
        return report
    for directory in directories.values():
        directory.mkdir(parents=True, exist_ok=True)
    results = cast(list[dict[str, object]], report["results"])
    for source in ready:
        pending = directories["pending"] / source.name
        unknown = directories["unknown"] / source.name
        done = directories["done"] / source.name
        if pending.exists() or unknown.exists() or done.exists():
            raise SystemExit(f"装备出售证明状态冲突：{source.stem}")
        os.rename(source, pending)
        try:
            proof = json.loads(pending.read_text(encoding="utf-8"))
            dominator = proof.get("dominator") if isinstance(proof, dict) else None
            item_id = _json_integer(proof.get("item_id")) if isinstance(proof, dict) else None
            dominator_item_id = _json_integer(dominator.get("item_id")) if isinstance(dominator, dict) else None
            dominator_slot = _json_integer(dominator.get("slot")) if isinstance(dominator, dict) else None
            if (
                not isinstance(proof, dict)
                or proof.get("schema") != 1
                or proof.get("proof_id") != source.stem
                or proof.get("quantity") != 1
                or proof.get("inventory_type") != 1
                or item_id is None
                or not isinstance(proof.get("content_signature"), str)
                or re.fullmatch(r"[0-9a-f]{32}", str(proof.get("content_signature"))) is None
                or proof.get("source") != "dominated_swap"
                or proof.get("rule_version") != 1
                or not isinstance(dominator, dict)
                or dominator.get("inventory_type") != 1
                or dominator_item_id is None
                or dominator_slot is None
                or dominator_slot >= 0
                or not isinstance(dominator.get("content_signature"), str)
                or re.fullmatch(r"[0-9a-f]{32}", str(dominator.get("content_signature"))) is None
            ):
                raise SystemExit(f"装备出售证明无效：{source.stem}")
            inventory = read_inventory(workbench_name)
            items = cast(list[dict[str, object]], inventory["items"])
            equipped = cast(list[dict[str, object]], inventory["equipped"])
            subjects = [
                item
                for item in items
                if item.get("inventory_type") == 1
                and item.get("item_id") == item_id
                and type(item.get("slot")) is int
                and int(item["slot"]) > 0
                and item.get("quantity") == 1
                and _equipment_fingerprint(item) == proof["content_signature"]
            ]
            dominators = [
                item
                for item in equipped
                if item.get("inventory_type") == 1
                and item.get("item_id") == dominator_item_id
                and item.get("slot") == dominator_slot
                and item.get("quantity") == 1
                and _equipment_fingerprint(item) == dominator["content_signature"]
            ]
            if not subjects or len(dominators) != 1:
                raise SystemExit(f"revalidation_rejected:装备出售现场身份不匹配：{source.stem}")
            subject = min(subjects, key=lambda item: int(item["slot"]))
        except (OSError, ValueError, json.JSONDecodeError, SystemExit) as error:
            if pending.exists():
                os.replace(pending, unknown)
            raise SystemExit(f"装备出售重验拒绝，证明已冻结且不得重放：{source.stem}：{error}") from error
        try:
            transaction = sell(
                workbench_name,
                item_id,
                1,
                int(subject["slot"]),
                subject_fingerprint=str(proof["content_signature"]),
                dominator_slot=dominator_slot,
                dominator_fingerprint=str(dominator["content_signature"]),
            )
            if (
                transaction.get("completed") is not True
                or transaction.get("trade_result") is not True
                or transaction.get("slot_cleared") is not True
            ):
                raise SystemExit(f"装备出售结果未确认：{source.stem}")
            os.rename(pending, done)
            results.append({"proof_id": source.stem, "slot": subject["slot"], "receipt": transaction})
        except (OSError, ValueError, SystemExit) as error:
            if pending.exists():
                os.replace(pending, unknown)
            raise SystemExit(f"装备出售交易结果未知，证明已隔离且不得重放：{source.stem}：{error}") from error
    return report


def _equipment_instance(item: dict[str, object]) -> dict[str, object] | None:
    equipment = item.get("equipment")
    if not isinstance(equipment, dict) or item.get("inventory_type") != 1 or type(item.get("item_id")) is not int:
        return None
    slots = equipment.get("body_slots")
    stats = equipment.get("stats")
    if not isinstance(stats, dict):
        stats = {field: equipment.get(field) for field in EQUIPMENT_STAT_FIELDS}
    requirements = equipment.get("requirements")
    if (
        equipment.get("ordinary") is not True
        or not isinstance(slots, list)
        or len(slots) != 1
        or type(slots[0]) is not int
        or slots[0] >= 0
        or not isinstance(stats, dict)
        or any(type(stats.get(field)) not in (int, float) for field in EQUIPMENT_STAT_FIELDS)
        or not isinstance(requirements, dict)
        or equipment.get("requirements_known") is not True
        or type(equipment.get("remaining_upgrade_slots")) is not int
        or not isinstance(equipment.get("expiration"), str)
    ):
        return None
    if slots[0] == -11 and type(equipment.get("attack_speed")) is not int:
        return None
    return {
        "item_id": item["item_id"],
        "slot": item.get("slot"),
        "destination_slot": slots[0],
        "fingerprint": _equipment_fingerprint(item),
        "stats": stats,
        "requirements": requirements,
        "remaining_upgrade_slots": equipment["remaining_upgrade_slots"],
        "attack_speed": equipment.get("attack_speed"),
        "expiration": equipment["expiration"],
    }


def _static_equipment(item: dict[str, object]) -> dict[str, object] | None:
    equipment = item.get("equipment")
    if not isinstance(equipment, dict) or equipment.get("facts_complete") is not True:
        return None
    synthetic = {
        "inventory_type": 1,
        "item_id": item.get("id"),
        "slot": 1,
        "equipment": {**equipment, "instance_fingerprint": "0" * 32},
    }
    return _equipment_instance(synthetic)


def _equipment_equivalent(left: dict[str, object], right: dict[str, object]) -> bool:
    if (
        left["destination_slot"] != right["destination_slot"]
        or int(left["item_id"]) // 10000 != int(right["item_id"]) // 10000
        or left["remaining_upgrade_slots"] != right["remaining_upgrade_slots"]
        or left.get("attack_speed") != right.get("attack_speed")
    ):
        return False
    left_expiration, right_expiration = (
        str(left["expiration"]).lstrip("0") or "0",
        str(right["expiration"]).lstrip("0") or "0",
    )
    return left_expiration == right_expiration and all(
        float(cast(dict[str, object], left["stats"])[field]) == float(cast(dict[str, object], right["stats"])[field])
        for field in EQUIPMENT_STAT_FIELDS
    )


def _equipment_requirement_now(
    candidate: dict[str, object], character: dict[str, int | str | None], equipped: list[dict[str, object]]
) -> bool:
    requirements = cast(dict[str, object], candidate["requirements"])
    required_job = requirements.get("job")
    job = character.get("job")
    if type(required_job) is not int or type(job) is not int:
        return False
    group = job // 100
    mask = {1: 1, 2: 2, 3: 4, 4: 8, 5: 16}.get(group)
    if required_job != 0 and (mask is None or required_job // mask % 2 != 1):
        return False
    if type(requirements.get("pop")) is not int or int(requirements["pop"]) > 0:
        return False
    if (
        type(requirements.get("level")) is not int
        or type(character.get("level")) is not int
        or int(character["level"]) < int(requirements["level"])
    ):
        return False
    replacement = int(candidate["destination_slot"])
    candidate_stats = cast(dict[str, object], candidate["stats"])
    for field in ("strength", "dexterity", "intelligence", "luck"):
        base = character.get(field)
        required = requirements.get(field)
        if type(base) is not int or type(required) is not int or type(candidate_stats.get(field)) not in (int, float):
            return False
        before = after = int(base)
        for raw in equipped:
            raw_slot = raw.get("slot")
            current = _equipment_instance(raw)
            if type(raw_slot) is not int or raw_slot < -19:
                continue
            if current is None or type(current.get("slot")) is not int:
                return False
            value = cast(dict[str, object], current["stats"]).get(field)
            if type(value) not in (int, float):
                return False
            before += int(value)
            if int(current["slot"]) != replacement:
                after += int(value)
        after += int(candidate_stats[field])
        if before < required or after < required:
            return False
    return True


def _strict_equipment_upgrade(candidate: dict[str, object], current: dict[str, object]) -> bool:
    if candidate["destination_slot"] != current["destination_slot"]:
        return False
    candidate_category, current_category = int(candidate["item_id"]) // 10000, int(current["item_id"]) // 10000
    if candidate["destination_slot"] == -5 and candidate_category != current_category:
        return False
    if candidate["destination_slot"] == -11 and (
        candidate_category != current_category
        or type(candidate.get("attack_speed")) is not int
        or type(current.get("attack_speed")) is not int
        or int(candidate["attack_speed"]) > int(current["attack_speed"])
    ):
        return False
    candidate_expiration, current_expiration = str(candidate["expiration"]), str(current["expiration"])
    if not candidate_expiration.isdecimal() or not current_expiration.isdecimal():
        return False
    candidate_expiration, current_expiration = (
        candidate_expiration.lstrip("0") or "0",
        current_expiration.lstrip("0") or "0",
    )
    # 与 resident 相同，按原生 FILETIME 十进制值比较；永久装备使用 V17 的实际哨兵值。
    expiration_order = (len(candidate_expiration) > len(current_expiration)) - (
        len(candidate_expiration) < len(current_expiration)
    )
    if expiration_order == 0:
        expiration_order = (candidate_expiration > current_expiration) - (candidate_expiration < current_expiration)
    if expiration_order < 0 or int(candidate["remaining_upgrade_slots"]) < int(current["remaining_upgrade_slots"]):
        return False
    better = (
        expiration_order > 0
        or candidate["destination_slot"] == -11
        and int(candidate["attack_speed"]) < int(current["attack_speed"])
    )
    candidate_stats, current_stats = (
        cast(dict[str, object], candidate["stats"]),
        cast(dict[str, object], current["stats"]),
    )
    for field in EQUIPMENT_STAT_FIELDS:
        if float(candidate_stats[field]) < float(current_stats[field]):
            return False
        if float(candidate_stats[field]) > float(current_stats[field]):
            better = True
    return better


def cleanup_inventory(
    workbench_name: str,
    policy: CleanupPolicy,
    dry_run: bool,
    *,
    expected_npc: int | None = None,
    accepted_types: set[int] | None = None,
) -> dict[str, object]:
    """Plan and optionally sell whole slots selected by the automatic protection policy."""
    bot_dir = bot_directory(workbench_name)
    pending = bot_dir / CLEANUP_PENDING
    if pending.exists():
        raise SystemExit(f"清包上次结果未核对，禁止继续交易：{pending}")
    inventory = read_inventory(workbench_name)
    items = cast(list[dict[str, object]], inventory["items"])
    equipped = cast(list[dict[str, object]], inventory["equipped"])
    # Equipment candidates need live character facts for the domination check even when the
    # caller did not list any item ids.
    character = read_character(workbench_name)
    sales_root = bot_dir / "equipment-sales"
    if any(any((sales_root / state).glob("*.json")) for state in ("pending", "unknown")):
        raise SystemExit("存在未决或未知装备出售，禁止继续策略清包")
    reserved: set[str] = set()
    for state in ("ready", "done"):
        for path in (sales_root / state).glob("*.json"):
            proof = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(proof, dict) or not isinstance(proof.get("content_signature"), str):
                raise SystemExit(f"旧装备出售证明无法读取，停止清包：{path.name}")
            reserved.add(proof["content_signature"])

    catalog: dict[int, dict[str, object]] = {}
    sales: list[CleanupSale] = []
    kept: list[dict[str, object]] = []
    remaining_count = policy.max_count
    for raw in items:
        item_id, slot, quantity = raw.get("item_id"), raw.get("slot"), raw.get("quantity")
        if type(item_id) is not int or (policy.item_ids and item_id not in policy.item_ids):
            continue
        kind = item_id // 1_000_000
        if accepted_types is not None and kind not in accepted_types:
            kept.append({"item_id": item_id, "slot": slot, "reason": "shop_acceptance_unconfirmed"})
            continue
        if (
            raw.get("inventory_type") != kind
            or type(slot) is not int
            or slot <= 0
            or type(quantity) is not int
            or not 0 < quantity <= PURCHASE_CHUNK
            or sum(item.get("inventory_type") == kind and item.get("slot") == slot for item in items) != 1
        ):
            kept.append({"item_id": item_id, "slot": slot, "reason": "slot_unknown"})
            continue
        sale = None
        if is_protected(item_id) or kind == 2 and item_id // 10000 not in (200, 201, 202):
            reason = "protected_item"
        else:
            if item_id not in catalog:
                catalog[item_id] = cli_json(workbench_name, "inspect", "item", str(item_id))
            facts = catalog[item_id]
            info, spec = facts.get("info"), facts.get("spec")
            if facts.get("id") != item_id or facts.get("unavailable") != [] or not isinstance(info, dict) or not info:
                reason = "static_facts_unknown"
            elif any(
                info.get(flag, 0) != 0
                for flag in (
                    "quest",
                    "questItem",
                    "cash",
                    "tradeBlock",
                    "notSale",
                    "only",
                    "onlyEquip",
                    "expireOnLogout",
                    "timeLimited",
                    "accountSharable",
                    "setItemID",
                    "superiorEqp",
                )
            ):
                reason = "protected_item"
            elif kind == 2 and (
                not isinstance(spec, dict)
                or not spec
                or any(key in spec for key in ("hp", "mp", "hpR", "mpR", "moveTo"))
            ):
                reason = "protected_or_unknown_consumable"
            elif kind != 1:
                sale = CleanupSale(item_id, slot, quantity)
            else:
                subject, template = _equipment_instance(raw), _static_equipment(facts)
                details = cast(dict[str, object], raw.get("equipment"))
                reason = "equipment_unknown_or_protected"
                if (
                    quantity == 1
                    and subject is not None
                    and template is not None
                    and subject["destination_slot"] == template["destination_slot"]
                    and subject["requirements"] == template["requirements"]
                    and details.get("upgrade_count") == 0
                    and isinstance(subject["fingerprint"], str)
                    and subject["fingerprint"] not in reserved
                    and _equipment_requirement_now(subject, character, equipped)
                ):
                    matches = [item for item in equipped if item.get("slot") == subject["destination_slot"]]
                    dominator = _equipment_instance(matches[0]) if len(matches) == 1 else None
                    reason = "not_strictly_dominated"
                    if (
                        dominator is not None
                        and isinstance(dominator["fingerprint"], str)
                        and matches[0].get("quantity") == 1
                        and _equipment_requirement_now(dominator, character, equipped)
                        and _strict_equipment_upgrade(dominator, subject)
                    ):
                        sale = CleanupSale(
                            item_id, slot, 1, subject["fingerprint"], int(dominator["slot"]), dominator["fingerprint"]
                        )
        if sale is None or sale.quantity > remaining_count:
            kept.append({"item_id": item_id, "slot": slot, "reason": reason if sale is None else "count_limit"})
        else:
            sales.append(sale)
            remaining_count -= sale.quantity

    results: list[dict[str, object]] = []
    skipped: list[dict[str, object]] = []
    report: dict[str, object] = {
        "dry_run": dry_run,
        "max_count": policy.max_count,
        "max_proceeds": policy.max_proceeds,
        "candidates": [asdict(sale) for sale in sales],
        "kept": kept,
        "results": results,
        "skipped": skipped,
        "proceeds": 0,
    }
    if dry_run or not sales:
        return report
    shop = read_shop(workbench_name)
    if (
        shop.get("open") is not True
        or shop.get("unavailable")
        or not shop.get("window")
        or expected_npc is not None
        and shop.get("npc_id") != expected_npc
    ):
        raise SystemExit("清包须在已核对的普通商店内执行，未出售")
    bot_dir.mkdir(exist_ok=True)
    with pending.open("x", encoding="utf-8") as file:
        json.dump({"status": "started", **report}, file, ensure_ascii=False)
    proceeds = 0
    for sale in sales:
        target = asdict(sale)
        if proceeds == policy.max_proceeds:
            skipped.append({**target, "reason": "proceeds_limit"})
            continue
        _atomic_json(pending, {"status": "pending", **report, "in_flight": target})
        try:
            receipt = sell(
                workbench_name,
                sale.item_id,
                sale.quantity,
                sale.slot,
                subject_fingerprint=sale.subject_fingerprint,
                dominator_slot=sale.dominator_slot,
                dominator_fingerprint=sale.dominator_fingerprint,
                max_proceeds=policy.max_proceeds - proceeds,
            )
            before, after = receipt.get("mesos_before"), receipt.get("mesos_after")
            if (
                receipt.get("completed") is not True
                or receipt.get("trade_result") is not True
                or receipt.get("slot_quantity_after") != 0
                or receipt.get("slot_quantity_before") != sale.quantity
                or receipt.get("inventory_slot") != sale.slot
                or receipt.get("item_id") != sale.item_id
                or type(before) is not int
                or type(after) is not int
                or not 0 <= after - before <= policy.max_proceeds - proceeds
            ):
                raise SystemExit(f"出售回执未确认目标槽位和金币：{receipt}")
        except (SystemExit, OSError) as error:
            details = error.error if isinstance(error, CliCommandError) else None
            if isinstance(details, dict) and details.get("code") == "shop_action_rejected":
                reason = details.get("details")
                if isinstance(reason, dict) and reason.get("reason") == "shop_sell_proceeds_limit":
                    skipped.append({**target, "reason": "proceeds_limit", "receipt": details})
                    continue
            _atomic_json(pending, {"status": "unknown", **report, "in_flight": target, "error": str(error)})
            raise CleanupUnconfirmed(f"清包出售未确认，保持商店现场且不得重放；请核对 {pending}：{error}") from error
        proceeds += after - before
        report["proceeds"] = proceeds
        results.append(receipt)
    _atomic_json(pending, {"status": "completed", **report})
    pending.replace(bot_dir / "cleanup-last-receipt.json")
    return report


def equipment_purchase_plan(
    workbench_name: str,
    npc_id: int,
    item_ids: list[int],
    max_cost: int,
    mesos_reserve: int,
) -> dict[str, object]:
    """Plan one safe equipment purchase from the already-open, exact NPC shop."""
    if npc_id <= 0 or max_cost < 0 or mesos_reserve < 0 or not item_ids or any(item <= 0 for item in item_ids):
        raise SystemExit("装备商店配置无效")
    shop = read_shop(workbench_name)
    if (
        shop.get("open") is not True
        or shop.get("npc_id") != npc_id
        or shop.get("busy") is True
        or shop.get("quantity_dialog") is not None
        or shop.get("unavailable") not in (None, [])
    ):
        raise SystemExit("当前打开商店与已核验装备商店不一致")
    inventory = read_inventory(workbench_name)
    items = cast(list[dict[str, object]], inventory["items"])
    equipped_raw = cast(list[dict[str, object]], inventory["equipped"])
    capacities = cast(dict[str, object], inventory["capacities"])
    equipment_capacity = capacities.get("1")
    used_slots = len([item for item in items if item.get("inventory_type") == 1 and type(item.get("slot")) is int])
    if type(equipment_capacity) is not int or used_slots >= equipment_capacity:
        raise SystemExit("装备栏没有空槽，未购买")
    character = read_character(workbench_name)
    wallet = character.get("mesos")
    if type(wallet) is not int or wallet < 0:
        raise SystemExit("金币观察未知，未购买")
    equipped_by_slot: dict[int, dict[str, object]] = {}
    for raw in equipped_raw:
        normalized = _equipment_instance(raw)
        if normalized is not None and type(normalized.get("slot")) is int:
            equipped_by_slot[int(normalized["slot"])] = normalized
    buy_items = shop.get("buy_items")
    if not isinstance(buy_items, list) or any(not isinstance(offer, dict) for offer in buy_items):
        raise SystemExit("商店商品观察无效，未购买")
    offers = [offer for offer in cast(list[dict[str, object]], buy_items) if offer.get("item_id") in item_ids]
    eligible_internal: list[tuple[dict[str, object], dict[str, object]]] = []
    for offer in offers:
        item_id, price = offer.get("item_id"), offer.get("unit_price")
        if type(item_id) is not int or type(price) is not int or price < 0 or offer.get("bundle_quantity") != 1:
            continue
        catalog = cli_json(workbench_name, "inspect", "item", str(item_id))
        candidate = _static_equipment(catalog)
        if candidate is None:
            continue
        current = equipped_by_slot.get(int(candidate["destination_slot"]))
        if (
            current is None
            or not isinstance(current.get("fingerprint"), str)
            or not _equipment_requirement_now(candidate, character, equipped_raw)
            or not _strict_equipment_upgrade(candidate, current)
        ):
            continue
        if price > max_cost or wallet - price < mesos_reserve:
            continue
        already_owned = False
        for raw in items:
            owned = _equipment_instance(raw)
            if owned is None or owned["destination_slot"] != candidate["destination_slot"]:
                continue
            if (
                _equipment_requirement_now(owned, character, equipped_raw)
                and _strict_equipment_upgrade(owned, current)
                and (_equipment_equivalent(owned, candidate) or _strict_equipment_upgrade(owned, candidate))
            ):
                already_owned = True
                break
        if already_owned:
            continue
        eligible_internal.append(
            (
                {
                    "item_id": item_id,
                    "name": catalog.get("name"),
                    "unit_price": price,
                    "npc_id": npc_id,
                    "destination_slot": candidate["destination_slot"],
                    "current_item_id": current["item_id"],
                    "current_fingerprint": current["fingerprint"],
                    "metadata_sources": catalog.get("metadata_sources", []),
                },
                candidate,
            )
        )
    maximal = [
        pair
        for pair in eligible_internal
        if not any(other is not pair and _strict_equipment_upgrade(other[1], pair[1]) for other in eligible_internal)
    ]
    eligible = [entry for entry, _candidate in eligible_internal]
    eligible.sort(key=lambda entry: (int(entry["destination_slot"]), int(entry["item_id"])))
    selected = maximal[0][0] if len(maximal) == 1 else None
    return {
        "npc_id": npc_id,
        "wallet": wallet,
        "mesos_reserve": mesos_reserve,
        "equipment_capacity": equipment_capacity,
        "equipment_used": used_slots,
        "candidate": selected,
        "eligible": eligible,
        "ambiguous": len(maximal) > 1,
    }


def purchase_equipment_at_open_shop(
    workbench_name: str,
    transaction_id: str,
    npc_id: int,
    item_ids: list[int],
    max_cost: int,
    mesos_reserve: int,
    apply: bool,
) -> dict[str, object]:
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", transaction_id):
        raise SystemExit("装备购买事务 ID 无效")
    plan = equipment_purchase_plan(workbench_name, npc_id, item_ids, max_cost, mesos_reserve)
    if not apply or plan["candidate"] is None:
        return {"dry_run": not apply, "plan": plan}
    bot_dir = bot_directory(workbench_name)
    root = bot_dir / "equipment-purchases"
    directories = {status: root / status for status in ("pending", "done", "unknown")}
    for directory in directories.values():
        directory.mkdir(parents=True, exist_ok=True)
    unsettled_done = []
    for path in directories["done"].glob("*.json"):
        try:
            stored = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            unsettled_done.append(path)
            continue
        if not isinstance(stored, dict) or stored.get("status") != "resident_equipped":
            unsettled_done.append(path)
    if any(directories["unknown"].glob("*.json")) or any(directories["pending"].glob("*.json")) or unsettled_done:
        raise SystemExit("存在未决或未知装备购买，禁止继续自动购买")
    paths = {status: directory / f"{transaction_id}.json" for status, directory in directories.items()}
    if any(path.exists() for path in paths.values()):
        raise SystemExit("装备购买事务已存在，禁止重放")
    candidate = cast(dict[str, object], plan["candidate"])
    before = read_inventory(workbench_name)
    before_items = cast(list[dict[str, object]], before["items"])
    current_matches = [
        item
        for item in cast(list[dict[str, object]], before["equipped"])
        if item.get("slot") == candidate["destination_slot"]
        and item.get("item_id") == candidate["current_item_id"]
        and _equipment_fingerprint(item) == candidate["current_fingerprint"]
    ]
    if len(current_matches) != 1:
        raise SystemExit("revalidation_rejected:当前装备已变化，未发布购买")
    shop = read_shop(workbench_name)
    current_buy_items = shop.get("buy_items")
    if not isinstance(current_buy_items, list) or any(not isinstance(offer, dict) for offer in current_buy_items):
        raise SystemExit("revalidation_rejected:商店商品观察无效，未发布购买")
    offers = [
        offer
        for offer in cast(list[dict[str, object]], current_buy_items)
        if offer.get("item_id") == candidate["item_id"]
        and offer.get("unit_price") == candidate["unit_price"]
        and offer.get("bundle_quantity") == 1
    ]
    if shop.get("open") is not True or shop.get("npc_id") != npc_id or len(offers) != 1:
        raise SystemExit("revalidation_rejected:商店身份、商品或报价已变化，未发布购买")
    scene = cli_json(workbench_name, "inspect", "scene")
    character = read_character(workbench_name)
    if (
        character.get("map_id") != scene.get("map_id")
        or type(scene.get("scene_generation")) is not int
        or not isinstance(scene.get("instance_id"), str)
        or character.get("mesos") != plan["wallet"]
    ):
        raise SystemExit("revalidation_rejected:地图、场景或钱包已变化，未发布购买")
    before_refs = {
        equipment.get("object_ref")
        for item in before_items
        if item.get("item_id") == candidate["item_id"]
        for equipment in [item.get("equipment")]
        if isinstance(equipment, dict)
        if isinstance(equipment.get("object_ref"), str)
    }
    window = shop.get("window") if isinstance(shop.get("window"), dict) else {}
    if not isinstance(window.get("instance_ref"), str):
        raise SystemExit("revalidation_rejected:商店窗口身份未知，未发布购买")
    fence: dict[str, object] = {
        "schema": 1,
        "transaction_id": transaction_id,
        "status": "pending",
        "npc_id": npc_id,
        "item_id": candidate["item_id"],
        "quote": candidate["unit_price"],
        "quantity": 1,
        "mesos_before": plan["wallet"],
        "map_id": character["map_id"],
        "scene_generation": scene["scene_generation"],
        "scene_instance_id": scene.get("instance_id"),
        "shop_window": window.get("instance_ref"),
        "destination_slot": candidate["destination_slot"],
        "current_item_id": candidate["current_item_id"],
        "current_fingerprint": candidate["current_fingerprint"],
        "metadata_sources": candidate["metadata_sources"],
    }
    try:
        with paths["pending"].open("x", encoding="utf-8") as file:
            json.dump(fence, file, ensure_ascii=False, sort_keys=True)
            file.write("\n")
    except FileExistsError as error:
        raise SystemExit("装备购买事务已被处理，禁止重放") from error
    try:
        transaction = buy(workbench_name, int(candidate["item_id"]), 1)
        if (
            transaction.get("completed") is not True
            or transaction.get("trade_result") is not True
            or transaction.get("count") != 1
            or transaction.get("shop_quote") != candidate["unit_price"]
            or transaction.get("quantity_after") != int(transaction.get("quantity_before", -1)) + 1
            or transaction.get("mesos_before") != plan["wallet"]
            or transaction.get("mesos_after") != int(plan["wallet"]) - int(candidate["unit_price"])
        ):
            raise SystemExit("装备购买结果未确认")
        after = read_inventory(workbench_name)
        added = []
        for item in cast(list[dict[str, object]], after["items"]):
            equipment = item.get("equipment")
            if (
                item.get("inventory_type") != 1
                or item.get("item_id") != candidate["item_id"]
                or not isinstance(equipment, dict)
                or equipment.get("object_ref") in before_refs
            ):
                continue
            fingerprint = _equipment_fingerprint(item)
            if (
                type(item.get("slot")) is int
                and int(item["slot"]) > 0
                and fingerprint is not None
                and isinstance(equipment.get("object_ref"), str)
            ):
                added.append({"slot": item["slot"], "object_ref": equipment["object_ref"], "fingerprint": fingerprint})
        if len(added) != 1:
            raise SystemExit("成交后新增装备实例不唯一")
        fence.update({"status": "confirmed", "receipt": transaction, "purchased_instance": added[0]})
        _atomic_json(paths["pending"], fence)
        os.rename(paths["pending"], paths["done"])
        return {"dry_run": False, "plan": plan, "purchase": fence}
    except (OSError, ValueError, SystemExit) as error:
        fence.update({"status": "unknown", "error": str(error)})
        if paths["pending"].exists():
            _atomic_json(paths["pending"], fence)
            os.replace(paths["pending"], paths["unknown"])
        raise SystemExit(f"装备购买结果未知，已持久隔离且不得重放：{error}") from error


def proportional_counts(
    needs: dict[int, int],
    prices: dict[int, int],
    stack_maxes: dict[int, int],
    inventory: dict[str, object],
    budget: int,
    max_count: int,
) -> tuple[dict[int, int], float]:
    total_count = sum(needs.values())
    total_cost = sum(needs[item_id] * prices[item_id] for item_id in needs)
    scale_limit = min(
        1.0,
        max_count / total_count if total_count else 1.0,
        budget / total_cost if total_cost else 1.0,
    )
    items = cast(list[dict[str, object]], inventory["items"])
    capacities = cast(dict[str, object], inventory["capacities"])
    consume_capacity = capacities.get("2")
    if type(consume_capacity) is not int:
        raise SystemExit("消费栏容量未知，未购买")
    consume_items = [item for item in items if item.get("inventory_type") == 2]
    free_slots = max(0, consume_capacity - len(consume_items))
    existing_room = {
        item_id: sum(
            max(0, stack_maxes[item_id] - int(item["quantity"]))
            for item in consume_items
            if item.get("item_id") == item_id and type(item.get("quantity")) is int
        )
        for item_id in needs
    }

    def quantities(scale: float) -> dict[int, int]:
        return {item_id: min(gap, math.floor(gap * scale)) for item_id, gap in needs.items()}

    def fits(counts: dict[int, int]) -> bool:
        slots = sum(
            math.ceil(max(0, count - existing_room[item_id]) / stack_maxes[item_id])
            for item_id, count in counts.items()
        )
        return slots <= free_slots

    lower, upper = 0.0, scale_limit
    if not fits(quantities(upper)):
        for _ in range(48):
            middle = (lower + upper) / 2
            if fits(quantities(middle)):
                lower = middle
            else:
                upper = middle
        scale_limit = lower
    planned = quantities(scale_limit)
    if any(gap > 0 and planned[item_id] == 0 for item_id, gap in needs.items()):
        return {item_id: 0 for item_id in needs}, 0.0
    return planned, scale_limit


def publishable_plan_identity(workbench_name: str) -> tuple[int, int, str] | None:
    plan_path = bot_directory(workbench_name) / "plan.conf"
    plan_text = plan_path.read_text(encoding="utf-8") if plan_path.is_file() else ""

    def field(name: str) -> str | None:
        lines = [line for line in plan_text.splitlines() if line.partition("=")[0].strip() == name]
        if not lines:
            return None
        if len(lines) != 1 or (match := re.fullmatch(rf"\s*{name}\s*=\s*(\d+)\s*", lines[0])) is None:
            raise SystemExit(f"角色计划 {name} 非法或不唯一；补给未配置")
        return match.group(1)

    hunt_map, safe_map = field("hunt_map"), field("safe_map")
    if hunt_map is None or safe_map is None:
        return None
    revision = field("plan_revision")
    return int(hunt_map), int(safe_map), revision if revision is not None else "0"


def plan_identity(workbench_name: str) -> tuple[int, int, str]:
    plan_path = bot_directory(workbench_name) / "plan.conf"
    plan_text = plan_path.read_text(encoding="utf-8") if plan_path.is_file() else ""
    hunts = re.findall(r"^\s*hunt_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    safes = re.findall(r"^\s*safe_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    revisions = re.findall(r"^\s*plan_revision\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    if len(hunts) != 1:
        raise SystemExit("角色计划缺少唯一 hunt_map；未配置")
    if len(safes) != 1:
        raise SystemExit("角色计划缺少唯一 safe_map；未配置")
    if len(revisions) > 1:
        raise SystemExit("角色计划存在重复 plan_revision；未配置")
    return int(hunts[0]), int(safes[0]), revisions[0] if revisions else "0"


def supply_config_text(plan: dict[str, object], *, hunt_map: int, safe_map: int, plan_revision: str | int) -> str:
    roles = plan.get("roles")
    character_id = plan.get("character_id")
    max_hp, max_mp = plan.get("max_hp"), plan.get("max_mp")
    weapon_category = plan.get("weapon_category")
    if (
        not isinstance(roles, dict)
        or not isinstance(roles.get("hp"), dict)
        or not isinstance(roles.get("mp"), dict)
        or type(character_id) is not int
        or character_id <= 0
        or type(max_hp) is not int
        or max_hp <= 0
        or type(max_mp) is not int
        or max_mp <= 0
        or type(hunt_map) is not int
        or hunt_map < 0
        or type(safe_map) is not int
        or safe_map < 0
        or type(weapon_category) is not int
        or weapon_category < 0
    ):
        raise SystemExit("补给计划身份或角色属性不完整，未发布")
    revision = str(plan_revision)
    if not re.fullmatch(r"\d+", revision):
        raise SystemExit("补给计划 revision 无效，未发布")
    hp = cast(dict[str, object], roles["hp"])
    mp = cast(dict[str, object], roles["mp"])
    values = {
        "version": 2,
        "character_id": character_id,
        "max_hp": max_hp,
        "max_mp": max_mp,
        "hunt_map": hunt_map,
        "safe_map": safe_map,
        "plan_revision": revision,
        "weapon_category": weapon_category,
        "red_item": hp.get("item_id"),
        "red_target": hp.get("target"),
        "blue_item": mp.get("item_id"),
        "blue_target": mp.get("target"),
    }
    if any(type(value) is not int or value <= 0 for key, value in values.items() if key.endswith(("_item", "_target"))):
        raise SystemExit("补给计划药品或目标数量无效，未发布")
    ammo = roles.get("ammo")
    if weapon_category in (145, 146) and isinstance(ammo, dict):
        arrow_item, arrow_target = ammo.get("item_id"), ammo.get("target")
        if type(arrow_item) is not int or arrow_item <= 0 or type(arrow_target) is not int or arrow_target <= 0:
            raise SystemExit("补给计划箭矢或目标数量无效，未发布")
        values["arrow_item"], values["arrow_target"] = arrow_item, arrow_target
    return "".join(f"{key}={value}\n" for key, value in values.items())


def publish_supply_plan(workbench_name: str, plan: dict[str, object]) -> None:
    bot_dir = bot_directory(workbench_name)
    if not bot_dir.is_dir():
        raise SystemExit("机器人目录不存在，未同步补给配置")
    identity = publishable_plan_identity(workbench_name)
    character = read_character(workbench_name)
    inventory = read_inventory(workbench_name)
    category = weapon_category(cast(list[dict[str, object]], inventory["equipped"]))
    if (
        character.get("id") != plan.get("character_id")
        or character.get("max_hp") != plan.get("max_hp")
        or character.get("max_mp") != plan.get("max_mp")
        or category != plan.get("weapon_category")
    ):
        raise SystemExit("补给规划后的角色、属性或武器身份已变化，未同步配置")
    roles = cast(dict[str, dict[str, object]], plan["roles"])
    supply_content = (
        supply_config_text(plan, hunt_map=identity[0], safe_map=identity[1], plan_revision=identity[2])
        if identity is not None
        else None
    )
    config_updates = {
        "hp_item": int(roles["hp"]["item_id"]),
        "mp_item": int(roles["mp"]["item_id"]),
    }
    if "ammo" in roles:
        config_updates["ammo_item_id"] = int(roles["ammo"]["item_id"])
    config_path = bot_dir / "config.conf"
    lines = config_path.read_text(encoding="utf-8").splitlines() if config_path.is_file() else []
    output: list[str] = []
    written: set[str] = set()
    for line in lines:
        match = re.fullmatch(r"\s*([A-Za-z0-9_]+)\s*=.*", line)
        key = match.group(1) if match else None
        if key in config_updates:
            if key not in written:
                output.append(f"{key}={config_updates[key]}")
                written.add(key)
            continue
        output.append(line)
    output.extend(f"{key}={value}" for key, value in config_updates.items() if key not in written)
    config_content = "\n".join(output).rstrip() + "\n"
    supply_path = bot_dir / "supply.conf"
    config_temp = config_path.with_name(f".{config_path.name}.{os.getpid()}.tmp")
    supply_temp = supply_path.with_name(f".{supply_path.name}.{os.getpid()}.tmp")
    try:
        config_temp.write_text(config_content, encoding="utf-8")
        if supply_content is not None:
            supply_temp.write_text(supply_content, encoding="utf-8")
            os.replace(supply_temp, supply_path)
        os.replace(config_temp, config_path)
    finally:
        config_temp.unlink(missing_ok=True)
        supply_temp.unlink(missing_ok=True)


def sync_supply_configs(workbench_name: str, plan: dict[str, object]) -> None:
    publish_supply_plan(workbench_name, plan)


def restock(
    workbench_name: str,
    dry_run: bool = False,
    max_cost: int = 5_000_000,
    max_count: int = 20_000,
    sell_etc: tuple[int, ...] = (),
    town_only: int | None = None,
    *,
    cleanup: CleanupPolicy | None = None,
) -> dict[str, object]:
    if max_cost < 0 or max_count < 1:
        raise SystemExit("金额上限须非负，数量上限须为正")
    bot_dir = bot_directory(workbench_name)
    if (bot_dir / CLEANUP_PENDING).exists():
        raise SystemExit(f"清包上次结果未核对，禁止继续交易：{bot_dir / CLEANUP_PENDING}")
    if cleanup is not None and sell_etc:
        raise SystemExit("策略清包不能与人工 --sell-etc 混用")
    plan = (
        supply_plan(workbench_name, {town_only} if town_only is not None else None, prefer_general=True)
        if cleanup is not None
        else supply_plan(workbench_name)
    )
    shop_map = int(plan["shop_map"])
    needs = {int(item_id): int(gap) for item_id, gap in cast(dict[str, int], plan["gaps"]).items() if gap > 0}
    return_scroll = plan.get("return_scroll")
    scroll_gap = (
        int(return_scroll["gap"])
        if isinstance(return_scroll, dict) and return_scroll.get("shop_available") is True
        else 0
    )
    candidates = [item for item in junk_list(workbench_name) if item["item_id"] in sell_etc]
    sale_preview = sell_ready_equipment(workbench_name, False)
    report = {
        "plan": plan,
        "shop_map": shop_map,
        "shop": plan["shop"],
        "buy": needs,
        "return_scroll": return_scroll,
        "return_scroll_buy": scroll_gap if needs else 0,
        "sell_candidates": candidates,
        "equipment_sales": sale_preview,
        "max_cost": max_cost,
        "max_count": max_count,
        "dry_run": dry_run,
    }
    cleanup_preview = cleanup_inventory(workbench_name, cleanup, True) if cleanup is not None else None
    if cleanup_preview is not None:
        report["cleanup"] = cleanup_preview
    if town_only is not None and (plan["map_id"] != town_only or shop_map != town_only):
        raise SystemExit("当前位置或商店不在批准的安全城镇，未购买")
    if dry_run:
        return report
    if not bot_dir.is_dir():
        raise SystemExit("机器人目录不存在，未移动、未购买")
    if (
        not needs
        and not sale_preview["ready"]
        and not candidates
        and not (cleanup_preview and cleanup_preview["candidates"])
    ):
        sync_supply_configs(workbench_name, plan)
        report["after"] = plan
        report["status"] = "partial_unsafe" if plan.get("unfulfilled_ammo") else "complete"
        return report
    if plan["map_id"] != shop_map:
        travel(workbench_name, shop_map, 240)
    try:
        open_shop(workbench_name, cast(int, plan.get("shop_npc_id")), shop_map)
    except SystemExit as error:
        raise SystemExit(f"打开商店失败，尚未购买；请核对当前位置、脚本终态和窗口：{error}") from error
    results: dict[str, list[dict[str, object]]] = {
        "equipment_sell": [],
        "sell": [],
        "buy": [],
        "return_scroll": [],
    }
    report["results"] = results

    def confirmed_receipts() -> str:
        if not any(results.values()):
            return ""
        return json.dumps(results, ensure_ascii=False, separators=(",", ":"))

    def buy_confirmed(item_id: int, count: int, price: int, result_key: str) -> None:
        remaining = count
        while remaining > 0:
            chunk = min(remaining, PURCHASE_CHUNK)
            transaction = buy(workbench_name, item_id, chunk)
            before, after = transaction.get("quantity_before"), transaction.get("quantity_after")
            money_before, money_after = transaction.get("mesos_before"), transaction.get("mesos_after")
            if (
                transaction.get("completed") is not True
                or type(before) is not int
                or type(after) is not int
                or type(money_before) is not int
                or type(money_after) is not int
                or after - before != chunk
                or money_before - money_after != price * chunk
                or money_after < 0
            ):
                raise SystemExit(f"购买结果未确认，可能已交易，请勿重放：{transaction}")
            results[result_key].append(transaction)
            remaining -= chunk

    try:
        try:
            shop_data = read_shop(workbench_name)
            offers: dict[int, dict[str, object]] = {}
            buy_items = shop_data.get("buy_items")
            if not isinstance(buy_items, list):
                raise SystemExit("商店商品观察无效，未购买")
            for item_id in needs:
                matches = [item for item in buy_items if isinstance(item, dict) and item.get("item_id") == item_id]
                if len(matches) != 1:
                    raise SystemExit(f"商店未提供唯一商品：{item_id}；未购买")
                offer = matches[0]
                price = offer.get("unit_price")
                if type(price) is not int or price < 0 or offer.get("bundle_quantity") != 1:
                    raise SystemExit(f"商品价格或数量不受支持：{item_id}；未购买")
                offers[item_id] = offer
            scroll_offer: dict[str, object] | None = None
            if needs and scroll_gap > 0:
                matches = [
                    item for item in buy_items if isinstance(item, dict) and item.get("item_id") == RETURN_SCROLL_ITEM
                ]
                if len(matches) == 1:
                    offer = matches[0]
                    price = offer.get("unit_price")
                    if type(price) is int and price >= 0 and offer.get("bundle_quantity") == 1:
                        scroll_offer = offer
                        report["return_scroll_status"] = "available"
                    else:
                        report["return_scroll_status"] = "unsupported_offer"
                else:
                    report["return_scroll_status"] = "unavailable_at_runtime"
            elif isinstance(return_scroll, dict) and int(return_scroll.get("gap", 0)) == 0:
                report["return_scroll_status"] = "complete"
            elif not needs and scroll_gap > 0:
                report["return_scroll_status"] = "deferred_until_core_restock"
            else:
                report["return_scroll_status"] = "not_offered_by_selected_shop"
            if cleanup is not None:
                try:
                    cleanup_result = cleanup_inventory(
                        workbench_name,
                        cleanup,
                        False,
                        expected_npc=cast(int, plan["shop_npc_id"]),
                        accepted_types=set(cast(list[int], plan.get("accepted_inventory_types") or [])),
                    )
                except CleanupUnconfirmed as error:
                    report["cleanup_pending"] = CLEANUP_PENDING
                    raise RestockError(str(error), report) from error
                report["cleanup"] = cleanup_result
                results["cleanup"] = cast(list[dict[str, object]], cleanup_result["results"])
            equipment_sales = sell_ready_equipment(workbench_name, True)
            report["equipment_sales"] = equipment_sales
            results["equipment_sell"].extend(cast(list[dict[str, object]], equipment_sales["results"]))
            wallet = read_character(workbench_name).get("mesos")
            if type(wallet) is not int or wallet < 0:
                raise SystemExit("金币观察未知，未购买")
            for candidate in candidates:
                results["sell"].append(
                    sell(workbench_name, int(candidate["item_id"]), min(int(candidate["quantity"]), PURCHASE_CHUNK))
                )
            if candidates:
                wallet = read_character(workbench_name).get("mesos")
                if type(wallet) is not int or wallet < 0:
                    raise SystemExit("出售后金币观察未知，停止购买")
            planned: dict[int, int] = {}
            prices: dict[int, int] = {}
            if needs:
                inventory = read_inventory(workbench_name)
                aggregate = cast(dict[int, dict[str, object]], plan["items"])
                prices = {item_id: int(offers[item_id]["unit_price"]) for item_id in needs}
                stack_maxes = {item_id: int(aggregate[item_id]["stack_max"]) for item_id in needs}
                planned, scale = proportional_counts(
                    needs, prices, stack_maxes, inventory, min(max_cost, wallet), max_count
                )
                report["allocation_scale"] = scale
                report["planned_buy"] = planned
                if not any(planned.values()):
                    sync_supply_configs(workbench_name, plan)
                    report["after"] = plan
                    report["status"] = "insufficient_for_proportional_batch"
                    return report
                for item_id, count in planned.items():
                    buy_confirmed(item_id, count, prices[item_id], "buy")
            core_count = sum(planned.values())
            core_cost = sum(planned[item_id] * prices[item_id] for item_id in planned)
            if scroll_offer is not None:
                wallet = read_character(workbench_name).get("mesos")
                if type(wallet) is not int or wallet < 0:
                    raise SystemExit("核心补给后金币观察未知，停止补回城卷")
                scroll_inventory = read_inventory(workbench_name)
                scroll_price = int(scroll_offer["unit_price"])
                scroll_stack_max = int(cast(dict[str, object], return_scroll)["stack_max"])
                scroll_planned, scroll_scale = proportional_counts(
                    {RETURN_SCROLL_ITEM: scroll_gap},
                    {RETURN_SCROLL_ITEM: scroll_price},
                    {RETURN_SCROLL_ITEM: scroll_stack_max},
                    scroll_inventory,
                    min(max(0, max_cost - core_cost), wallet),
                    max(0, max_count - core_count),
                )
                scroll_count = scroll_planned[RETURN_SCROLL_ITEM]
                report["return_scroll_allocation_scale"] = scroll_scale
                report["planned_return_scroll"] = scroll_count
                if scroll_count > 0:
                    buy_confirmed(RETURN_SCROLL_ITEM, scroll_count, scroll_price, "return_scroll")
                    report["return_scroll_status"] = "complete" if scroll_count == scroll_gap else "partial"
                else:
                    report["return_scroll_status"] = "insufficient_remaining_limits"
            after = supply_plan(workbench_name, {shop_map}) if cleanup is not None else supply_plan(workbench_name)
            report["after"] = after
            sync_supply_configs(workbench_name, after)
            report["status"] = (
                "complete" if after["complete"] else ("partial_safe" if after["safe_to_resume"] else "partial_unsafe")
            )
        except SystemExit as error:
            receipts = confirmed_receipts()
            if receipts:
                raise RestockError(f"{error}；已确认部分交易回执={receipts}", report) from error
            raise
    finally:
        if not (bot_dir / CLEANUP_PENDING).exists():
            active_error = sys.exc_info()[1]
            try:
                close_shop(workbench_name)
            except SystemExit as error:
                receipts = confirmed_receipts()
                if active_error is not None:
                    message = f"{active_error}；另有关闭商店失败：{error}"
                    if receipts:
                        raise RestockError(f"{message}；已确认部分交易回执={receipts}", report) from error
                    raise SystemExit(message) from error
                if receipts:
                    raise RestockError(f"{error}；已确认部分交易回执={receipts}", report) from error
                raise
    return report


class RoutePlanningError(SystemExit):
    pass


def planned_route(workbench_name: str, start: int, goal: int) -> dict[str, object]:
    if CLIENT_ROOT is not None:
        try:
            route = route_payload(workbench_name, start, goal)
        except SystemExit as error:
            raise RoutePlanningError(str(error)) from error
    else:
        result = subprocess.run(
            [sys.executable, str(WORKTREE / "tools/bot_route.py"), workbench_name, str(start), str(goal)],
            text=True,
            capture_output=True,
        )
        if result.returncode:
            raise RoutePlanningError(f"生成白名单路线失败：{result.stdout} {result.stderr}")
        route = json.loads(result.stdout)
    legs = route.get("legs")
    if (
        route.get("from") != start
        or route.get("goal") != goal
        or not isinstance(legs, list)
        or (start != goal and not legs)
        or any(not isinstance(leg, dict) for leg in legs)
        or (legs and legs[0].get("map") != start)
    ):
        raise RoutePlanningError("世界地图路线身份或起点无效；保持停手")
    return route


def plan_binding(workbench_name: str) -> tuple[int, int]:
    """Read the only supply destinations a role must decide."""
    hunt_map, safe_map, _revision = plan_identity(workbench_name)
    return hunt_map, safe_map


SUPPLY_OVERRIDE_FIELDS = frozenset(
    {
        "max_cost",
        "max_count",
        "cleanup",
        "equipment_enabled",
        "equipment_max_cost",
        "equipment_mesos_reserve",
        "equipment_shops",
    }
)


def supply_config(workbench_name: str) -> dict[str, object]:
    """Derive the safe trade destinations from the role plan and the supported shop catalog.

    ``bot/supply_host.json`` is optional and only expresses genuine user choices (budget,
    cleanup, equipment commerce). The retired ``safe_towns`` field is ignored instead of being
    kept as a second whitelist that can drift from ``plan.conf``.
    """
    hunt_map, safe_map = plan_binding(workbench_name)
    directory = indexed_shops(workbench_name)
    towns = sorted({safe_map, *(shop.map_id for shop in directory)})
    path = bot_directory(workbench_name) / "supply_host.json"
    raw: dict[str, object] = {}
    if path.is_file():
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise SystemExit(f"补给策略覆盖不可读：{error}；未移动、未购买") from error
        if not isinstance(value, dict):
            raise SystemExit("补给策略覆盖必须是对象；未移动、未购买")
        unknown = set(value) - SUPPLY_OVERRIDE_FIELDS - {"safe_towns"}
        if unknown:
            raise SystemExit(f"补给策略覆盖含未知字段：{','.join(sorted(unknown))}；未移动、未购买")
        raw = value
    max_cost = raw.get("max_cost", 5_000_000)
    max_count = raw.get("max_count", 20_000)
    cleanup = CleanupPolicy.parse(raw["cleanup"]) if "cleanup" in raw else None
    equipment_enabled = raw.get("equipment_enabled", False)
    equipment_max_cost = raw.get("equipment_max_cost", 0)
    equipment_mesos_reserve = raw.get("equipment_mesos_reserve", 0)
    raw_shops = raw.get("equipment_shops", [])
    if (
        type(max_cost) is not int
        or max_cost < 0
        or type(max_count) is not int
        or max_count < 1
        or type(equipment_enabled) is not bool
        or type(equipment_max_cost) is not int
        or equipment_max_cost < 0
        or type(equipment_mesos_reserve) is not int
        or equipment_mesos_reserve < 0
        or not isinstance(raw_shops, list)
    ):
        raise SystemExit("补给策略覆盖的预算或交易配置无效；未移动、未购买")
    equipment_shops: list[dict[str, object]] = []
    for shop in raw_shops:
        if (
            not isinstance(shop, dict)
            or type(shop.get("map_id")) is not int
            or type(shop.get("npc_id")) is not int
            or shop["npc_id"] <= 0
            or not isinstance(shop.get("items"), list)
            or not shop["items"]
            or any(type(item_id) is not int or item_id <= 0 for item_id in shop["items"])
            or len(set(shop["items"])) != len(shop["items"])
            or any(not 1000000 <= item < 2000000 for item in shop["items"])
        ):
            raise SystemExit("装备商店授权须指定普通 NPC、地图与装备商品；未移动、未购买")
        matches = [
            candidate
            for candidate in directory
            if candidate.map_id == shop["map_id"]
            and candidate.npc_id == shop["npc_id"]
            and candidate.entry == "ordinary"
            and candidate.items is not None
            and set(shop["items"]).issubset(candidate.items)
        ]
        if len(matches) != 1:
            raise SystemExit("装备商店或所需商品缺少唯一有效索引；未移动、未购买")
        equipment_shops.append(cast(dict[str, object], shop))
    if equipment_enabled and not equipment_shops:
        raise SystemExit("已启用装备购买但没有已核验商店；未移动、未购买")
    return {
        "hunt_map": hunt_map,
        "safe_map": safe_map,
        "towns": towns,
        "max_cost": max_cost,
        "max_count": max_count,
        "cleanup": cleanup,
        "equipment_enabled": equipment_enabled,
        "equipment_max_cost": equipment_max_cost,
        "equipment_mesos_reserve": equipment_mesos_reserve,
        "equipment_shops": equipment_shops,
    }


def supply_cycle(workbench_name: str, session_id: str, apply: bool, watch_seconds: int) -> dict[str, object]:
    """仅在配置的安全城镇交易，按原生世界地图自动往返；一次会话最多执行一次。"""
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", session_id):
        raise SystemExit("会话 ID 无效")
    if CLIENT_ROOT is None and not re.fullmatch(r"(?:live|dev)/[a-zA-Z0-9_-]+", workbench_name):
        raise SystemExit("工作台名称无效")
    if CLIENT_ROOT is not None and workbench_name != "container":
        raise SystemExit("容器补给入口无效")
    if watch_seconds < 0:
        raise SystemExit("等待时间须非负")
    bot_dir = bot_directory(workbench_name)
    scoped = os.environ.get(SCOPED_SUPPLY_ENV) == "1"
    handoff_id = os.environ.get(SCOPED_SUPPLY_HANDOFF_ENV) if scoped else None
    if scoped and CLIENT_ROOT is None:
        raise CycleError("scoped 补给仅允许容器内 supervisor 使用", retain_lease=True)
    if scoped and not isinstance(handoff_id, str):
        raise CycleError("scoped 补给缺少 handoff 身份，未移动、未购买", retain_lease=True)
    settings = supply_config(workbench_name)
    if (bot_dir / CLEANUP_PENDING).exists():
        raise SystemExit(f"清包上次结果未核对，禁止继续交易：{bot_dir / CLEANUP_PENDING}")
    cleanup = cast(CleanupPolicy | None, settings["cleanup"])
    towns = cast(list[int], settings["towns"])
    max_cost, max_count = cast(int, settings["max_cost"]), cast(int, settings["max_count"])
    equipment_enabled = cast(bool, settings["equipment_enabled"])
    equipment_max_cost = cast(int, settings["equipment_max_cost"])
    equipment_mesos_reserve = cast(int, settings["equipment_mesos_reserve"])
    equipment_shops = cast(list[dict[str, object]], settings["equipment_shops"])
    deadline = time.monotonic() + watch_seconds
    while True:
        event, arrived, manual = None, None, False
        lows: dict[str | None, dict[str, object]] = {}
        commands: set[str] = set()
        for path in (bot_dir / "events.1.jsonl", bot_dir / "events.jsonl"):
            if not path.is_file():
                continue
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    entry = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(entry, dict) or not isinstance(data := entry.get("data"), dict):
                    continue
                if data.get("session_id") != session_id:
                    continue
                request_id = data.get("request_id")
                if request_id is not None and not isinstance(request_id, str):
                    continue
                kind = entry.get("type")
                if kind == "supply/low":
                    if scoped and data.get("handoff_id") != handoff_id:
                        continue
                    lows[request_id] = data
                elif kind == "supply/command" and request_id and data.get("result") == "retreat":
                    commands.add(request_id)
                elif kind == "supply/retreat" and data.get("result") == "arrived":
                    if scoped and (data.get("handoff_mode") != "scoped" or data.get("handoff_id") != handoff_id):
                        continue
                    if data.get("reason") == "manual":
                        if request_id in commands:
                            arrived, manual = data, True
                    elif request_id in lows:
                        arrived, event, manual = data, lows[request_id], False
        if arrived and (event or manual):
            break
        state_path = bot_dir / "state.json"
        if (lows or commands) and state_path.is_file():
            try:
                state = json.loads(state_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                state = {}
            if (
                isinstance(state, dict)
                and state.get("session_id") == session_id
                and isinstance(state.get("last_error"), str)
                and state["last_error"].startswith("supply_retreat_")
            ):
                raise SystemExit(f"撤退失败，bot 保持续航；未购买：{state['last_error']}")
        if time.monotonic() >= deadline:
            raise SystemExit("未确认同一会话的补给交接或撤退到达事件；未移动、未购买")
        time.sleep(min(1, max(0, deadline - time.monotonic())))
    if not manual:
        if event.get("reason") != "low":
            raise SystemExit(f"补给观察或配置异常：{event.get('reason')}；未移动、未购买")
        low_items = event.get("items")
        if (
            not isinstance(low_items, list)
            or not low_items
            or any(
                not isinstance(item, dict)
                or type(item.get("item_id")) is not int
                or type(item.get("threshold")) is not int
                or item["threshold"] <= 0
                for item in low_items
            )
        ):
            raise SystemExit("低补给事件缺少有效阈值；未移动、未购买")
    workflow_window: WorkflowWindow | None = None
    if scoped:
        assert isinstance(handoff_id, str)
        workflow_window = _scoped_supply_window(workbench_name, session_id, handoff_id, arrived)
    automatic = scoped and arrived.get("version") == 2 and arrived.get("automatic") is True
    resume_kind = arrived.get("resume_kind") if automatic else "hunt"
    if resume_kind not in {"idle", "hunt", "follow"}:
        raise CycleError("自动补给缺少可恢复的原目标，保留交接", retain_lease=True)
    if not scoped:
        while True:
            status = cli_json(workbench_name, "script", "status", "--session", session_id)
            script = status.get("script")
            if (
                isinstance(script, dict)
                and script.get("id") == session_id
                and script.get("status") == "completed"
                and script.get("control_released") is True
                and (not manual or script.get("return_reason") == "supply_handoff")
            ):
                scripts = status.get("scripts")
                if not isinstance(scripts, list) or any(not isinstance(s, dict) for s in scripts):
                    raise SystemExit("脚本状态不完整；未移动、未购买")
                active = [s for s in scripts if s.get("status") == "running"]
                if not active and (not manual or status.get("held_keys") == []):
                    break
                if active and (len(active) != 1 or active[0].get("id") != arrived.get("survival_session_id")):
                    raise SystemExit("仍有其他活动脚本；未移动、未购买")
            if time.monotonic() >= deadline:
                raise SystemExit("补给与生存会话尚未全部结束并确认放键；未移动、未购买")
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))
    character = read_character(workbench_name)
    town = character.get("map_id")
    if type(town) is not int or town not in towns:
        raise SystemExit("角色不在配置的安全城镇；未移动、未购买")
    if manual:
        character_id, hp = character.get("id"), character.get("hp")
        if (
            type(character_id) is not int
            or character_id <= 0
            or arrived.get("character_id") != character_id
            or type(hp) is not int
            or hp <= 0
            or town != settings["safe_map"]
            or arrived.get("map_id") != town
            or arrived.get("goal") != town
        ):
            raise SystemExit("手动补给未确认同一存活角色仍在交接安全地图；未移动、未购买")
    plan_path = bot_dir / "plan.conf"
    plan_text = plan_path.read_text(encoding="utf-8") if plan_path.is_file() else ""
    matches = re.findall(r"^\s*hunt_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    if len(matches) != 1:
        raise SystemExit("狩猎地图绑定缺失或不唯一；未移动、未购买")
    hunt_map = int(matches[0])
    safe_maps = re.findall(r"^\s*safe_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    if len(safe_maps) != 1 or int(safe_maps[0]) != town or arrived.get("map_id") != town or arrived.get("goal") != town:
        raise SystemExit("撤退到达事件、配置安全地图与当前位置不一致；未移动、未购买")
    cycle_id = handoff_id if scoped else session_id
    assert isinstance(cycle_id, str)
    receipt = bot_dir / ("supply-cycle-" + cycle_id + ".json")
    if receipt.exists():
        raise SystemExit("此会话已有补给记录；请核对现场，勿重放")
    plan = supply_plan(
        workbench_name,
        set(towns),
        prefer_general=cleanup is not None,
        resume_map=hunt_map if resume_kind == "hunt" else None,
    )
    shop_map = int(plan["shop_map"])
    outbound = planned_route(workbench_name, town, shop_map) if town != shop_map else None
    if resume_kind == "hunt" and not plan.get("unfulfilled_ammo") and shop_map != hunt_map:
        planned_route(workbench_name, shop_map, hunt_map)
    equipment_stop: dict[str, object] | None = None
    if resume_kind == "hunt" and equipment_enabled and not plan.get("unfulfilled_ammo"):
        choices: list[tuple[int, int, dict[str, object], dict[str, object] | None]] = []
        for shop in cast(list[dict[str, object]], equipment_shops):
            equipment_map = int(shop["map_id"])
            if equipment_map not in towns:
                raise SystemExit("已核验装备商店不在配置的安全交易地图；未移动、未购买")
            try:
                to_equipment = (
                    planned_route(workbench_name, shop_map, equipment_map) if shop_map != equipment_map else None
                )
                onward = planned_route(workbench_name, equipment_map, hunt_map) if equipment_map != hunt_map else None
            except RoutePlanningError:
                continue
            choices.append(
                (
                    (len(cast(list[object], to_equipment["legs"])) if to_equipment else 0)
                    + (len(cast(list[object], onward["legs"])) if onward else 0),
                    equipment_map,
                    shop,
                    to_equipment,
                )
            )
        if choices:
            _, _, selected_shop, to_equipment = min(
                choices, key=lambda entry: (entry[0], entry[1], int(entry[2]["npc_id"]))
            )
            equipment_stop = {"shop": selected_shop, "route": to_equipment}
    report = {
        "session_id": session_id,
        **({"handoff_id": handoff_id} if scoped else {}),
        "town": town,
        "shop_map": shop_map,
        "hunt_map": hunt_map,
        "resume_kind": resume_kind,
        "dry_run": not apply,
        "max_cost": max_cost,
        "max_count": max_count,
        "equipment_stop": equipment_stop,
        "equipment_max_cost": equipment_max_cost,
        "equipment_mesos_reserve": equipment_mesos_reserve,
    }
    if not apply:
        report["outbound"] = outbound
        report["plan"] = plan
        if cleanup is not None:
            report["cleanup"] = cleanup_inventory(workbench_name, cleanup, True)
        return report
    # 写入不可覆盖的开始记录；崩溃或部分交易后不自动重放。
    try:
        with receipt.open("x", encoding="utf-8") as file:
            json.dump({"status": "started", **report}, file, ensure_ascii=False)
    except FileExistsError as error:
        raise SystemExit("此会话已被处理，禁止重放") from error
    started_session: str | None = None
    started_survival: str | None = None
    try:
        if outbound:
            (bot_dir / "route.supply.json").write_text(
                json.dumps(outbound, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            travel(workbench_name, shop_map, 240, route_prepared=True)
        with _use_scoped_supply_window(workflow_window):
            report["restock"] = restock(
                workbench_name,
                dry_run=False,
                town_only=shop_map,
                max_cost=max_cost,
                max_count=max_count,
                **({"cleanup": cleanup} if cleanup is not None else {}),
            )
        after = report["restock"].get("after")
        if not isinstance(after, dict) or after.get("safe_to_resume") is not True:
            report["status"] = "partial_stopped"
            report["deficits"] = after.get("gaps") if isinstance(after, dict) else None
            receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            return report
        if read_character(workbench_name).get("map_id") != shop_map:
            raise SystemExit("交易后位置已变化；停止回图")
        purchased_instance: dict[str, object] | None = None
        purchased_fence: dict[str, object] | None = None
        if equipment_stop is not None:
            equipment_shop = cast(dict[str, object], equipment_stop["shop"])
            equipment_map = int(equipment_shop["map_id"])
            equipment_route = equipment_stop["route"]
            if isinstance(equipment_route, dict):
                (bot_dir / "route.supply.json").write_text(
                    json.dumps(equipment_route, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
                )
                travel(workbench_name, equipment_map, 240, route_prepared=True)
            with _use_scoped_supply_window(workflow_window):
                open_shop(workbench_name, int(equipment_shop["npc_id"]), equipment_map)
                try:
                    try:
                        equipment_result = purchase_equipment_at_open_shop(
                            workbench_name,
                            cycle_id,
                            int(equipment_shop["npc_id"]),
                            cast(list[int], equipment_shop["items"]),
                            equipment_max_cost,
                            equipment_mesos_reserve,
                            True,
                        )
                        report["equipment_purchase"] = equipment_result
                        purchase = equipment_result.get("purchase")
                        if isinstance(purchase, dict) and isinstance(purchase.get("purchased_instance"), dict):
                            purchased_fence = purchase
                            purchased_instance = cast(dict[str, object], purchase["purchased_instance"])
                    except SystemExit as error:
                        if (
                            "revalidation_rejected" in str(error)
                            or "装备栏没有空槽" in str(error)
                            or "金币观察未知" in str(error)
                        ):
                            report["equipment_purchase"] = {"status": "skipped", "reason": str(error)}
                        else:
                            raise
                finally:
                    close_shop(workbench_name)
        if purchased_instance is not None:
            if purchased_fence is None:
                raise SystemExit("购买 fence 缺失；保持停手")
            fingerprint = purchased_instance.get("fingerprint")
            expected_identity = _equipment_reference_identity(purchased_instance.get("object_ref"))
            expected_item = purchased_fence.get("item_id")
            expected_slot = purchased_fence.get("destination_slot")
            if (
                expected_identity is None
                or type(expected_item) is not int
                or type(expected_slot) is not int
                or expected_slot >= 0
            ):
                _freeze_purchase_fence(bot_dir, cycle_id, "resident_equip_identity_invalid")
                raise SystemExit("购买实例身份或目标槽无效；已冻结 fence，保持停手")
            if workflow_window is not None:
                scope_status = cli_json(workbench_name, "script", "status", "--session", session_id)
                workflow_window.project(
                    scope_status,
                    seconds=32,
                    expected_scene=purchased_fence.get("scene_generation"),
                    equipment_ref=cast(str, purchased_instance["object_ref"]),
                )
            equip_deadline = time.monotonic() + 30
            while True:
                inventory = read_inventory(workbench_name)
                equipped = cast(list[dict[str, object]], inventory["equipped"])
                items = cast(list[dict[str, object]], inventory["items"])
                matches = [
                    item
                    for item in equipped
                    if item.get("item_id") == expected_item
                    and item.get("slot") == expected_slot
                    and _equipment_fingerprint(item) == fingerprint
                    and _equipment_item_identity(item) == expected_identity
                ]
                source_present = any(
                    type(item.get("slot")) is int
                    and int(item["slot"]) > 0
                    and _equipment_item_identity(item) == expected_identity
                    for item in items
                )
                if len(matches) == 1 and not source_present:
                    report["equipment_equip"] = {
                        "confirmed": True,
                        "slot": matches[0]["slot"],
                        "item_id": expected_item,
                        "fingerprint": fingerprint,
                        "object_identity": expected_identity[-1],
                    }
                    fence_path = bot_dir / "equipment-purchases/done" / f"{cycle_id}.json"
                    if not fence_path.is_file():
                        raise SystemExit("购买 fence 缺失；保持停手")
                    fence = json.loads(fence_path.read_text(encoding="utf-8"))
                    if (
                        not isinstance(fence, dict)
                        or fence.get("purchased_instance") != purchased_instance
                        or fence.get("destination_slot") != expected_slot
                    ):
                        _freeze_purchase_fence(bot_dir, cycle_id, "resident_equip_fence_mismatch")
                        raise SystemExit("购买 fence 与 resident 装备实例不一致；已冻结 fence，保持停手")
                    fence.update(
                        {
                            "status": "resident_equipped",
                            "equipped_slot": matches[0]["slot"],
                            "equipped_object_identity": expected_identity[-1],
                        }
                    )
                    _atomic_json(fence_path, fence)
                    try:
                        post_equipment_plan = supply_plan(workbench_name, set(towns))
                        publish_supply_plan(workbench_name, post_equipment_plan)
                    except (SystemExit, OSError, ValueError) as error:
                        raise CycleError(f"换装后补给计划未确认：{error}", retain_lease=True) from error
                    safe_after_equipment = post_equipment_plan.get("safe_to_resume")
                    if type(safe_after_equipment) is not bool:
                        raise CycleError("换装后补给安全水位未知；保留补给交接", retain_lease=True)
                    report["post_equipment_plan"] = post_equipment_plan
                    if workflow_window is not None:
                        workflow_window.project(
                            cli_json(workbench_name, "script", "status", "--session", session_id),
                            expected_scene=purchased_fence.get("scene_generation"),
                        )
                        settle_by = time.monotonic() + 5
                        while not workflow_window.ready(cli_json(workbench_name, "script", "status")):
                            if time.monotonic() >= settle_by:
                                raise CycleError("换装已确认但尚未放键；保留补给交接", retain_lease=True)
                            time.sleep(0.2)
                    if not safe_after_equipment:
                        report["status"] = "partial_stopped"
                        report["deficits"] = post_equipment_plan.get("gaps")
                        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                        return report
                    break
                if time.monotonic() >= equip_deadline:
                    _freeze_purchase_fence(bot_dir, cycle_id, "resident_equip_unconfirmed")
                    raise SystemExit("resident 未确认精确购买实例已装备；已冻结 fence，保持停手并禁止继续购买")
                time.sleep(0.2)
        command = [sys.executable, str(WORKTREE / "tools/botctl")]
        if resume_kind == "hunt":
            resume_map = read_character(workbench_name).get("map_id")
            if type(resume_map) is not int:
                raise SystemExit("装备交易后地图未知；停止回图")
            if CLIENT_ROOT is not None:
                route = route_payload(workbench_name, resume_map, hunt_map)
                route_temporary = bot_dir / ".route.resume.tmp"
                route_temporary.write_text(json.dumps(route, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                route_temporary.replace(bot_dir / "route.json")
            else:
                result = subprocess.run(
                    [*command, "plan", workbench_name, "--hunt-map", str(hunt_map)],
                    text=True,
                    capture_output=True,
                )
                if result.returncode:
                    raise SystemExit(f"补货后生成回图路线失败，保持停手：{result.stdout} {result.stderr}")
                route = json.loads((bot_dir / "route.json").read_text(encoding="utf-8"))
            legs = route.get("legs")
            if route.get("from") != resume_map or route.get("goal") != hunt_map or not isinstance(legs, list):
                raise SystemExit("回图路线身份不匹配，保持停手")
            if (resume_map != hunt_map and not legs) or (
                legs and (not isinstance(legs[0], dict) or legs[0].get("map") != resume_map)
            ):
                raise SystemExit("回图路线为空或起点不匹配，保持停手")
            if any(not isinstance(leg, dict) for leg in legs):
                raise SystemExit("回图路线无效，保持停手")
        if CLIENT_ROOT is not None and workflow_window is None:
            started = cli_json(workbench_name, "script", "start")
            started_session = _started_session(started)
            survival_id = started.get("survival_session_id")
            if isinstance(survival_id, str):
                started_survival = survival_id
            if started_session is None:
                raise CycleError("补货后启动机器人结果未知；已停止且不会重放", retain_lease=True)
        elif CLIENT_ROOT is None:
            result = subprocess.run([*command, "start", workbench_name], text=True, capture_output=True)
            if result.returncode:
                raise SystemExit(f"补货后恢复失败；请核对机器人会话：{result.stdout} {result.stderr}")
        if CLIENT_ROOT is not None:
            resume_session = session_id if workflow_window is not None else started_session
            if resume_session is None:
                raise CycleError("补货后恢复目标未知；已停止且不会重放", retain_lease=True)
            resume_command = send_local_bot_command(
                workbench_name,
                "hunt",
                ttl_seconds=2,
                session_id=resume_session,
                character_id=os.environ.get(WORKFLOW_CHARACTER_ENV),
            )
            report["resume_command_id"] = resume_command.command_id
            report["resume_command_slot"] = resume_command.slot
            if not _local_bot_resumed(workbench_name, resume_session, expected_mode=cast(str, resume_kind)):
                raise CycleError(f"补货后未确认当前主控和 {resume_kind} 状态已恢复", retain_lease=True)
        else:
            result = subprocess.run(
                [*command, "send", workbench_name, "--kind", "hunt"], text=True, capture_output=True
            )
            if result.returncode:
                raise SystemExit(f"补货后恢复失败；请核对机器人会话：{result.stdout} {result.stderr}")
        if CLIENT_ROOT is not None:
            report["resume_session_id"] = session_id if workflow_window is not None else started_session
        report["status"] = "resume_requested"
        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    except (SystemExit, OSError, ValueError) as error:
        if isinstance(error, RestockError):
            report["restock"] = error.report
        report["status"], report["error"] = "failed", str(error)
        if CLIENT_ROOT is not None and started_session is not None:
            cancelled = _cancel_local_session(workbench_name, started_session, started_survival)
            report["resume_cancelled"] = cancelled
            receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            raise CycleError(str(error), retain_lease=_retain_resume_lease(error, cancelled)) from error
        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        raise

    return report


def supervise(workbench_name: str, apply: bool) -> None:
    """持续监听状态会话；有低补给时执行一次闭环，失败即退出。"""
    if CLIENT_ROOT is None and not re.fullmatch(r"(?:live|dev)/[a-zA-Z0-9_-]+", workbench_name):
        raise SystemExit("工作台名称无效")
    if CLIENT_ROOT is not None and workbench_name != "container":
        raise SystemExit("容器补给入口无效")
    bot_dir = bot_directory(workbench_name)
    handled_legacy: set[str] = set()
    observed_handoffs: set[str] = set()
    final_handoffs: set[str] = set()
    while True:
        state_path = bot_dir / "state.json"
        if state_path.is_file():
            try:
                state = json.loads(state_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                time.sleep(1)
                continue
            session_id = state.get("session_id") if isinstance(state, dict) else None
            if isinstance(session_id, str):
                for path in (bot_dir / "events.1.jsonl", bot_dir / "events.jsonl"):
                    if not path.is_file():
                        continue
                    for line in path.read_text(encoding="utf-8").splitlines():
                        try:
                            event = json.loads(line)
                        except json.JSONDecodeError:
                            continue
                        if not isinstance(event, dict) or not isinstance(data := event.get("data"), dict):
                            continue
                        if data.get("session_id") != session_id:
                            continue
                        if (
                            event.get("type") == "supply/retreat"
                            and data.get("version") == 2
                            and data.get("automatic") is True
                            and data.get("reason") == "low"
                            and data.get("result") == "arrived"
                            and data.get("handoff_mode") == "scoped"
                            and isinstance(data.get("handoff_id"), str)
                        ):
                            handoff_id = cast(str, data["handoff_id"])
                            if handoff_id not in observed_handoffs:
                                print(
                                    json.dumps(
                                        {"status": "scoped_arrived", "handoff_id": handoff_id, "event": data},
                                        ensure_ascii=False,
                                    ),
                                    flush=True,
                                )
                                observed_handoffs.add(handoff_id)
                            receipt = bot_dir / f"supply-cycle-{handoff_id}.json"
                            if handoff_id not in final_handoffs and receipt.is_file():
                                try:
                                    final = json.loads(receipt.read_text(encoding="utf-8"))
                                except (OSError, ValueError):
                                    final = None
                                if (
                                    isinstance(final, dict)
                                    and isinstance(final.get("status"), str)
                                    and final.get("status") not in {"running", "started"}
                                ):
                                    print(json.dumps(final, ensure_ascii=False), flush=True)
                                    final_handoffs.add(handoff_id)
                            continue
                        if (
                            event.get("type") == "supply/low"
                            and data.get("version") != 2
                            and session_id not in handled_legacy
                        ):
                            report = supply_cycle(workbench_name, session_id, apply, 3600)
                            print(json.dumps(report, ensure_ascii=False), flush=True)
                            handled_legacy.add(session_id)
                            break
                    if session_id in handled_legacy:
                        break
        time.sleep(1)


def do_junk(
    workbench_name: str,
    dry_run: bool,
    include_equipment: bool,
    equipment_slots: tuple[int, ...] = (),
    sell_etc: tuple[int, ...] = (),
    max_count: int = 1000,
    *,
    find_shop: bool = False,
) -> dict[str, object]:
    if not dry_run and (bot_directory(workbench_name) / CLEANUP_PENDING).exists():
        raise SystemExit(f"清包上次结果未核对，禁止继续交易：{bot_directory(workbench_name) / CLEANUP_PENDING}")
    if max_count < 1 or any(slot < 1 for slot in equipment_slots) or len(set(equipment_slots)) != len(equipment_slots):
        raise SystemExit("数量上限和装备槽位须为正，且槽位不能重复")
    if find_shop:
        if equipment_slots or sell_etc or include_equipment:
            raise SystemExit("自动找店仅用于按保护策略清包；指定槽位仍须先人工开店")
        policy = CleanupPolicy(frozenset(), min(max_count, CLEANUP_MAX_COUNT), CLEANUP_MAX_PROCEEDS)
        preview = cleanup_inventory(workbench_name, policy, True)
        candidates = cast(list[dict], preview["candidates"])
        if not candidates:
            return {**preview, "dry_run": dry_run, "status": "nothing_to_sell"}
        categories = {cast(int, candidate["item_id"]) // 1_000_000 for candidate in candidates}
        shop, legs = sale_shop(workbench_name, categories)
        destination = {"shop_id": shop.shop_id, "map_id": shop.map_id, "npc_id": shop.npc_id, "legs": legs}
        if dry_run:
            return {**preview, "destination": destination}
        status = cli_json(workbench_name, "script", "status")
        scripts = status.get("scripts")
        if (
            status.get("held_keys") != []
            or not isinstance(scripts, list)
            or any(not isinstance(script, dict) or script.get("status") == "running" for script in scripts)
        ):
            raise SystemExit("仍有活动动作或输入未确认释放；未移动、未出售")
        if read_shop(workbench_name).get("open") is not False:
            raise SystemExit("当前商店未确认关闭；不会换店或出售")
        if legs:
            travel(workbench_name, shop.map_id, 240)
        open_shop(workbench_name, shop.npc_id, shop.map_id)
        # Existing cleanup checks the actual window, full slot and guarded proceeds.
        # If a dispatched sale is unknown, leave the original window for reconciliation.
        result = cleanup_inventory(workbench_name, policy, False, expected_npc=shop.npc_id, accepted_types=categories)
        close_shop(workbench_name)
        return {**result, "destination": destination}
    if not equipment_slots and not sell_etc and not (include_equipment and dry_run):
        # Unknown or future equipment stays untouched; only dominated slots qualify.
        return cleanup_inventory(
            workbench_name,
            CleanupPolicy(frozenset(), CLEANUP_MAX_COUNT, CLEANUP_MAX_PROCEEDS),
            dry_run,
        )
    items = read_items(workbench_name)
    candidates = [
        {"item_id": item["item_id"], "slot": item["slot"], "quantity": item["quantity"]}
        for item in items
        if item.get("inventory_type") == 4
        and isinstance(item.get("item_id"), int)
        and not is_protected(item["item_id"])
        and isinstance(item.get("quantity"), int)
        and item["quantity"] > 0
        and isinstance(item.get("slot"), int)
        and item["slot"] > 0
    ]
    unknown = [
        {"item_id": item.get("item_id"), "slot": item.get("slot"), "reason": "instance_attributes_unavailable"}
        for item in items
        if item.get("inventory_type") == 1
    ]
    report: dict[str, object] = {"candidates": candidates, "dry_run": dry_run, "equipment_unknown": unknown}
    selected = []
    for slot in equipment_slots:
        matches = [item for item in items if item.get("inventory_type") == 1 and item.get("slot") == slot]
        if (
            len(matches) != 1
            or not isinstance(matches[0].get("item_id"), int)
            or is_protected(matches[0]["item_id"])
            or matches[0].get("quantity") != 1
        ):
            raise SystemExit(f"装备槽位 {slot} 缺失、歧义或受保护，未出售")
        selected.append(matches[0])
    selected_etc = [item for item in candidates if item["item_id"] in sell_etc]
    if set(sell_etc) != {item["item_id"] for item in selected_etc}:
        raise SystemExit("指定 ETC 不存在、信息不完整或受保护，未出售")
    if any(item["quantity"] > 1000 for item in selected_etc):
        raise SystemExit("单槽数量超过商店单次上限，未出售")
    report["selected_equipment"] = selected
    report["selected_etc"] = selected_etc
    if dry_run:
        return report
    if sum(int(item["quantity"]) for item in selected_etc) + len(selected) > max_count:
        raise SystemExit("确认的出售数量超过上限，未出售")
    if not selected and not selected_etc:
        raise SystemExit("指定筛选没有剩余可出售物品，未出售")
    shop = read_shop(workbench_name)
    if shop.get("open") is not True or shop.get("unavailable") or not shop.get("window"):
        raise SystemExit("当前商店不可确认，未出售；请先人工到店并确认安全")
    results = []
    for item in selected_etc + selected:
        slot = int(item["slot"])
        kind = int(item.get("inventory_type", 4))
        try:
            current = [
                entry
                for entry in read_items(workbench_name)
                if entry.get("inventory_type") == kind and entry.get("slot") == slot
            ]
        except SystemExit as error:
            raise SystemExit(
                f"槽位读取失败，停止且不重试；已完成回执：{json.dumps(results, ensure_ascii=False)}；原因：{error}"
            ) from error
        if (
            len(current) != 1
            or current[0].get("item_id") != item["item_id"]
            or current[0].get("quantity") != item["quantity"]
        ):
            raise SystemExit(f"槽位 {slot} 已变化，停止；已完成回执：{json.dumps(results, ensure_ascii=False)}")
        try:
            result = sell(workbench_name, int(item["item_id"]), int(item["quantity"]), slot)
        except SystemExit as error:
            raise SystemExit(
                f"出售结果未确认，停止且不重试；已完成回执：{json.dumps(results, ensure_ascii=False)}；原因：{error}"
            ) from error
        if result.get("completed") is not True or result.get("trade_result") is not True:
            raise SystemExit(
                f"出售结果未确认，停止且不重试；回执：{json.dumps(result, ensure_ascii=False)}；已完成：{json.dumps(results, ensure_ascii=False)}"
            )
        results.append({"slot": slot, "item_id": item["item_id"], "receipt": result})
    report["results"] = results
    return report


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(description=__doc__)
    sub = root.add_subparsers(dest="command", required=True)
    status = sub.add_parser("status", help="计算补给缺口")
    status.add_argument("workbench")
    render = sub.add_parser("render-plan", help=argparse.SUPPRESS)
    render.add_argument("workbench")
    render.add_argument("--hunt-map", type=int, required=True)
    render.add_argument("--safe-map", type=int, required=True)
    render.add_argument("--plan-revision", required=True)
    restock_parser = sub.add_parser("restock", help="就近买补给")
    restock_parser.add_argument("workbench")
    restock_parser.add_argument("--dry-run", action="store_true", help="只预览，不交易")
    restock_parser.add_argument("--max-cost", type=int, default=5_000_000)
    restock_parser.add_argument("--max-count", type=int, default=20_000)
    restock_parser.add_argument(
        "--sell-etc", type=int, action="append", default=[], help="可选：只卖这些 etc 物品 ID，可重复"
    )
    cycle = sub.add_parser("cycle", help="等待低补给事件并自动规划补货回图")
    cycle.add_argument("workbench")
    cycle.add_argument("--session", required=True)
    cycle.add_argument("--dry-run", action="store_true", help="只预检，不交易")
    cycle.add_argument("--watch-seconds", type=int, default=0)
    supervisor = sub.add_parser("supervise", help="持续监听低补给并执行自动路线闭环")
    supervisor.add_argument("workbench")
    supervisor.add_argument("--dry-run", action="store_true", help="只预检，不交易")
    junk_parser = sub.add_parser("junk", help="按保护规则清理普通杂物")
    junk_parser.add_argument("workbench")
    junk_parser.add_argument("--dry-run", action="store_true", help="只预览，不交易")
    junk_parser.add_argument("--find-shop", action="store_true", help="用索引查找并前往可收购店铺，仅策略清包")
    junk_parser.add_argument(
        "--include-equipment",
        action="store_true",
        help="可选：预览装备判定与未知原因",
    )
    junk_parser.add_argument(
        "--equipment-slot", type=int, action="append", default=[], help="可选：只卖这些装备槽位，可重复"
    )
    junk_parser.add_argument(
        "--sell-etc", type=int, action="append", default=[], help="可选：只卖这些 ETC 物品 ID，可重复"
    )
    junk_parser.add_argument("--max-count", type=int, default=1000, help="显式筛选模式最多出售的物品数")
    gear = sub.add_parser("gear", help="装备升级建议")
    gear.add_argument("workbench")
    return root


def main(argv: list[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        if args.command == "status":
            print(json.dumps(supply_plan(args.workbench), ensure_ascii=False, indent=2))
        elif args.command == "render-plan":
            print(
                supply_config_text(
                    supply_plan(args.workbench, planning_map=args.safe_map),
                    hunt_map=args.hunt_map,
                    safe_map=args.safe_map,
                    plan_revision=args.plan_revision,
                ),
                end="",
            )
        elif args.command == "restock":
            print(
                json.dumps(
                    restock(
                        args.workbench,
                        args.dry_run,
                        args.max_cost,
                        args.max_count,
                        tuple(args.sell_etc),
                    ),
                    ensure_ascii=False,
                    indent=2,
                )
            )
        elif args.command == "cycle":
            print(
                json.dumps(
                    supply_cycle(args.workbench, args.session, not args.dry_run, args.watch_seconds),
                    ensure_ascii=False,
                    indent=2,
                )
            )
        elif args.command == "supervise":
            supervise(args.workbench, not args.dry_run)
        elif args.command == "junk":
            report = do_junk(
                args.workbench,
                args.dry_run,
                args.include_equipment,
                tuple(args.equipment_slot),
                tuple(args.sell_etc),
                args.max_count,
                find_shop=args.find_shop,
            )
            print(json.dumps(report, ensure_ascii=False, indent=2))
        elif args.command == "gear":
            print(json.dumps(gear_advice(args.workbench), ensure_ascii=False, indent=2))
        return 0
    except SystemExit as error:
        if isinstance(error, CycleError):
            print(
                json.dumps(
                    {"status": "failed", "error": str(error), "retain_lease": error.retain_lease},
                    ensure_ascii=False,
                )
            )
        else:
            print(f"补给工具失败：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
