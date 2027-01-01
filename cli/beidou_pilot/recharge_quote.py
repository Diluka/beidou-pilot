"""按原版 IMG、精通等级和消费栏原槽计算整组充值费用，不操作商店。"""

from .backend import Backend, ClientError, JsonObject
from .catalog import Catalog
from .engines.shop import ShopSnapshot


def unit_price_ticks(unit: float) -> int:
    """北斗 1.12 充值和收购共用 getRoundedUnitPrice(..., 5)：最近的 1/32，平局向上。"""
    scaled = unit * 32
    ticks = int(scaled)
    return ticks + (scaled - ticks >= 0.5)


def quotes(
    backend: Backend, *, shop: ShopSnapshot | None = None, target: tuple[int, int] | None = None
) -> tuple[list[JsonObject], list[JsonObject]]:
    """一次核对原槽充值与本店可购基础组；充值派发前只为指定 (slot, item_id) 核价。"""
    inventory = backend.read("inventory", "--type", "2")
    if shop is not None and any(
        shop.get(key) is None or shop[key] != inventory.get(key) for key in ("instance_id", "scene_generation")
    ):
        raise ClientError("observation_changed", "商店与消费栏不属于同一实例和场景，未计算报价。")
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
        if target is None or target == (slot, item_id):
            groups.append((slot, item_id, quantity))

    offers = [
        item
        for item in (shop["buy_items"] if shop is not None else ())
        if item["item_id"] in (2070000, 2330000)
        and item.get("bundle_quantity") == 1
        and item.get("raw_price") == item.get("unit_price")
        and type(item["unit_price"]) is int
        and item["unit_price"] > 0
    ]
    item_ids = {item_id for _, item_id, _ in groups} | {item["item_id"] for item in offers}
    if not item_ids:
        return [], []
    facts = _group_info(backend, item_ids, inventory)
    result: list[JsonObject] = []
    for slot, item_id, quantity in groups:
        if item_id not in facts:
            continue
        capacity, info = facts[item_id]
        if quantity >= capacity:
            continue
        unit = info.get("unitPrice")
        if type(unit) not in (int, float) or not 0 < unit <= 0x7FFFFFFF:
            continue
        # Shop.recharge 再对整组差额的总价向上取整。不能按每枚取整，也不能用 info.price。
        cost = ((capacity - quantity) * unit_price_ticks(unit) + 31) // 32
        if 0 < cost <= 0x7FFFFFFF:
            result.append({"item_id": item_id, "slot": slot, "quantity": quantity, "capacity": capacity, "cost": cost})
    purchase: list[JsonObject] = [
        {"item_id": item["item_id"], "capacity": facts[item["item_id"]][0], "cost": item["unit_price"]}
        for item in offers
        if item["item_id"] in facts
    ]
    return result, purchase


def capacity(backend: Backend, item_id: int) -> int | None:
    """购买前独立复核目标基础商品的实际容量，不要求已有库存。"""
    row = _group_info(backend, {item_id}).get(item_id)
    return row[0] if row is not None else None


def _group_info(
    backend: Backend, item_ids: set[int], inventory: JsonObject | None = None
) -> dict[int, tuple[int, JsonObject]]:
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
    catalog = Catalog(backend.root)
    result: dict[int, tuple[int, JsonObject]] = {}
    for item_id in item_ids:
        skill = "5200000" if item_id // 10000 == 233 else claw
        mastery = skills.get(skill, {"level": 0})
        level = mastery.get("level") if isinstance(mastery, dict) else None
        if type(level) is not int or level < 0:
            raise ClientError("skills_unavailable", "无法核实精通等级。", {"skill_id": skill})
        info = catalog.consume_properties(item_id, "info")
        stack = info.get("slotMax")
        if type(stack) is not int or stack <= 0:
            continue
        capacity = stack + 10 * level
        if capacity <= 0x7FFF:
            result[item_id] = capacity, info
    return result
