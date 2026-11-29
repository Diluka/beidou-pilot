#!/usr/bin/env python3
"""养成补给与装备管理：动态选药、四组补货、卖无用垃圾、装备建议。

子命令：
- `status WORKBENCH`：按当前最大 HP/MP 和武器计算四组补给缺口，输出 JSON。
- `restock WORKBENCH [--apply]`：默认预览；执行时按共同完成比例购买并同步机器人配置（需要 GUI）。
- `junk WORKBENCH [--dry-run|--apply]`：预览候选，或按显式确认的 ETC 和装备槽位出售。
- `gear WORKBENCH`：按等级输出武器/防具升级建议。
"""

from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import cast

WORKTREE = Path(__file__).resolve().parents[1]
REPO_ROOT = (
    Path(os.environ["BOT_SUPPLY_ROOT"])
    if "BOT_SUPPLY_ROOT" in os.environ
    else Path(
        subprocess.check_output(
            ["git", "-C", str(WORKTREE), "rev-parse", "--path-format=absolute", "--git-common-dir"], text=True
        ).strip()
    ).parent
)

SUPPLY_STACKS = 4
LOW_STACKS = 1
DEFAULT_CONSUME_STACK = 100
PURCHASE_CHUNK = 1000


class RestockError(SystemExit):
    def __init__(self, message: str, report: dict[str, object]):
        super().__init__(message)
        self.report = report


# 已按北斗当前商店资料核对的补给候选。运行时仍须读取实际商店报价和商品。
POTION_SHOPS: dict[int, dict[str, object]] = {
    1000003: {"npc": "露茜", "items": {2000000, 2000001, 2000002}},
    100000102: {
        "npc": "卢娜",
        "items": {2000000, 2000001, 2000002, 2000003, 2000006, 2060000, 2061000, 2070000, 2330000},
    },
    200000002: {
        "npc": "妖精 易多",
        "items": {
            2000000,
            2000001,
            2000002,
            2000003,
            2000006,
            2001000,
            2001001,
            2001002,
            2022000,
            2022003,
            2060000,
            2061000,
            2070000,
            2330000,
        },
    },
    211000102: {
        "npc": "哈娜",
        "items": {
            2000000,
            2000001,
            2000002,
            2000003,
            2000006,
            2001000,
            2001001,
            2001002,
            2020012,
            2020013,
            2020014,
            2020015,
            2022000,
            2022003,
            2060000,
            2061000,
            2070000,
            2330000,
        },
    },
    220000002: {
        "npc": "米舍凯",
        "items": {
            2000000,
            2000001,
            2000002,
            2000003,
            2000006,
            2001001,
            2001002,
            2060000,
            2060001,
            2061000,
            2061001,
            2070000,
            2330000,
        },
    },
    240000002: {
        "npc": "史莱",
        "items": {
            2000000,
            2000001,
            2000002,
            2000003,
            2000006,
            2001000,
            2001001,
            2001002,
            2020012,
            2020013,
            2020014,
            2020015,
            2060000,
            2060001,
            2061000,
            2061001,
            2070000,
            2330000,
        },
    },
}

AMMO_ITEMS = {
    "bow": {2060000, 2060001},
    "crossbow": {2061000, 2061001},
}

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


def workbench(workbench_name: str, *arguments: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [str(REPO_ROOT / "workbenches/workbench"), workbench_name, *arguments],
        cwd=REPO_ROOT,
        text=True,
        capture_output=True,
        check=False,
    )


def cli_json(workbench_name: str, *arguments: str) -> dict[str, object]:
    result = workbench(workbench_name, *arguments)
    if result.returncode != 0:
        raise SystemExit(f"CLI 命令失败（{arguments}）：{result.stderr or result.stdout}")
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError as error:
        raise SystemExit(f"CLI 返回无效 JSON（{arguments}）：{result.stdout[:300]}") from error
    if not isinstance(payload, dict) or not isinstance(payload.get("data"), dict):
        raise SystemExit(f"CLI 返回缺少 data（{arguments}）：{result.stdout[:300]}")
    return payload["data"]


def read_character(workbench_name: str) -> dict[str, int | str | None]:
    data = cli_json(workbench_name, "inspect", "character")
    character = data.get("character") if isinstance(data.get("character"), dict) else {}
    wallet = cli_json(workbench_name, "inspect", "skills")
    return {
        "level": character.get("level"),
        "job": character.get("job"),
        "hp": character.get("hp"),
        "max_hp": character.get("max_hp"),
        "mp": character.get("mp"),
        "max_mp": character.get("max_mp"),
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


def ammo_requirement(character: dict[str, int | str | None], equipped: list[dict[str, object]]) -> str | None:
    job = character.get("job")
    if type(job) is not int:
        raise SystemExit("职业未知，无法选择弹药")
    weapons = [item for item in equipped if item.get("slot") == -11]
    if len(weapons) > 1:
        raise SystemExit("武器槽观察不唯一，无法选择弹药")
    if not weapons:
        if job // 100 == 3:
            raise SystemExit("弓箭手当前未装备弓或弩，无法选择兼容弹药")
        return None
    weapon_id = weapons[0].get("item_id")
    if type(weapon_id) is not int:
        raise SystemExit("武器未知，无法选择弹药")
    weapon_kind = weapon_id // 10000
    if weapon_kind in (145, 146):
        if job // 100 != 3:
            raise SystemExit("职业与弓弩武器不一致，未购买弹药")
        return "bow" if weapon_kind == 145 else "crossbow"
    if weapon_kind == 147:
        raise SystemExit("飞镖属于补充式物品，当前商店交易不支持自动补给")
    if weapon_kind == 149:
        raise SystemExit("子弹属于补充式物品，当前商店交易不支持自动补给")
    if job // 100 == 3:
        raise SystemExit("弓箭手当前未装备弓或弩，无法选择兼容弹药")
    return None


def supply_plan(workbench_name: str) -> dict[str, object]:
    character = read_character(workbench_name)
    max_hp, max_mp, level = character.get("max_hp"), character.get("max_mp"), character.get("level")
    if type(max_hp) is not int or max_hp < 1 or type(max_mp) is not int or max_mp < 1 or type(level) is not int:
        raise SystemExit("角色最大 HP/MP 或等级未知，无法选择补给")
    inventory = read_inventory(workbench_name)
    shop_map, shop = nearest_potion_shop(workbench_name, character, inventory)
    selected = shop["selected"]
    items = inventory["items"]
    aggregate: dict[int, dict[str, object]] = {}
    roles: dict[str, dict[str, object]] = {}
    for role, facts in selected.items():
        item_id = int(facts["item_id"])
        stack_max = int(facts["stack_max"])
        entry = aggregate.setdefault(
            item_id,
            {"item_id": item_id, "name": facts.get("name"), "stack_max": stack_max, "target": 0, "low": 0},
        )
        entry["target"] = int(entry["target"]) + stack_max * SUPPLY_STACKS
        entry["low"] = int(entry["low"]) + stack_max * LOW_STACKS
        roles[role] = {
            **facts,
            "target": stack_max * SUPPLY_STACKS,
            "low": stack_max * LOW_STACKS,
            "have": counted(items, item_id),
        }
    for entry in aggregate.values():
        item_id = int(entry["item_id"])
        entry["have"] = counted(items, item_id)
        entry["gap"] = max(0, int(entry["target"]) - int(entry["have"]))
        entry["safe"] = int(entry["have"]) >= int(entry["low"])
    return {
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
        "roles": roles,
        "items": aggregate,
        "gaps": {str(item_id): int(entry["gap"]) for item_id, entry in aggregate.items()},
        "complete": all(int(entry["gap"]) == 0 for entry in aggregate.values()),
        "safe_to_resume": all(bool(entry["safe"]) for entry in aggregate.values()),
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


def route_legs(workbench_name: str, start: int, goal: int) -> list[dict[str, object]]:
    data = cli_json(workbench_name, "world-map", "route", str(start), str(goal))
    if data.get("status") != "ok":
        raise SystemExit(f"world-map 无路线：{start} -> {goal}（{data.get('error')}）")
    legs = data.get("legs")
    return legs if isinstance(legs, list) else []


def nearest_potion_shop(
    workbench_name: str,
    character: dict[str, int | str | None] | None = None,
    inventory: dict[str, object] | None = None,
) -> tuple[int, dict[str, object]]:
    character = character or read_character(workbench_name)
    inventory = inventory or read_inventory(workbench_name)
    current, max_hp, max_mp = character.get("map_id"), character.get("max_hp"), character.get("max_mp")
    if type(current) is not int or type(max_hp) is not int or type(max_mp) is not int:
        raise SystemExit("当前地图或最大 HP/MP 未知")
    equipped = inventory["equipped"]
    if not isinstance(equipped, list):
        raise SystemExit("装备观察无效")
    ammo_kind = ammo_requirement(character, equipped)
    facts_cache: dict[int, dict[str, object]] = {}
    best: tuple[int, dict[str, object]] | None = None
    reasons: list[str] = []
    for shop_map, shop in sorted(POTION_SHOPS.items()):
        shop_items = shop.get("items")
        if not isinstance(shop_items, set):
            continue
        selected: dict[str, dict[str, object]] = {}
        missing: list[str] = []
        for role, maximum, fixed_key, percent_key in (
            ("hp", max_hp, "hp", "hpR"),
            ("mp", max_mp, "mp", "mpR"),
        ):
            candidates: list[tuple[tuple[float, int], dict[str, object]]] = []
            for item_id in sorted(shop_items):
                facts = facts_cache.get(item_id)
                if facts is None:
                    facts = item_facts(workbench_name, item_id)
                    facts_cache[item_id] = facts
                recovery = facts["recovery"]
                if not isinstance(recovery, dict):
                    continue
                amount = float(recovery[fixed_key]) + maximum * float(recovery[percent_key]) / 100
                if amount * 2 < maximum:
                    continue
                candidates.append(((amount, item_id), facts))
            if not candidates:
                missing.append(role)
                continue
            _, facts = min(candidates, key=lambda candidate: candidate[0])
            recovery = facts["recovery"]
            selected[role] = {
                **facts,
                "recovery_value": float(recovery[fixed_key]) + maximum * float(recovery[percent_key]) / 100,
            }
        if ammo_kind is not None:
            ammo_candidates = []
            for item_id in sorted(shop_items & AMMO_ITEMS[ammo_kind]):
                facts = facts_cache.get(item_id)
                if facts is None:
                    facts = item_facts(workbench_name, item_id)
                    facts_cache[item_id] = facts
                if facts.get("stack_max_explicit") is not True:
                    raise SystemExit(f"弹药最大堆叠未显式提供：{item_id}")
                info = facts["info"]
                attack = info.get("incPAD", 0) if isinstance(info, dict) else 0
                ammo_candidates.append((int(attack) if type(attack) is int else 0, item_id, facts))
            if not ammo_candidates:
                missing.append("ammo")
            else:
                _, _, selected["ammo"] = max(ammo_candidates, key=lambda candidate: (candidate[0], candidate[1]))
        if missing:
            reasons.append(f"{shop_map}:{','.join(missing)}")
            continue
        if shop_map == current:
            legs: list[dict[str, object]] = []
        else:
            try:
                legs = route_legs(workbench_name, current, shop_map)
            except SystemExit:
                continue
        candidate = dict(shop, selected=selected, legs=legs)
        if best is None or len(legs) < len(best[1]["legs"]):
            best = (shop_map, candidate)
    if best is None:
        detail = "; ".join(reasons) if reasons else "全部不可达"
        raise SystemExit(f"没有可达且能完整供应本轮物品的商店：{detail}")
    return best


def write_route(workbench_name: str, start: int, goal: int) -> Path:
    role_directory = REPO_ROOT / "private/workbenches" / workbench_name
    route_path = role_directory / "bot/route.supply.json"
    route_path.parent.mkdir(parents=True, exist_ok=True)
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
    result = workbench(workbench_name, "script", "run", "bot/supply_travel.lua", "--seconds", str(timeout_seconds))
    if result.returncode != 0:
        raise SystemExit(
            f"跨图失败，尚未购买；请先核对会话终态和当前位置，勿盲目重试。\nstdout: {result.stdout}\nstderr: {result.stderr}"
        )
    if read_character(workbench_name).get("map_id") != goal:
        raise SystemExit("跨图终态未确认到达目标，尚未购买；请核对会话和当前位置，勿盲目重试。")


def open_shop(workbench_name: str, npc_name: str) -> None:
    if read_character(workbench_name).get("map_id") == 100000102 and npc_name == "卢娜":
        result = cli_json(workbench_name, "script", "run", "bot/shop_approach.lua", "--seconds", "40")
        script = result.get("script")
        if (
            result.get("status") != "completed"
            or not isinstance(script, dict)
            or script.get("control_released") is not True
        ):
            raise SystemExit(f"同平台接近未确认完成与放键，尚未购买；请核对位置和会话：{result}")
    cli_json(workbench_name, "talk", npc_name)
    if read_shop(workbench_name).get("open") is not True:
        raise SystemExit("商店打开未确认，尚未购买；请核对窗口和位置")


def read_shop(workbench_name: str) -> dict[str, object]:
    return cli_json(workbench_name, "shop", "read")


def buy(workbench_name: str, item_id: int, count: int) -> dict[str, object]:
    return cli_json(workbench_name, "shop", "buy", str(item_id), "--count", str(count))


def sell(workbench_name: str, item_id: int, count: int, slot: int | None = None) -> dict[str, object]:
    arguments = ["shop", "sell", str(item_id), "--count", str(count)]
    if slot is not None:
        arguments.extend(["--slot", str(slot)])
    return cli_json(workbench_name, *arguments)


def close_shop(workbench_name: str) -> None:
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


def sync_supply_configs(workbench_name: str, plan: dict[str, object]) -> None:
    bot_dir = REPO_ROOT / "private/workbenches" / workbench_name / "bot"
    if not bot_dir.is_dir():
        raise SystemExit("机器人目录不存在，未同步补给配置")
    roles = cast(dict[str, dict[str, object]], plan["roles"])
    aggregate = cast(dict[int, dict[str, object]], plan["items"])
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
    config_temp = config_path.with_name(f".{config_path.name}.{os.getpid()}.tmp")
    config_temp.write_text("\n".join(output).rstrip() + "\n", encoding="utf-8")
    os.replace(config_temp, config_path)

    supply_lines = ["# 由 tools/bot_supply.py 维护；低水位为每类一组。"]
    for role, prefix in (("hp", "red"), ("mp", "blue"), ("ammo", "arrow")):
        if role not in roles:
            continue
        item_id = int(roles[role]["item_id"])
        low = int(aggregate[item_id]["low"])
        supply_lines.extend((f"{prefix}_item={item_id}", f"{prefix}_low={low}"))
    supply_path = bot_dir / "supply.conf"
    supply_temp = supply_path.with_name(f".{supply_path.name}.{os.getpid()}.tmp")
    supply_temp.write_text("\n".join(supply_lines) + "\n", encoding="utf-8")
    os.replace(supply_temp, supply_path)


def restock(
    workbench_name: str,
    dry_run: bool = True,
    max_cost: int = 5_000_000,
    max_count: int = 20_000,
    sell_etc: tuple[int, ...] = (),
    town_only: int | None = None,
) -> dict[str, object]:
    if max_cost < 0 or max_count < 1:
        raise SystemExit("金额上限须非负，数量上限须为正")
    plan = supply_plan(workbench_name)
    shop_map = int(plan["shop_map"])
    needs = {int(item_id): int(gap) for item_id, gap in cast(dict[str, int], plan["gaps"]).items() if gap > 0}
    candidates = [item for item in junk_list(workbench_name) if item["item_id"] in sell_etc]
    report = {
        "plan": plan,
        "shop_map": shop_map,
        "shop": plan["shop"],
        "buy": needs,
        "sell_candidates": candidates,
        "max_cost": max_cost,
        "max_count": max_count,
        "dry_run": dry_run,
    }
    if town_only is not None and (plan["map_id"] != town_only or shop_map != town_only):
        raise SystemExit("当前位置或商店不在批准的安全城镇，未购买")
    if dry_run:
        return report
    bot_dir = REPO_ROOT / "private/workbenches" / workbench_name / "bot"
    if not bot_dir.is_dir():
        raise SystemExit("机器人目录不存在，未移动、未购买")
    if not needs:
        sync_supply_configs(workbench_name, plan)
        report["after"] = plan
        report["status"] = "complete"
        return report
    if plan["map_id"] != shop_map:
        travel(workbench_name, shop_map, 240)
    try:
        open_shop(workbench_name, str(plan["shop"]))
    except SystemExit as error:
        raise SystemExit(f"打开商店失败，尚未购买；请核对当前位置、脚本终态和窗口：{error}") from error
    results: dict[str, list[dict[str, object]]] = {"sell": [], "buy": []}
    report["results"] = results

    def confirmed_receipts() -> str:
        if not results["sell"] and not results["buy"]:
            return ""
        return json.dumps(results, ensure_ascii=False, separators=(",", ":"))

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
                        or money_before - money_after != prices[item_id] * chunk
                        or money_after < 0
                    ):
                        raise SystemExit(f"购买结果未确认，可能已交易，请勿重放：{transaction}")
                    results["buy"].append(transaction)
                    remaining -= chunk
            after = supply_plan(workbench_name)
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


def authorized_route(workbench_name: str, start: int, goal: int, allowed: list[dict[str, object]]) -> dict[str, object]:
    result = subprocess.run(
        [sys.executable, str(WORKTREE / "tools/bot_route.py"), workbench_name, str(start), str(goal)],
        text=True,
        capture_output=True,
    )
    if result.returncode:
        raise SystemExit(f"生成白名单路线失败：{result.stdout} {result.stderr}")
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
        raise SystemExit("路线身份或起点无效；保持停手")
    for index, leg in enumerate(legs):
        destination = legs[index + 1].get("map") if index + 1 < len(legs) else goal
        if {"from": leg.get("map"), "to": destination, "portal": leg.get("portal")} not in allowed:
            raise SystemExit("路线包含未授权地图或传送门；保持停手")
    return route


def supply_cycle(workbench_name: str, session_id: str, apply: bool, watch_seconds: int) -> dict[str, object]:
    """仅在明确授权的城镇交易，逐段验证回图路线；一次会话最多执行一次。"""
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", session_id):
        raise SystemExit("会话 ID 无效")
    if not re.fullmatch(r"(?:live|dev)/[a-zA-Z0-9_-]+", workbench_name):
        raise SystemExit("工作台名称无效")
    if watch_seconds < 0:
        raise SystemExit("等待时间须非负")
    bot_dir = REPO_ROOT / "private/workbenches" / workbench_name / "bot"
    config_path = bot_dir / "supply_host.json"
    if not config_path.is_file():
        raise SystemExit("未配置安全城镇和路线白名单；未移动、未购买")
    config = json.loads(config_path.read_text(encoding="utf-8"))
    towns, allowed = config.get("safe_towns"), config.get("allowed_legs")
    max_cost, max_count = config.get("max_cost", 5_000_000), config.get("max_count", 20_000)
    if (
        not isinstance(towns, list)
        or not towns
        or any(type(x) is not int for x in towns)
        or not isinstance(allowed, list)
        or type(max_cost) is not int
        or max_cost < 0
        or type(max_count) is not int
        or max_count < 1
    ):
        raise SystemExit("安全城镇或路线白名单无效；未移动、未购买")
    for leg in allowed:
        if (
            not isinstance(leg, dict)
            or type(leg.get("from")) is not int
            or type(leg.get("to")) is not int
            or not isinstance(leg.get("portal"), str)
        ):
            raise SystemExit("路线白名单无效；未移动、未购买")
    deadline = time.monotonic() + watch_seconds
    while True:
        event, arrived = None, None
        for path in (bot_dir / "events.1.jsonl", bot_dir / "events.jsonl"):
            if not path.is_file():
                continue
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    entry = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if (
                    isinstance(entry, dict)
                    and entry.get("type") == "supply/low"
                    and isinstance(entry.get("data"), dict)
                    and entry["data"].get("session_id") == session_id
                ):
                    event = entry["data"]
                elif (
                    event
                    and isinstance(entry, dict)
                    and entry.get("type") == "supply/retreat"
                    and isinstance(entry.get("data"), dict)
                    and entry["data"].get("session_id") == session_id
                    and entry["data"].get("result") == "arrived"
                ):
                    arrived = entry["data"]
        if event and arrived:
            break
        state_path = bot_dir / "state.json"
        if event and state_path.is_file():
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
            raise SystemExit("未确认同一会话的低补给及撤退到达事件；未移动、未购买")
        time.sleep(min(1, max(0, deadline - time.monotonic())))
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
    while True:
        status = cli_json(workbench_name, "script", "status", "--session", session_id)
        script = status.get("script")
        if (
            isinstance(script, dict)
            and script.get("id") == session_id
            and script.get("status") == "completed"
            and script.get("control_released") is True
        ):
            break
        if time.monotonic() >= deadline:
            raise SystemExit("低补给会话尚未正常结束并确认放键；未移动、未购买")
        time.sleep(min(0.2, max(0, deadline - time.monotonic())))
    scripts = status.get("scripts")
    if not isinstance(scripts, list) or any(not isinstance(s, dict) or s.get("status") == "running" for s in scripts):
        raise SystemExit("仍有活动脚本或脚本状态不完整；未移动、未购买")
    character = read_character(workbench_name)
    town = character.get("map_id")
    if type(town) is not int or town not in towns:
        raise SystemExit("角色不在白名单安全城镇；未移动、未购买")
    plan = supply_plan(workbench_name)
    shop_map = int(plan["shop_map"])
    if shop_map not in towns:
        raise SystemExit("商店不在安全地图白名单；未移动、未购买")
    plan_path = bot_dir / "plan.conf"
    plan_text = plan_path.read_text(encoding="utf-8") if plan_path.is_file() else ""
    matches = re.findall(r"^\s*hunt_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    if len(matches) != 1:
        raise SystemExit("狩猎地图绑定缺失或不唯一；未移动、未购买")
    hunt_map = int(matches[0])
    safe_maps = re.findall(r"^\s*safe_map\s*=\s*(\d+)\s*$", plan_text, re.MULTILINE)
    if len(safe_maps) != 1 or int(safe_maps[0]) != town or arrived.get("map_id") != town or arrived.get("goal") != town:
        raise SystemExit("撤退到达事件、配置安全地图与当前位置不一致；未移动、未购买")
    receipt = bot_dir / ("supply-cycle-" + session_id + ".json")
    if receipt.exists():
        raise SystemExit("此会话已有补给记录；请核对现场，勿重放")
    outbound = authorized_route(workbench_name, town, shop_map, allowed) if town != shop_map else None
    authorized_route(workbench_name, shop_map, hunt_map, allowed) if shop_map != hunt_map else None
    report = {
        "session_id": session_id,
        "town": town,
        "shop_map": shop_map,
        "hunt_map": hunt_map,
        "dry_run": not apply,
        "max_cost": max_cost,
        "max_count": max_count,
    }
    if not apply:
        report["outbound"] = outbound
        report["plan"] = plan
        return report
    # 写入不可覆盖的开始记录；崩溃或部分交易后不自动重放。
    try:
        with receipt.open("x", encoding="utf-8") as file:
            json.dump({"status": "started", **report}, file, ensure_ascii=False)
    except FileExistsError as error:
        raise SystemExit("此会话已被处理，禁止重放") from error
    try:
        if outbound:
            (bot_dir / "route.supply.json").write_text(
                json.dumps(outbound, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            travel(workbench_name, shop_map, 240, route_prepared=True)
        report["restock"] = restock(
            workbench_name,
            dry_run=False,
            town_only=shop_map,
            max_cost=max_cost,
            max_count=max_count,
        )
        after = report["restock"].get("after")
        if not isinstance(after, dict) or after.get("safe_to_resume") is not True:
            report["status"] = "partial_stopped"
            report["deficits"] = after.get("gaps") if isinstance(after, dict) else None
            receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            return report
        if read_character(workbench_name).get("map_id") != shop_map:
            raise SystemExit("交易后位置已变化；停止回图")
        command = [sys.executable, str(WORKTREE / "tools/botctl")]
        result = subprocess.run(
            [*command, "plan", workbench_name, "--hunt-map", str(hunt_map)], text=True, capture_output=True
        )
        if result.returncode:
            raise SystemExit(f"补货后生成回图路线失败，保持停手：{result.stdout} {result.stderr}")
        route = json.loads((bot_dir / "route.json").read_text(encoding="utf-8"))
        legs = route.get("legs")
        if route.get("from") != shop_map or route.get("goal") != hunt_map or not isinstance(legs, list):
            raise SystemExit("回图路线身份不匹配，保持停手")
        if (shop_map != hunt_map and not legs) or (
            legs and (not isinstance(legs[0], dict) or legs[0].get("map") != shop_map)
        ):
            raise SystemExit("回图路线为空或起点不匹配，保持停手")
        if any(not isinstance(leg, dict) for leg in legs):
            raise SystemExit("回图路线无效，保持停手")
        for index, leg in enumerate(legs):
            destination = legs[index + 1].get("map") if index + 1 < len(legs) else hunt_map
            if {"from": leg.get("map"), "to": destination, "portal": leg.get("portal")} not in allowed:
                raise SystemExit("回图路线包含未授权地图或传送门，保持停手")
        for args in (("start", workbench_name), ("send", workbench_name, "--kind", "hunt")):
            result = subprocess.run([*command, *args], text=True, capture_output=True)
            if result.returncode:
                raise SystemExit(f"补货后恢复失败；请核对机器人会话：{result.stdout} {result.stderr}")
        report["status"] = "resume_requested"
        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    except (SystemExit, OSError, ValueError) as error:
        if isinstance(error, RestockError):
            report["restock"] = error.report
        report["status"], report["error"] = "failed", str(error)
        receipt.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        raise

    return report


def supervise(workbench_name: str, apply: bool) -> None:
    """持续监听状态会话；有低补给时执行一次闭环，失败即退出。"""
    if not re.fullmatch(r"(?:live|dev)/[a-zA-Z0-9_-]+", workbench_name):
        raise SystemExit("工作台名称无效")
    bot_dir = REPO_ROOT / "private/workbenches" / workbench_name / "bot"
    if not (bot_dir / "supply_host.json").is_file():
        raise SystemExit("未配置安全白名单，未启动补货监听")
    handled = set()
    while True:
        state_path = bot_dir / "state.json"
        if state_path.is_file():
            try:
                state = json.loads(state_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                time.sleep(1)
                continue
            session_id = state.get("session_id") if isinstance(state, dict) else None
            if isinstance(session_id, str) and session_id not in handled:
                for path in (bot_dir / "events.1.jsonl", bot_dir / "events.jsonl"):
                    if not path.is_file():
                        continue
                    for line in path.read_text(encoding="utf-8").splitlines():
                        try:
                            event = json.loads(line)
                        except json.JSONDecodeError:
                            continue
                        if (
                            isinstance(event, dict)
                            and event.get("type") == "supply/low"
                            and isinstance(event.get("data"), dict)
                            and event["data"].get("session_id") == session_id
                        ):
                            report = supply_cycle(workbench_name, session_id, apply, 3600)
                            print(json.dumps(report, ensure_ascii=False), flush=True)
                            handled.add(session_id)
                            break
                    if session_id in handled:
                        break
        time.sleep(1)


def do_junk(
    workbench_name: str,
    dry_run: bool,
    include_equipment: bool,
    equipment_slots: tuple[int, ...] = (),
    sell_etc: tuple[int, ...] = (),
    max_count: int = 1000,
) -> dict[str, object]:
    if max_count < 1 or any(slot < 1 for slot in equipment_slots) or len(set(equipment_slots)) != len(equipment_slots):
        raise SystemExit("数量上限和装备槽位须为正，且槽位不能重复")
    if include_equipment and not dry_run and not equipment_slots:
        raise SystemExit("装备实例属性未知，禁止自动出售装备；请人工确认并指定槽位")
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
        raise SystemExit("未指定人工确认的 ETC 物品或装备槽位，未出售")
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
    restock_parser = sub.add_parser("restock", help="就近买补给")
    restock_parser.add_argument("workbench")
    mode = restock_parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--apply", action="store_true")
    restock_parser.add_argument("--max-cost", type=int, default=5_000_000)
    restock_parser.add_argument("--max-count", type=int, default=20_000)
    restock_parser.add_argument(
        "--sell-etc", type=int, action="append", default=[], help="人工确认可出售的 etc 物品 ID，可重复"
    )
    cycle = sub.add_parser("cycle", help="等待低补给事件并按白名单补货回图")
    cycle.add_argument("workbench")
    cycle.add_argument("--session", required=True)
    cycle.add_argument("--apply", action="store_true")
    cycle.add_argument("--watch-seconds", type=int, default=0)
    supervisor = sub.add_parser("supervise", help="持续监听低补给并执行白名单闭环")
    supervisor.add_argument("workbench")
    supervisor.add_argument("--apply", action="store_true")
    junk_parser = sub.add_parser("junk", help="卖无用垃圾")
    junk_parser.add_argument("workbench")
    junk_mode = junk_parser.add_mutually_exclusive_group()
    junk_mode.add_argument("--dry-run", action="store_true")
    junk_mode.add_argument("--apply", action="store_true")
    junk_parser.add_argument(
        "--include-equipment",
        action="store_true",
        help="预览装备及未知原因；出售必须逐个指定 --equipment-slot",
    )
    junk_parser.add_argument(
        "--equipment-slot", type=int, action="append", default=[], help="人工确认出售的装备槽位，可重复"
    )
    junk_parser.add_argument(
        "--sell-etc", type=int, action="append", default=[], help="人工确认出售的 ETC 物品 ID，可重复"
    )
    junk_parser.add_argument("--max-count", type=int, default=1000, help="单次最多出售的物品数")
    gear = sub.add_parser("gear", help="装备升级建议")
    gear.add_argument("workbench")
    return root


def main(argv: list[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        if args.command == "status":
            print(json.dumps(supply_plan(args.workbench), ensure_ascii=False, indent=2))
        elif args.command == "restock":
            print(
                json.dumps(
                    restock(args.workbench, not args.apply, args.max_cost, args.max_count, tuple(args.sell_etc)),
                    ensure_ascii=False,
                    indent=2,
                )
            )
        elif args.command == "cycle":
            print(
                json.dumps(
                    supply_cycle(args.workbench, args.session, args.apply, args.watch_seconds),
                    ensure_ascii=False,
                    indent=2,
                )
            )
        elif args.command == "supervise":
            supervise(args.workbench, args.apply)
        elif args.command == "junk":
            print(
                json.dumps(
                    do_junk(
                        args.workbench,
                        not args.apply,
                        args.include_equipment,
                        tuple(args.equipment_slot),
                        tuple(args.sell_etc),
                        args.max_count,
                    ),
                    ensure_ascii=False,
                    indent=2,
                )
            )
        elif args.command == "gear":
            print(json.dumps(gear_advice(args.workbench), ensure_ascii=False, indent=2))
        return 0
    except SystemExit as error:
        print(f"补给工具失败：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
