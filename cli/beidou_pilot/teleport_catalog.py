"""脚本中心超级传送：只读目录与原生门户路线投影，不打开菜单。"""

from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal

from .errors import ClientError, JsonObject, JsonValue

SOURCE = (
    "BeiDouMS/BeiDou-Server@00422c2ec4ccd915f71bbeaf6e38549dbe14efda:gms-server/scripts-zh-CN/BeiDouSpecial/万能传送.js"
)
SCRIPT_SHA256 = "932be1bce56254ae77e24c5fd38419539f8773a1802e3cbfe5a519f12109a377"
Category = Literal["boss", "leveling", "town", "activity"]


@dataclass(frozen=True)
class Destination:
    name: str
    map_id: int
    price: int
    category: Category
    category_index: int
    index: int
    label: str
    source: str = SOURCE

    @property
    def requires_scroll(self) -> bool:
        # V17 城镇首屏只完整显示链接 0..24。25 起矩形虽可读，但已被底栏裁切或在窗外。
        return self.category == "town" and self.index >= 25


# 更新时按脚本的分类及启用项原序核对，两个菜单都从 0 编号。仅记录事实：
# 地图号、实际扣费、同版本 gms-server/wz-zh-CN/String.wz/Map.img.xml 的 mapName、菜单别名（空为同名）。
_MENUS: dict[Category, tuple[tuple[int, int, str, str], ...]] = {
    "boss": (
        (230040420, 380000, "皮亚奴斯洞穴", "鱼王BOSS"),
        (220080000, 380000, "时间塔的隐秘场所", "闹钟BOSS"),
        (211042300, 380000, "扎昆入口", "扎昆BOSS"),
        (702070400, 380000, "藏经阁七层", "妖僧BOSS"),
        (541020700, 380000, "克雷塞尔遗迹 I", "树精BOSS"),
        (105100100, 380000, "寺院地下", "巨魔蝙蝠"),
        (240040700, 380000, "生命之穴入口", "暗黑龙王"),
        (270000100, 380000, "神殿入口", "品克缤BOSS"),
    ),
    "leveling": (
        (104040000, 500, "射手训练场Ⅰ", "射手训练场"),
        (101010100, 580, "大木林Ⅰ", "大木林"),
        (103000101, 680, "地铁一号线<第1地区>", "地铁<第1地区>"),
        (220010500, 780, "露台大厅", ""),
        (101030001, 880, "野猪的领土Ⅱ", ""),
        (103000105, 980, "地铁一号线<第4地区>", "地铁<第4地区>"),
        (100040103, 1080, "猴子森林Ⅱ", ""),
        (220040000, 1180, "时间之路<1>", "时间之路1"),
        (105040306, 1280, "巨人之林", ""),
        (250010304, 2280, "流浪熊的地盘", ""),
        (251010402, 2380, "红鼻子海盗团老巢2", "海盗团老巢2"),
        (541010010, 2580, "幽灵船 2", "幽灵船2"),
        (600020300, 2680, "机械蜘蛛洞穴", "狼蛛洞穴"),
        (240010500, 2780, "山羊峡谷", ""),
        (230040100, 2880, "深海峡谷2", ""),
        (551030100, 2980, "阴森世界入口", ""),
        (240030102, 3080, "消失的树林", ""),
        (240040511, 3280, "被遗忘的龙之巢穴", "被遗忘的龙之巢"),
        (541020000, 3580, "乌鲁城入口", ""),
    ),
    "town": (
        (104000000, 500, "明珠港", ""),
        (100000000, 800, "射手村", ""),
        (101000000, 800, "魔法密林", ""),
        (102000000, 800, "勇士部落", ""),
        (103000000, 800, "废弃都市", ""),
        (120000000, 800, "诺特勒斯号码头", ""),
        (105040300, 1000, "林中之城", ""),
        (140000000, 1000, "里恩", ""),
        (200000000, 1000, "天空之城", ""),
        (211000000, 5000, "冰峰雪域", ""),
        (230000000, 1000, "水下世界", ""),
        (222000000, 1000, "童话村", ""),
        (220000000, 5000, "玩具城", ""),
        (701000000, 5000, "上海外滩", "东方神州"),
        (250000000, 5000, "武陵", ""),
        (702000000, 1000, "嵩山镇", "少林寺"),
        (260000000, 500, "阿里安特", ""),
        (600000000, 500, "新叶城-市区中心", "新叶城"),
        (240000000, 5000, "神木村", ""),
        (261000000, 1000, "玛加提亚", "马加提亚"),
        (221000000, 1000, "地球防御本部", ""),
        (251000000, 1000, "百草堂", ""),
        (701000200, 10000, "上海豫园", ""),
        (550000000, 10000, "吉隆大都市", ""),
        (130000000, 1000, "圣地", ""),
        (551000000, 1000, "甘榜村", ""),
        (801000000, 1000, "昭和村", ""),
        (540010000, 1000, "樟宜机场", "新加坡机场"),
        (541000000, 1000, "驳船码头城", "新加坡码头"),
        (300000000, 1000, "阿尔泰营地", "艾林森林"),
        (270000100, 10000, "神殿入口", "时间神殿"),
        (702100000, 10000, "大雄宝殿", "藏经阁"),
        (800000000, 10000, "古代神社", ""),
        (130000200, 10000, "圣地岔路", ""),
        (925020000, 1000, "武陵道场入口", ""),
        (930000000, 5000, "毒雾森林", ""),
        (930000010, 1000, "森林入口", ""),
    ),
    "activity": (
        (109080000, 0, "椰子比赛", "打椰子"),
        (109040001, 0, "向高地<第1阶段>", "高地跳跳"),
        (109030001, 0, "上楼~上楼~<第1阶段>", "上楼"),
        (109060000, 0, "雪球赛", "滚雪球"),
        (109010000, 0, "寻找宝物", "寻宝"),
        (105040316, 10, "沉睡森林（七层）", "森林跳跳"),
        (103000900, 10, "三号线一号地区B1", "地铁跳跳"),
        (280020000, 10, "火山心藏Ⅰ", "火山跳跳"),
        (101000100, 10, "忍苦树林（一层）", "忍苦跳跳"),
    ),
}

DESTINATIONS = tuple(
    Destination(name, map_id, price, category, page, index, alias or name)
    for page, (category, rows) in enumerate(_MENUS.items())
    for index, (map_id, price, name, alias) in enumerate(rows)
)


def destination_for(map_id: int) -> Destination | None:
    """同图取最低菜单价：神殿入口走城镇，不选品克缤 BOSS。"""
    return min((d for d in DESTINATIONS if d.map_id == map_id), key=lambda d: d.price, default=None)


def _unavailable(reason: str) -> JsonObject:
    return {"status": "unavailable", "reason": reason, "candidates": []}


def teleport_plan(to: int, route: Callable[[int, int], JsonObject] | None = None) -> JsonObject:
    """直达只查目录。其他目标仅用 NativeObserver.route，副本入口不作导航中转。"""
    matches: list[tuple[Destination, list[JsonValue]]] = []
    direct = destination_for(to)
    if direct is not None:
        matches.append((direct, []))
    elif route is None:
        return _unavailable("native_route_unavailable")
    else:
        reason = "no_route"
        for point in DESTINATIONS:
            if point.category not in ("leveling", "town"):
                continue
            try:
                report = route(point.map_id, to)
            except ClientError as error:
                return _unavailable(error.code)
            if (
                report.get("start") != point.map_id
                or report.get("goal") != to
                or report.get("source") != "native_world_map"
            ):
                return _unavailable("invalid_native_route")
            if report.get("status") != "ok":
                error_code = report.get("error")
                if error_code == "target_map_unknown":
                    return _unavailable(error_code)
                if error_code in ("source_map_unknown", "route_too_long"):
                    reason = str(error_code)
                elif error_code != "no_route":
                    return _unavailable("invalid_native_route")
                continue
            legs = report.get("legs")
            if not isinstance(legs, list) or not legs:
                return _unavailable("invalid_native_route")
            current = point.map_id
            for leg in legs:
                if not isinstance(leg, dict) or leg.get("from") != current:
                    return _unavailable("invalid_native_route")
                target, portal = leg.get("to"), leg.get("portal")
                if not isinstance(target, int) or not isinstance(portal, str):
                    return _unavailable("invalid_native_route")
                current = target
            if current != to:
                return _unavailable("invalid_native_route")
            matches.append((point, legs))
        if not matches:
            return _unavailable(reason)

    matches.sort(key=lambda match: (len(match[1]), match[0].price, match[0].map_id))
    return {
        "status": "ok",
        "candidates": [
            {
                "destination": point.name,
                "map_id": point.map_id,
                "price": point.price,
                "category": point.category,
                "source": point.source,
                "hops": len(legs),
                "remaining": legs,
            }
            for point, legs in matches
        ],
    }
