"""从同版共享货单和客户端消费品 IMG 生成纯数字目录，不访问角色或决定购买。"""

import os
from pathlib import Path

from tools.shop_index import load_index
from tools.shop_selection import shops_at

from .backend import Backend
from .catalog import _properties
from .control_lease import atomic_write_text
from .errors import ClientError
from .img_resources import ImgDirectory
from .resources import load_resources


FOOD_ID = 2120000
RETURN_SCROLL = 2030000
MEDICINE_GROUPS = (200, 201, 202)


def _items(game_data: Path) -> dict[int, tuple[int, ...]]:
    # 只打开消费品目录；保留商店不卖、角色可能已经持有的药和待充值的组。
    images = ImgDirectory(game_data / "Item" / "Consume")
    items = {}
    for group in (*MEDICINE_GROUPS, 203, 206, 207, 212, 233):
        tree, _ = images.read_tree((f"{group:04d}.img",))
        if tree is None:
            continue
        for node in tree:
            name = node.get("name", "")
            if len(name) != 8 or not name.isdecimal():
                continue
            item_id = int(name)
            if item_id // 10000 != group or (group in (203, 212) and item_id not in (RETURN_SCROLL, FOOD_ID)):
                continue
            info_node = node.find("./imgdir[@name='info']")
            if info_node is None:
                continue
            info = _properties(info_node)
            # tools/BOT_SUPPLY.md：普通消费品缺省 100；弹药不猜上限，飞镖和子弹只给基础值。
            stack = info.get("slotMax", 0 if group in (206, 207, 233) else 100)
            level = info.get("reqLevel", 0)
            if type(stack) is not int or stack <= 0 or type(level) is not int or level < 0:
                continue
            recovery = [0, 0, 0, 0]
            if group in MEDICINE_GROUPS:
                spec = _properties(node.find("./imgdir[@name='spec']"))
                if info.get("quest") or info.get("mcType") or spec.get("consumeOnPickup") or spec.get("party"):
                    continue
                recovery = [spec.get(key, 0) for key in ("hp", "mp", "hpR", "mpR")]
                if not any(recovery) or any(type(value) is not int or value < 0 for value in recovery):
                    continue
            items[item_id] = (item_id, stack, level, *recovery)
            if group in MEDICINE_GROUPS and spec.keys() - {"hp", "mp", "hpR", "mpR"}:
                # 附带状态的恢复品不能在紧急用药时绕过强度比较。保留原补给清单。
                items[item_id] += (1,)
            if group in (207, 233):
                # 价格属性来自物品本身，换一家店也无法补齐。仅投影事实，具体费用仍逐槽核验。
                unit = info.get("unitPrice")
                priced = type(unit) in (int, float) and 0 < unit <= 0x7FFFFFFF
                items[item_id] += (int(priced),)
    return items


def _shops(items: dict[int, tuple[int, ...]]) -> list[tuple[int, ...]]:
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
        if shop.map_id not in safe or shop.entry != "ordinary" or not shop.items:
            continue
        if shop.npc_id <= 0 or shop.shop_id <= 0:
            return []
        ids = sorted(shop.items.intersection(items))
        if ids:
            shops.append((shop.map_id, shop.npc_id, shop.shop_id, len(ids), *ids))
    return shops


def prepare(backend: Backend, path: Path) -> str | None:
    """仅使用匹配服务版本的 Bot 共享货单。货单不可用时仍发布客户端物品供护理。"""
    try:
        items = _items(load_resources(backend.root).game_data)
        if not items:
            raise ValueError("未找到客户端补给物品资料")
        shops = _shops(items)
        # 版本（1 完整、2 仅物品）、食品、物品行数、商店行数。没有交易授权字段。
        rows = [(1 if shops else 2, FOOD_ID, len(items), len(shops)), *sorted(items.values()), *sorted(shops)]
        if any(value < 0 or value > 2147483647 for row in rows for value in row):
            raise ValueError("补给目录数值越界")
        atomic_write_text(path, "".join("\t".join(map(str, row)) + "\n" for row in rows))
        return None if shops else "supply_catalog_unavailable"
    except (ClientError, OSError, ValueError) as error:
        raise ClientError("supply_catalog_unavailable", "补给静态目录不可用。", {"reason": str(error)}) from error
