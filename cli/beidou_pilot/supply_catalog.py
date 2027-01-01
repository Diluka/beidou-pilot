"""启动和续启时投影同版商品、收购类别与客户端 IMG，不决定买卖。"""

import os
from pathlib import Path

from tools.shop_index import load_index
from tools.shop_selection import Shop, shops_at

from . import commerce_catalog
from .backend import Backend
from .catalog import _properties
from .control_lease import atomic_write_text
from .errors import ClientError
from .img_resources import ImgDirectory
from .resources import load_resources


FOOD_ID = 2120000
MEDICINE_GROUPS = (200, 201, 202)
RECHARGE_BASES = frozenset((2070000, 2330000))


def _ammo_groups(job: int | None, weapon_id: int | None) -> tuple[int, ...]:
    # 当前武器使用的弹药；运行中可能转职换枪时由 prepare 另保留子弹。
    if weapon_id:
        category = weapon_id // 10000
        if weapon_id == 1472063 or category in (145, 146):
            return (206,)
        if category == 147:
            return (207,)
        if category == 149:
            return (233,)
        return ()
    family = job // 100 if job is not None else None
    if family in (3, 13):
        return (206,)
    if family in (4, 14):
        return (206, 207)
    if family in (5, 15):
        return (233,)
    if family in (1, 2, 11, 12, 21):
        return ()
    return (206, 207, 233)


def _items(
    image: ImgDirectory, group: int, consumables: list[str] | None, allowed: frozenset[int]
) -> dict[int, tuple[int, ...]]:
    # 药和弹药保留后续拾取的候选；宠物食品只请求固定编号的 info。
    names = (f"{FOOD_ID:08d}",) if group == 212 else image.child_names(())
    items = {}
    for name in names:
        if len(name) != 8 or not name.isdecimal():
            continue
        item_id = int(name)
        if item_id // 10000 != group:
            continue
        recovery = [0, 0, 0, 0]
        mixed = False
        if group in MEDICINE_GROUPS:
            node, _ = image.read_tree((name,), canvases="none", children=("info", "spec"))
            if node is None or (info_node := node.find("./imgdir[@name='info']")) is None:
                continue
            info = _properties(info_node)
            spec = _properties(node.find("./imgdir[@name='spec']"))
            if consumables is not None and info and (not allowed or item_id in allowed):
                consumables.append(commerce_catalog.consumable(item_id, info, spec))
            if info.get("quest") or info.get("mcType") or spec.get("consumeOnPickup") or spec.get("party"):
                continue
            recovery = [spec.get(key, 0) for key in ("hp", "mp", "hpR", "mpR")]
            if not any(recovery) or any(type(value) is not int or value < 0 for value in recovery):
                continue
            mixed = bool(spec.keys() - {"hp", "mp", "hpR", "mpR"})
        else:
            fields = ("slotMax", "reqLevel", "unitPrice") if group in (207, 233) else ("slotMax", "reqLevel")
            info_node, _ = image.read_tree((name, "info"), canvases="none", children=fields)
            if info_node is None or info_node.tag != "imgdir":
                continue
            info = _properties(info_node)
        # 普通消费品缺省 100；弹药不猜上限，飞镖和子弹只给基础值。
        stack = info.get("slotMax", 0 if group in (206, 207, 233) else 100)
        level = info.get("reqLevel", 0)
        if type(stack) is not int or stack <= 0 or type(level) is not int or level < 0:
            continue
        items[item_id] = (item_id, stack, level, *recovery)
        if mixed:
            # 附带状态的恢复品不能在紧急用药时绕过强度比较。保留原补给清单。
            items[item_id] += (1,)
        if group in (207, 233):
            unit = info.get("unitPrice")
            priced = type(unit) in (int, float) and 0 < unit <= 0x7FFFFFFF
            items[item_id] += (int(priced),)
    return items


def _shops() -> list[Shop]:
    source = os.environ.get("BEIDOU_SHOP_INDEX")
    if not source:
        return []
    try:
        index = load_index(source)
    except (OSError, ValueError):
        return []
    version = index["source_versions"].get("shops")
    expected = os.environ.get("BEIDOU_SHOP_SERVER_VERSION")
    if not expected or version != expected:
        return []
    placements = index["source_metadata"].get("placements")
    coverage = placements.get("coverage") if isinstance(placements, dict) else None
    maps = coverage.get("maps_without_static_mobs") if isinstance(coverage, dict) else None
    if not isinstance(maps, list) or not all(type(mid) is int for mid in maps):
        return []
    safe = set(maps)
    shops = []
    for shop in shops_at(index):
        if shop.map_id not in safe or shop.entry != "ordinary":
            continue
        if (
            not 0 < shop.npc_id <= 2147483647
            or not 0 < shop.shop_id <= 2147483647
            or not 0 <= shop.map_id <= 2147483647
        ):
            return []
        shops.append(shop)
    return shops


def prepare(backend: Backend, path: Path, *, job: int | None, weapon_id: int | None, maintenance: bool) -> str | None:
    """仅使用匹配服务版本的 Bot 共享货单。货单不可用时仍发布客户端物品供护理。"""
    try:
        game_data = load_resources(backend.root).game_data
        directory = _shops() if maintenance else []
        # 目录仅在启动和续启时生成，初心者可能在本次运行中一转并从其他武器切换到枪。
        can_switch_to_gun = maintenance and job in (0, 500, 520, 521, 522)
        commerce = (
            commerce_catalog.settings(backend, directory, include_starter_gun=can_switch_to_gun)
            if maintenance
            else commerce_catalog.Commerce()
        )
        # 8 已表示充值；设置栏单独使用 16，不能把栏号 3 当成装备和消耗的组合。
        accepted = [
            sum(bit for kind, bit in ((1, 1), (2, 2), (3, 16), (4, 4)) if shop.accepts({kind})) for shop in directory
        ]
        categories = 0
        for mask in accepted:
            categories |= mask
        inventory_ids, equipped = (
            commerce_catalog.inventory(backend, commerce, categories) if maintenance else (set(), None)
        )
        ammo = _ammo_groups(job, weapon_id or equipped) if maintenance else ()
        if can_switch_to_gun and 233 not in ammo:
            ammo = (*ammo, 233)
        groups = (*MEDICINE_GROUPS, 212, *ammo) if maintenance else MEDICINE_GROUPS
        consumables: list[str] = []
        sales = consumables if categories & 2 and not commerce.blocked else None
        # 清包需要识别当前武器不用的弹药；补货和充值仍只看原有 groups 与基础商品。
        plain = {203, 204, 206, 207, 210, 233} if sales is not None else set()
        if categories & 16 and not commerce.blocked:
            plain.add(301)
        if commerce.item_ids:
            plain.intersection_update(item_id // 10000 for item_id in commerce.item_ids)
        items = {}
        incomplete = False
        for group in sorted(set(groups) | plain):
            folder = "Install" if group == 301 else "Consume"
            source = game_data / f"Item/{folder}/{group:04d}.img"
            if not source.is_file():
                if group in groups and group not in MEDICINE_GROUPS:
                    incomplete = True
                continue
            try:
                image = ImgDirectory(source, single_file=True)
            except ClientError as error:
                if error.code != "metadata_unreadable":
                    raise
                # 仅供清包识别的资料缺失不影响补货。
                if group in groups:
                    incomplete = True
                continue
            if group in groups:
                items.update(_items(image, group, sales, commerce.item_ids))
            if group in plain:
                consumables.extend(commerce_catalog.plain_items(image, group, commerce.item_ids))
        if not items:
            raise ValueError("未找到客户端补给物品资料")
        # 即使未加载另一类弹药，也不能漏掉只售该基础商品的充值店。bit 8 不授权购买或收购。
        if 207 in ammo or 233 in ammo:
            for index, shop in enumerate(directory):
                basic = RECHARGE_BASES.intersection(shop.items or ())
                if basic.isdisjoint(items) and any(item // 10000 not in ammo for item in basic):
                    accepted[index] |= 8
        extended = bool(any(accepted) or commerce.equipment or commerce.blocked or commerce.reserved)
        shops = []
        for shop, mask in zip(directory, accepted, strict=True):
            ids = sorted((shop.items or frozenset()).intersection(items))
            equipment = commerce.equipment.get((shop.map_id, shop.npc_id), set())
            if ids or mask or equipment:
                extra = (mask, *sorted(equipment)) if extended else ()
                shops.append((shop.map_id, shop.npc_id, shop.shop_id, len(ids), *ids, *extra))
        version = 3 if extended else (1 if shops else 2)
        rows = [(version, FOOD_ID, len(items), len(shops)), *sorted(items.values()), *sorted(shops)]
        if any(value < 0 or value > 2147483647 for row in rows for value in row):
            raise ValueError("补给目录数值越界")
        text = "".join("\t".join(map(str, row)) + "\n" for row in rows)
        if extended:
            text += commerce_catalog.project(game_data, commerce, categories, consumables, inventory_ids)
        atomic_write_text(path, text)
        return "supply_catalog_unavailable" if incomplete or (maintenance and not shops) else None
    except (ClientError, OSError, ValueError) as error:
        raise ClientError("supply_catalog_unavailable", "补给静态目录不可用。", {"reason": str(error)}) from error
