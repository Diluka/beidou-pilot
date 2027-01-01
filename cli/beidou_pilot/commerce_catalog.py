"""投影普通商店收购、交易保护和原版物品事实。是否换装、买卖由 Lua 决定。"""

from dataclasses import dataclass, field
import json
from pathlib import Path
import re
import stat
from typing import cast

from tools.shop_selection import Shop

from .backend import Backend
from .catalog import _EQUIPMENT_REQUIREMENTS, _EQUIPMENT_STATS, _equipment_projection, _properties
from .errors import ClientError, JsonObject
from .img_resources import ImgDirectory
from .quick_mailbox import bot_mailbox
from .recharge_quote import unit_price_ticks


# 位序与 lib.agent.commerce_catalog 一致。仅传非零标志，不能把缺失的 info 当作全零。
FLAGS = (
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
    "mcType",
    "pquest",
)
RECOVERY = ("hp", "mp", "hpR", "mpR", "moveTo")
# 原版 203 组还包括牛奶、请帖和回退卷，部分物品与通用回城卷共享目的地。
RETURN_SCROLL_TARGETS = {
    2030000: 999999999,
    2030001: 104000000,
    2030002: 101000000,
    2030003: 102000000,
    2030004: 100000000,
    2030005: 103000000,
    2030006: 105040300,
    2030007: 211041500,
    2030019: 120000000,
    2030020: 600000000,
}
BUFFS = set(
    (
        "time pad pdd mad mdd acc eva speed jump booster mhpR mhpRRate mmpR mmpRRate padRate madRate pddRate "
        "mddRate accRate evaRate speedRate jumpRate BFSkill berserk mesoupbyitem expinc itemupbyitem dojangshield barrier"
    ).split()
)
SPECIAL = set(
    (
        "consumeOnPickup onlyPickup party prob repeatEffect thaw curse darkness poison seal weakness cp nuffSkill "
        "eventPoint eventRate"
    ).split()
)


GUN_JOBS = (0, 500, 520, 521, 522)
# (地图、NPC、普通商店) → (启动时可能走此路线的职业、入门武器、单件上限)。
STARTER_WEAPONS = {
    # 1.12 魔法密林武器店，妖精佛罗拉的木制短杖（普通金币价，非点券、非组合）。
    (101000001, 1031000, 1031000): ((0, 200, 210, 211, 212, 220, 221, 222, 230, 231, 232), 1372005, 2000),
    (104000003, 1001000, 1001000): ((0, 400, 420, 421, 422), 1332007, 1000),
    (120000200, 1091000, 1091000): (GUN_JOBS, 1492000, 3000),
}


@dataclass
class Commerce:
    max_count: int = 10_000
    max_proceeds: int = 1_000_000
    item_ids: frozenset[int] = frozenset()
    equipment_max_cost: int = 0
    equipment_mesos_reserve: int = 0
    equipment: dict[tuple[int, int], set[int]] = field(default_factory=dict)
    starter_weapon: bool = False
    reserved: set[str] = field(default_factory=set)
    blocked: str | None = None


def _records(directory: Path) -> list[Path]:
    # glob 会略过权限错误；读不到交易记录不能按没有记录处理。
    try:
        return [path for path in directory.iterdir() if path.suffix == ".json"]
    except FileNotFoundError:
        return []


def _legacy(bot: Path, commerce: Commerce) -> None:
    sales, purchases = bot / "equipment-sales", bot / "equipment-purchases"
    try:
        (bot / "cleanup-pending.json").stat()
    except FileNotFoundError:
        pass
    else:
        commerce.blocked = "legacy_cleanup_pending"
    if _records(sales / "pending") or _records(sales / "unknown"):
        commerce.blocked = "legacy_equipment_sale_pending"
    for proof in _records(sales / "ready") + _records(sales / "done"):
        record = json.loads(proof.read_text(encoding="utf-8"))
        fingerprint = record.get("content_signature") if isinstance(record, dict) else None
        if not isinstance(fingerprint, str) or not re.fullmatch(r"[0-9a-f]{32}", fingerprint):
            raise ValueError("旧版装备证明缺少有效指纹")
        commerce.reserved.add(fingerprint)
    if _records(purchases / "pending") or _records(purchases / "unknown"):
        commerce.blocked = "legacy_equipment_purchase_pending"
    for purchase in _records(purchases / "done"):
        record = json.loads(purchase.read_text(encoding="utf-8"))
        if not isinstance(record, dict) or record.get("status") != "resident_equipped":
            commerce.blocked = "legacy_equipment_purchase_pending"
            break


def _trade_guard(bot: Path, shops: list[Shop]) -> Commerce | None:
    # 迁移只留下收窄的清包范围和已生效的购装额度、商店商品。缺字段不能回落到宽松默认值。
    path = bot / "trade-guard.state"
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(mode):
        raise ValueError("交易保护状态不是普通文件")
    raw = json.loads(path.read_text(encoding="utf-8"))
    fields = {"version", "sale_count", "sale_mesos", "sale_ids", "buy_mesos", "keep_mesos", "offers"}
    if not isinstance(raw, dict) or raw.keys() != fields:
        raise ValueError("交易保护状态不完整")
    for key, minimum, maximum in (
        ("version", 1, 1),
        # v1 是已迁移的旧授权，不能随新角色默认额度扩展其有效范围。
        ("sale_count", 1, 2_000),
        ("sale_mesos", 1, 100_000),
        ("buy_mesos", 0, 0x7FFFFFFFFFFFFFFF),
        ("keep_mesos", 0, 0x7FFFFFFFFFFFFFFF),
    ):
        if type(raw[key]) is not int or not minimum <= raw[key] <= maximum:
            raise ValueError("交易保护版本或额度无效")
    ids, offers = raw["sale_ids"], raw["offers"]
    if (
        not isinstance(ids, list)
        or any(type(i) is not int or not 1_000_000 <= i < 5_000_000 for i in ids)
        or not isinstance(offers, list)
        or bool(offers) != bool(raw["buy_mesos"])
        or (not offers and raw["keep_mesos"])
    ):
        raise ValueError("清包或购装范围无效")
    commerce = Commerce(
        max_count=raw["sale_count"],
        max_proceeds=raw["sale_mesos"],
        item_ids=frozenset(ids),
        equipment_max_cost=raw["buy_mesos"],
        equipment_mesos_reserve=raw["keep_mesos"],
    )
    # shops_at 已将同图同 NPC 多入口标为 unknown，调用方只传入可确认的安全普通商店。
    offered = {(shop.map_id, shop.npc_id): shop.items for shop in shops}
    for offer in offers:
        if not isinstance(offer, list) or len(offer) != 3 or any(type(value) is not int for value in offer):
            raise ValueError("装备商品记录无效")
        map_id, npc_id, item = offer
        key = map_id, npc_id
        if item // 1_000_000 != 1 or item not in (offered.get(key) or ()):
            raise ValueError("授权装备未在唯一普通商店核实")
        commerce.equipment.setdefault(key, set()).add(item)
    return commerce


def settings(backend: Backend, shops: list[Shop], *, job: int | None) -> Commerce:
    bot = bot_mailbox(backend).parent
    try:
        guard = _trade_guard(bot, shops)
    except (OSError, ValueError):
        guard = Commerce(blocked="trade_guard_invalid")
    commerce = guard or Commerce()
    try:
        _legacy(bot, commerce)
    except (OSError, ValueError):
        commerce.blocked = "legacy_commerce_invalid"
    if commerce.blocked:
        commerce.equipment.clear()
    elif guard is None:
        # 初心者可能有多个候选；实际路线、可穿性和每件的现场报价由 Lua 核对。
        for shop in shops:
            offer = STARTER_WEAPONS.get((shop.map_id, shop.npc_id, shop.shop_id))
            if offer is None:
                continue
            jobs, item, limit = offer
            if job in jobs and item in (shop.items or ()):
                commerce.starter_weapon = True
                commerce.equipment_max_cost = max(commerce.equipment_max_cost, limit)
                commerce.equipment[(shop.map_id, shop.npc_id)] = {item}
    return commerce


def _flags(info: JsonObject) -> int:
    return sum(1 << i for i, key in enumerate(FLAGS) if info.get(key, 0) != 0)


def consumable(item_id: int, info: JsonObject, spec: JsonObject) -> str:
    fields = [str(item_id), str(_flags(info))]
    for key in RECOVERY:
        if key in spec:
            value = spec[key]
            if type(value) is not int or not -2147483648 <= value <= 2147483647:
                return "\t".join(fields[:2])  # 异常输入不写入 TSV；无法判断效果时不提供 spec。
            fields.append(f"{key}={value}")
    if (
        "time" in spec
        and len(spec) > 1
        and spec.keys() <= {"time", "pad", "mad", "pdd", "mdd", "acc", "eva"}
        and all(type(value) is int and value > 0 for value in spec.values())
    ):
        fields.append("stat=1")
    elif spec.keys() & BUFFS:
        fields.append("buff=1")
    if spec.keys() & SPECIAL:
        fields.append("special=1")
    if spec.keys() - BUFFS - SPECIAL - set(RECOVERY):
        fields.append("other=1")
    return "\t".join(fields)


def plain_items(image: ImgDirectory, group: int, allowed: frozenset[int]) -> list[str]:
    """只投影能核实用途的常规道具。按标志合并行，不把它们加入补货货单。"""
    branches = {
        203: {"info", "spec"},
        204: {"info"},
        206: {"info", "bullet", "hit"},
        207: {"info", "bullet"},
        210: {"info", "mob"},
        233: {"info", "bullet"},
        301: {"info", "effect", "effect2"},
    }
    stats = set(_EQUIPMENT_STATS.values())
    fields = {
        203: set(),
        204: stats | {"success", "cursed"},
        206: {"incPAD", "reqLevel"},
        207: {"incPAD", "reqLevel", "unitPrice"},
        210: {"type"},
        233: {"incPAD", "reqLevel", "unitPrice"},
        301: {"recoveryHP", "recoveryMP", "reqLevel"},
    }
    kind = {206: "arrow", 207: "ammo", 233: "ammo"}.get(group, "plain")
    known = fields[group].union(FLAGS, {"slotMax", "price"})
    by_flags: dict[int, list[int]] = {}
    ammo = []
    names = (f"{i:08d}" for i in RETURN_SCROLL_TARGETS) if group == 203 else image.child_names(())
    for name in names:
        if len(name) != 8 or not name.isdecimal():
            continue
        item_id = int(name)
        if item_id // 10000 != group or (allowed and item_id not in allowed):
            continue
        # req、脚本、额外效果等都不能仅凭编号或成功率归入普通道具。
        parts = set(image.child_names((name,)))
        if parts - branches[group]:
            continue
        node, _ = image.read_tree((name, "info"), canvases="none")
        if node is None or node.tag != "imgdir":
            continue
        info = _properties(node)
        if any(
            key not in known or child.tag != ("double" if key == "unitPrice" else "long")
            for child in node
            if (key := child.attrib["name"]) not in ("icon", "iconRaw")
        ):
            continue
        if kind in ("arrow", "ammo"):
            # 整组收购按基础价和剩余枚数结算，客户端显示价不一定等于实际到账。
            if "bullet" not in parts or info.get("slotMax", 0) <= 0 or info.get("reqLevel", 0) < 0:
                continue
            if kind == "ammo":
                price, unit = info.get("price"), info.get("unitPrice")
                if type(price) is not int or not 0 <= price <= 0x7FFFFFFF:
                    continue
                if unit is None and _flags(info):
                    unit = 0  # 仅保留原版受限物（如初学者镖）的标记，不使其成为出售候选。
                if type(unit) not in (int, float) or not 0 <= unit <= 0x7FFFFFFF:
                    continue
                ammo.append(f"ammo\t{_flags(info)}\t{item_id}\t{price}\t{unit_price_ticks(unit)}")
                continue
            if info.get("price", -1) < 0 and not _flags(info):
                continue
            if kind == "arrow" and item_id // 1000 not in (2060, 2061):
                continue
        elif group == 204:
            success = info.get("success")
            if type(success) is not int or not 1 <= success <= 100 or not stats.intersection(info):
                continue
        elif group == 203:
            spec, _ = image.read_tree((name, "spec"), canvases="none")
            if (
                info.get("price", -1) < 0
                or spec is None
                or len(spec) != 1
                or spec[0].tag != "long"
                or _properties(spec) != {"moveTo": RETURN_SCROLL_TARGETS[item_id]}
            ):
                continue
        elif group == 210:
            if info.get("type") != 1 or not image.child_names((name, "mob")):
                continue
        elif info.get("slotMax") != 1 or not (info.get("recoveryHP") or info.get("recoveryMP")):
            continue
        by_flags.setdefault(_flags(info), []).append(item_id)
    if kind == "ammo":
        return ammo
    return [f"{kind}\t{flags}\t" + "\t".join(map(str, members)) for flags, members in sorted(by_flags.items())]


def _gear(game_data: Path, item_id: int) -> str | None:
    sources = list((game_data / "Character").glob(f"*/{item_id:08d}.img"))
    if len(sources) != 1:
        return None
    node, _ = ImgDirectory(sources[0], single_file=True).read_tree(("info",), canvases="none")
    info = _properties(node)
    if not info:
        return None
    fields = [str(item_id), str(_flags(info))]
    gear = _equipment_projection(item_id, info, True)
    if gear and gear["facts_complete"]:
        req = cast(JsonObject, gear["requirements"])
        stats = cast(JsonObject, gear["stats"])
        numbers = cast(
            list[int],
            [
                gear["destination_slot"],
                gear["remaining_upgrade_slots"],
                gear["attack_speed"] or 0,
                *(req[k] for k in _EQUIPMENT_REQUIREMENTS),
                *(stats[k] for k in _EQUIPMENT_STATS),
            ],
        )
        if numbers[1] >= 0 and numbers[2] >= 0 and all(-2147483648 <= n <= 2147483647 for n in numbers):
            fields.extend(map(str, numbers))
            fields.append(str(gear["expiration"]))
            if gear["destination_slot"] == -11 and item_id != 1472063:  # 与原生武器投影一致，排除箭矢拳套。
                action, family = info.get("attack"), info.get("afterImage")
                if (
                    type(action) is int
                    and 0 < action <= 0xFFFFFFFF
                    and isinstance(family, str)
                    and re.fullmatch(r"[A-Za-z]{1,8}", family)
                ):
                    fields.extend((str(action), family))
    return "\t".join(fields)


def _etc(game_data: Path, ids: set[int], allowed: frozenset[int]) -> list[str]:
    # 只要允许收购，常见掉落在出发前即可识别。定向清单按编号读；任务组和新手指南不会请求出售。
    groups: dict[int, list[int]] = {} if allowed else {400: [], 401: [], 402: []}
    for item_id in sorted(allowed or ids):
        group = item_id // 10000
        if (allowed and 400 <= group <= 402) or (410 <= group < 500 and item_id != 4161001):
            groups.setdefault(group, []).append(item_id)
    by_flags: dict[int, list[int]] = {}
    for group, selected in groups.items():
        path = game_data / f"Item/Etc/{group:04d}.img"
        if not path.is_file():
            continue
        try:
            image = ImgDirectory(path, single_file=True)
            names = tuple(f"{item_id:08d}" for item_id in selected) if selected else image.child_names(())
            for name in names:
                if len(name) != 8 or not name.isdecimal() or int(name) // 10000 != group:
                    continue
                node, _ = image.read_tree((name, "info"), canvases="none")
                info = _properties(node)
                if node is not None and node.tag == "imgdir" and info:
                    by_flags.setdefault(_flags(info), []).append(int(name))
        except (ClientError, OSError, ValueError):
            continue  # 无法确认的物品不补零，该组不影响其他可读资料。
    return [f"etc\t{flags}\t" + "\t".join(map(str, members)) for flags, members in sorted(by_flags.items())]


def inventory(backend: Backend, commerce: Commerce, accepts: int) -> tuple[set[int], int | None]:
    """一次读取出售用资料，同时复用实际武器槽。仅授权购装时由商店清单直接提供编号。"""
    ids = {item for items in commerce.equipment.values() for item in items}
    if commerce.blocked:
        return set(), None
    args = []
    if accepts & 1:
        args.extend(("--type", "1"))
    if accepts & 4 and not commerce.item_ids:
        args.extend(("--type", "4"))
    if not args:
        return ids, None
    try:
        bag = backend.read("inventory", *args, "--equipped")
    except ClientError:
        return ids, None  # 未取得的背包资料不参与投影，仍可用已知的静态物品。
    weapon = None
    for key in ("items", "equipped"):
        items = bag.get(key)
        if not isinstance(items, list):
            continue
        for item in items:
            if not isinstance(item, dict) or type(item.get("item_id")) is not int:
                continue
            identifier = item["item_id"]
            if key == "equipped" and item.get("slot") == -11:
                weapon = identifier
            if identifier // 1_000_000 != 1 or accepts & 1:
                ids.add(identifier)
    return ids, weapon


def project(game_data: Path, commerce: Commerce, accepts: int, rows: list[str], ids: set[int]) -> str:
    """只解析需要的装备。常见 ETC 按相同标志分组，登录后新拾取也能判断。"""
    if commerce.blocked:
        rows = []
    else:
        for item_id in sorted(i for i in ids if i // 1_000_000 == 1):
            try:
                row = _gear(game_data, item_id)
            except (ClientError, OSError, ValueError):
                continue  # 损坏的单件装备按资料未知处理，不能中断补给。
            if row:
                rows.append(row)
        if accepts & 4:
            rows.extend(_etc(game_data, ids, commerce.item_ids))
    header = (
        commerce.blocked or ("starter_weapon" if commerce.starter_weapon else "ok"),
        commerce.max_count,
        commerce.max_proceeds,
        commerce.equipment_max_cost,
        commerce.equipment_mesos_reserve,
        len(commerce.reserved),
        len(rows),
        *sorted(commerce.item_ids),
    )
    return "\n".join(["\t".join(map(str, header)), *sorted(commerce.reserved), *rows]) + "\n"
