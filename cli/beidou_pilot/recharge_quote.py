"""按开发服的原版 IMG、精通等级和消费栏原槽计算整组充值费用，不操作商店。"""

from functools import cache
from pathlib import Path

from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog


def quotes(backend: Backend) -> list[JsonObject]:
    """只列出能确认容量和正价的未满组；是否适合当前装备、等级由 Lua 判断。"""
    inventory = backend.read("inventory", "--type", "2")
    limits, items = inventory.get("capacities"), inventory.get("items")
    limit = limits.get("2") if isinstance(limits, dict) else None
    if (
        inventory.get("native_values_valid") is not True
        or inventory.get("checksums_valid") is not True
        or inventory.get("unavailable") != []
        or type(limit) is not int
        or limit <= 0
        or not isinstance(items, list)
    ):
        raise ClientError("inventory_unavailable", "未能核实消费栏，无法确认充值组。")

    groups: list[tuple[int, int, int]] = []
    occupied: set[int] = set()
    for row in items:
        if not isinstance(row, dict) or type(row.get("inventory_type")) is not int:
            raise ClientError("inventory_unavailable", "消费栏记录不完整。")
        if row["inventory_type"] != 2:
            continue
        slot, item_id = row.get("slot"), row.get("item_id")
        if (
            type(slot) is not int
            or not 1 <= slot <= limit
            or slot in occupied
            or type(item_id) is not int
            or item_id // 1000000 != 2
        ):
            raise ClientError("inventory_unavailable", "无法唯一确认消费栏物品与栏位。")
        occupied.add(slot)
        if item_id // 10000 not in (207, 233):
            continue
        quantity = row.get("quantity")
        if type(quantity) is not int or quantity < 0:
            raise ClientError("inventory_unavailable", "充值组余量未知。", {"slot": slot})
        groups.append((slot, item_id, quantity))
    if not groups:
        return []

    limits_by_id = _capacities(backend, {item_id for _, item_id, _ in groups}, inventory)
    catalog = _catalog(backend.root)
    result: list[JsonObject] = []
    for slot, item_id, quantity in groups:
        capacity = limits_by_id.get(item_id)
        if capacity is None or quantity >= capacity:
            continue
        info = catalog.item(item_id)["info"]
        unit = info.get("unitPrice") if isinstance(info, dict) else None
        if type(unit) not in (int, float) or not 0 < unit <= 0x7FFFFFFF:
            continue
        # ItemInformationProvider.getRoundedUnitPrice(..., 5) 先取最近的 1/32，恰好一半向上；
        # Shop.recharge 再对整组差额的总价向上取整。不能按每枚取整，也不能用 info.price。
        scaled = unit * 32
        ticks = int(scaled)
        if scaled - ticks >= 0.5:
            ticks += 1
        cost = ((capacity - quantity) * ticks + 31) // 32
        if 0 < cost <= 0x7FFFFFFF:
            result.append({"item_id": item_id, "slot": slot, "quantity": quantity, "capacity": capacity, "cost": cost})
    return result


@cache
def _catalog(root: Path) -> Catalog:
    # 同一客户端目录复用已解析的 IMG；职业、精通、背包每次都重新观察。
    return Catalog(root)


def capacities(backend: Backend) -> dict[int, int]:
    """仅返回基础整组商品的实际容量，不要求已有库存，也不代表该店有售。"""
    return _capacities(backend, {2070000, 2330000})


def _capacities(backend: Backend, item_ids: set[int], inventory: JsonObject | None = None) -> dict[int, int]:
    # 职业在角色快照中，已学精通在独立技能观察中；不能跨场景拼接两次读数。
    state, learned = backend.read("observe"), backend.read("character")
    actor, skills = state.get("character"), learned.get("skills")
    if (
        state.get("native_values_valid") is not True
        or not isinstance(actor, dict)
        or type(actor.get("id")) is not int
        or actor["id"] <= 0
        or type(actor.get("job")) is not int
        or actor["job"] < 0
        or learned.get("character_id") != actor["id"]
        or learned.get("native_values_valid") is not True
        or learned.get("skills_complete") is not True
        or not isinstance(skills, dict)
        or any(
            state.get(k) is None
            or state[k] != learned.get(k)
            or (inventory is not None and state[k] != inventory.get(k))
            for k in ("instance_id", "scene_generation")
        )
    ):
        raise ClientError("skills_unavailable", "未确认同场景角色的职业与精通等级。")

    claw = "14100000" if actor["job"] // 100 == 14 else "4100000"
    catalog = _catalog(backend.root)
    result: dict[int, int] = {}
    for item_id in item_ids:
        skill = "5200000" if item_id // 10000 == 233 else claw
        mastery = skills.get(skill, {"level": 0})
        level = mastery.get("level") if isinstance(mastery, dict) else None
        if type(level) is not int or level < 0:
            raise ClientError("skills_unavailable", "无法核实精通等级。", {"skill_id": skill})
        info = catalog.item(item_id).get("info")
        if not isinstance(info, dict):
            continue
        stack = info.get("slotMax")
        if type(stack) is not int or stack <= 0:
            continue
        capacity = stack + 10 * level
        if capacity <= 0x7FFF:
            result[item_id] = capacity
    return result
