"""投影普通商店收购、角色配置和原版物品事实。是否换装、买卖由 Lua 决定。"""

from dataclasses import dataclass, field
import json
from pathlib import Path
import re
from typing import cast

from tools.shop_selection import Shop

from .backend import Backend
from .catalog import _EQUIPMENT_REQUIREMENTS, _EQUIPMENT_STATS, _equipment_projection, _properties
from .errors import ClientError, JsonObject
from .img_resources import ImgDirectory
from .quick_mailbox import bot_mailbox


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


@dataclass
class Commerce:
    max_count: int = 2_000
    max_proceeds: int = 100_000
    item_ids: frozenset[int] = frozenset()
    equipment_max_cost: int = 0
    legacy_purchase_off: bool = False
    equipment_mesos_reserve: int = 0
    equipment: dict[tuple[int, int], set[int]] = field(default_factory=dict)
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


def _settings(bot: Path, shops: list[Shop]) -> Commerce:
    try:
        raw = json.loads((bot / "supply_host.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return Commerce()
    if not isinstance(raw, dict) or raw.keys() - {
        "max_count",
        "max_cost",
        "safe_towns",
        "cleanup",
        "equipment_enabled",
        "equipment_max_cost",
        "equipment_mesos_reserve",
        "equipment_shops",
    }:
        raise ValueError("无法识别补给策略")
    cleanup = raw.get("cleanup", {})
    if not isinstance(cleanup, dict) or cleanup.keys() - {"item_ids", "max_count", "max_proceeds"}:
        raise ValueError("无法识别清包策略")
    ids = cleanup.get("item_ids", [])
    enabled = raw.get("equipment_enabled", True)
    grants = raw.get("equipment_shops", [])
    if (
        not isinstance(ids, list)
        or any(type(i) is not int or i // 1_000_000 not in (1, 2, 3, 4) for i in ids)
        or type(enabled) is not bool
        or not isinstance(grants, list)
        or (raw.get("equipment_enabled") is True and not grants)
    ):
        raise ValueError("清包或购装范围无效")
    commerce = Commerce(
        max_count=cleanup.get("max_count", Commerce.max_count),
        max_proceeds=cleanup.get("max_proceeds", Commerce.max_proceeds),
        item_ids=frozenset(ids),
        equipment_max_cost=raw.get("equipment_max_cost", 0),
        legacy_purchase_off=not enabled,
        equipment_mesos_reserve=raw.get("equipment_mesos_reserve", 0),
    )
    for value, minimum in (
        (commerce.max_count, 1),
        (commerce.max_proceeds, 1),
        (commerce.equipment_max_cost, 0),
        (commerce.equipment_mesos_reserve, 0),
        (raw.get("max_cost", 0), 0),
        (raw.get("max_count", 1), 1),
    ):
        if type(value) is not int or not minimum <= value <= 0x7FFFFFFFFFFFFFFF:
            raise ValueError("清包或购装预算无效")
    if commerce.max_proceeds > 0xFFFFFFFF:
        raise ValueError("清包金币上限无效")
    # shops_at 已将同图同 NPC 多入口标为 unknown，调用方只传入可确认的安全普通商店。
    offered = {(shop.map_id, shop.npc_id): shop.items for shop in shops}
    for grant in grants:
        if not isinstance(grant, dict) or type(grant.get("map_id")) is not int or type(grant.get("npc_id")) is not int:
            raise ValueError("装备商店授权无效")
        key = grant["map_id"], grant["npc_id"]
        items = grant.get("items")
        if (
            not isinstance(items, list)
            or not items
            or any(type(i) is not int or i // 1_000_000 != 1 for i in items)
            or len(set(items)) != len(items)
            or not set(items).issubset(offered.get(key) or ())
        ):
            raise ValueError("授权装备未在唯一普通商店核实")
        # 目录只投影可交易范围；是否购买由每拍的托管设置决定。
        commerce.equipment.setdefault(key, set()).update(items)
    return commerce


def settings(backend: Backend, shops: list[Shop]) -> Commerce:
    bot = bot_mailbox(backend).parent
    try:
        commerce = _settings(bot, shops)
    except (OSError, ValueError):
        commerce = Commerce(blocked="commerce_config_invalid")
    try:
        _legacy(bot, commerce)
    except (OSError, ValueError):
        commerce.blocked = "legacy_commerce_invalid"
    if commerce.blocked:
        commerce.equipment.clear()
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
    branches = {203: {"info", "spec"}, 204: {"info"}, 210: {"info", "mob"}, 301: {"info", "effect", "effect2"}}
    stats = set(_EQUIPMENT_STATS.values())
    fields = {
        203: set(),
        204: stats | {"success", "cursed"},
        210: {"type"},
        301: {"recoveryHP", "recoveryMP", "reqLevel"},
    }
    known = fields[group].union(FLAGS, {"slotMax", "price"})
    by_flags: dict[int, list[int]] = {}
    names = ("02030007",) if group == 203 else image.child_names(())
    for name in names:
        if len(name) != 8 or not name.isdecimal():
            continue
        item_id = int(name)
        if item_id // 10000 != group or (allowed and item_id not in allowed):
            continue
        # req、脚本、额外效果等都不能仅凭编号或成功率归入普通道具。
        if set(image.child_names((name,))) - branches[group]:
            continue
        node, _ = image.read_tree((name, "info"), canvases="none")
        if node is None or node.tag != "imgdir":
            continue
        info = _properties(node)
        if any(
            child.attrib["name"] not in ("icon", "iconRaw") and (child.attrib["name"] not in known or child.tag != "long")
            for child in node
        ):
            continue
        if group == 204:
            success = info.get("success")
            if type(success) is not int or not 1 <= success <= 100 or not stats.intersection(info):
                continue
        elif group == 203:
            spec, _ = image.read_tree((name, "spec"), canvases="none")
            if not info or spec is None or len(spec) != 1 or _properties(spec) != {"moveTo": 211041500}:
                continue
        elif group == 210:
            if info.get("type") != 1 or not image.child_names((name, "mob")):
                continue
        elif info.get("slotMax") != 1 or not (info.get("recoveryHP") or info.get("recoveryMP")):
            continue
        by_flags.setdefault(_flags(info), []).append(item_id)
    return [f"plain\t{flags}\t" + "\t".join(map(str, members)) for flags, members in sorted(by_flags.items())]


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
        commerce.blocked or ("legacy_purchase_off" if commerce.legacy_purchase_off else "ok"),
        commerce.max_count,
        commerce.max_proceeds,
        commerce.equipment_max_cost,
        commerce.equipment_mesos_reserve,
        len(commerce.reserved),
        len(rows),
        *sorted(commerce.item_ids),
    )
    return "\n".join(["\t".join(map(str, header)), *sorted(commerce.reserved), *rows]) + "\n"
