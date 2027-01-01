"""导演与工作台共用的角色读数：按需采样，不返回原生操作引用和诊断信息。"""

from .backend import Backend
from .bot_management import bot_root
from .bot_package import agent_executor_kind
from .bridge import BridgeSnapshot, script_by_id
from .catalog import Catalog
from .client_views import manager_heartbeat
from .errors import ClientError, JsonObject, JsonValue
from .observations import NativeObserver
from .quest_supervisor import QuestSupervisor, SupervisorError
from .quick_mailbox import command_receiver, quick_observe
from .scene_facts import monster_target, scene_facts


FACT_SECTIONS = (
    "location",
    "appearance",
    "stats",
    "skills",
    "equipment",
    "inventory",
    "party",
    "quests",
    "players",
    "monsters",
    "activity",
)
_BASE = ("strength", "dexterity", "intelligence", "luck", "max_hp", "max_mp")
_STATS = (*_BASE, "level", "job", "hp", "mp", "ability_points", "skill_points", "experience")
_RESOURCE = ("mpCon", "hpCon", "damage", "mad", "attackCount", "mobCount", "bulletCount", "bulletConsume", "range", "x")
_BONUSES = (
    *_BASE,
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
_PARTS = {
    -1: "帽子",
    -2: "脸饰",
    -3: "眼饰",
    -4: "耳环",
    -5: "上衣或套服",
    -6: "裤子",
    -7: "鞋子",
    -8: "手套",
    -9: "披风",
    -10: "盾牌",
    -11: "武器",
}
_CASH_SLOTS = {str(-slot): slot for slot in _PARTS}


def _skills(report: JsonObject) -> JsonObject | None:
    records = report.get("skills")
    if not isinstance(records, dict):
        return None
    complete = report.get("skills_complete") is True
    items: list[JsonValue] = []
    for key, skill in records.items():
        if not key.isdecimal() or not isinstance(skill, dict) or type(skill.get("level")) is not int:
            complete = False
            continue
        # The client can also publish zero-level placeholder records. Only report learned skills.
        if skill["level"] <= 0:
            continue
        item: JsonObject = {
            "id": int(key),
            "name": skill.get("name") or None,
            "level": skill["level"],
            "master_level": skill.get("master_level"),
        }
        resource = skill.get("resource")
        if isinstance(resource, dict):
            values = {key: resource[key] for key in _RESOURCE if type(resource.get(key)) is int}
            if values:
                item["resource"] = values
        items.append(item)
    return {"complete": complete, "items": items}


def _visible_slots(report: JsonObject) -> dict[int, int] | None:
    equipped, cash = report.get("equipped"), report.get("cash_body")
    if report.get("native_values_valid") is not True or not isinstance(equipped, list) or not isinstance(cash, dict):
        return None
    visible: dict[int, int] = {}
    for row in equipped:
        if not isinstance(row, dict):
            return None
        slot, identifier = row.get("slot"), row.get("item_id")
        if type(slot) is not int or type(identifier) is not int or identifier <= 0:
            return None
        if slot in _PARTS:
            visible[slot] = identifier
    for part, identifier in cash.items():
        if part not in _CASH_SLOTS or type(identifier) is not int or identifier <= 0:
            return None  # 无法确认覆盖关系，不能露出下层普通装备。
        visible[_CASH_SLOTS[part]] = identifier
    if visible.get(-5, 0) // 10000 == 105:  # 套服遮住裤子。
        visible.pop(-6, None)
    return visible


def _possessions(backend: Backend, report: JsonObject, sections: set[str]) -> JsonObject:
    # 原生检测到换角会清空两张表，但可能仍有之前的容量；不能单独交付这些容量。
    if not report.get("native_values_valid") and not report.get("items") and not report.get("equipped"):
        return {}
    try:
        catalog = Catalog(backend.root)
    except ClientError:
        catalog = None  # 缺少静态资料不影响原生物品号和数量。
    names: dict[int, str | None] = {}

    def item_name(identifier: int) -> str | None:
        if identifier not in names:
            try:
                names[identifier] = catalog.item_name(identifier) if catalog else None
            except ClientError:
                names[identifier] = None
        return names[identifier]

    result: JsonObject = {}
    if "appearance" in sections and (visible := _visible_slots(report)) is not None:
        result["appearance"] = {
            "complete": True,
            "items": [
                {"id": identifier, "name": item_name(identifier), "slot": slot, "part": _PARTS[slot]}
                for slot, identifier in sorted(visible.items(), reverse=True)
            ],
        }
    for section, key in (("equipment", "equipped"), ("inventory", "items")):
        rows = report.get(key)
        if section not in sections or not isinstance(rows, list):
            continue
        complete = report.get("native_values_valid") is True
        items: list[JsonValue] = []
        for row in rows:
            if not isinstance(row, dict):
                complete = False
                continue
            identifier, slot = row.get("item_id"), row.get("slot")
            if type(identifier) is not int or type(slot) is not int or slot == 0 or (slot < 0) != (key == "equipped"):
                complete = False
                continue
            item: JsonObject = {"id": identifier, "name": item_name(identifier), "slot": slot}
            if key == "equipped":
                item["part"] = _PARTS.get(slot)
            else:
                item.update(inventory_type=row.get("inventory_type"), quantity=row.get("quantity"))
            equipment = row.get("equipment")
            if isinstance(equipment, dict):
                attributes = {field: equipment[field] for field in _BONUSES if equipment.get(field)}
                for field in ("remaining_upgrade_slots", "upgrade_count", "attack_speed"):
                    if equipment.get(field) is not None:
                        attributes[field] = equipment[field]
                if attributes:
                    item["attributes"] = attributes
            items.append(item)
        data: JsonObject = {"complete": complete, "items": items}
        if section == "inventory":
            capacities = report.get("capacities")
            data["capacities"] = capacities
            if not isinstance(capacities, dict) or not all(str(i) in capacities for i in range(1, 6)):
                data["complete"] = False
        result[section] = data
    return result


def scene_activity(heartbeat: JsonObject, state: BridgeSnapshot, character_id: int) -> JsonObject | None:
    coordination = heartbeat.get("coordination")
    activity = heartbeat.get("activity")
    if (
        not isinstance(coordination, dict)
        or coordination.get("character_id") != character_id
        or heartbeat.get("map_id") != state["map_id"]
        or heartbeat.get("scene_generation") != state["scene_generation"]
        or not isinstance(activity, dict)
    ):
        return None
    dead = state.get("dead")
    if dead is not None and dead != (activity.get("kind") == "dead"):
        return None
    return activity


def _activity(backend: Backend, state: BridgeSnapshot, character_id: int) -> JsonObject | None:
    # 已结束的主控可能仍有收件权，但不能用它的最后一拍推断当前在做什么。
    receiver = command_receiver(state, character_id)
    if not receiver or receiver["status"] != "running":
        return None
    try:
        heartbeat = manager_heartbeat(bot_root(backend.root), receiver["id"])
    except (ClientError, OSError, ValueError):
        return None  # 心跳不可用不影响独立的角色和场景观察。
    activity = scene_activity(heartbeat, state, character_id)
    if activity is None:
        return None
    kind, phase = activity.get("kind"), activity.get("phase")
    if kind not in (
        "idle",
        "move",
        "follow",
        "hunt",
        "combat",
        "maintenance",
        "kpq",
        "lpq",
        "dead",
        "busy",
    ) or phase not in (
        "idle",
        "starting",
        "active",
        "travel",
        "fight",
        "wait",
        "paused",
        "blocked",
    ):
        return None
    result: JsonObject = {"kind": kind, "phase": phase}
    if phase == "fight":
        # 主控心跳按秒更新，上一拍接战的执行体可能已退出或被替换。
        session = activity.get("combat_session_id")
        executor = script_by_id(state, session) if isinstance(session, str) else None
        target = activity.get("target_id")
        if (
            kind not in ("move", "hunt", "combat")
            or not executor
            or executor["status"] != "running"
            or agent_executor_kind(executor) != "combat"
            or type(target) is not int
            or target <= 0
        ):
            return None
        monster = monster_target(backend, state, target)
        if monster:
            result["target"] = monster
    return result


def inspect_chat(backend: Backend, sections: set[str]) -> JsonObject:
    before, player = quick_observe(backend)
    if not player.get("name"):
        raise ClientError("chat_character_unavailable", "当前无法确认角色名。")
    observer = NativeObserver(backend.root, backend.name, backend.instance)
    result: JsonObject = dict.fromkeys(sections)
    result.update(character_id=player["id"], name=player["name"])
    reports: dict[str, JsonObject] = {}
    # inventory 没有角色号，必须由同一原生实例和场景的前后角色快照夹住。
    for domain, needed in (
        ("stage", {"location"}),
        ("character", {"stats", "skills"}),
        ("inventory", {"appearance", "inventory", "equipment", "quests"}),
        ("quests", {"quests"}),
    ):
        if sections.isdisjoint(needed):
            continue
        try:
            report = observer.observe(domain, timeout=1)
        except ClientError:
            continue  # 对应域保留 null；其他域仍可独立读取。
        reports[domain] = report
    after, current = quick_observe(backend, original=before)
    if (
        current.get("name") != player["name"]
        or type(after["map_id"]) is not int
        or after["map_id"] < 0
        or after["scene_generation"] <= 0
        or after["scene_generation"] != before["scene_generation"]
        or after["map_id"] != before["map_id"]
        or any(
            sample["instance_id"] != before["instance_id"] or sample["scene_generation"] != before["scene_generation"]
            for sample in reports.values()
        )
        or ("character" in reports and reports["character"].get("character_id") != player["id"])
    ):
        raise ClientError("chat_character_changed", "查询期间角色或场景已变化。")
    if not sections.isdisjoint(("party", "players", "monsters", "activity")):
        # 仅用于 Web 把本批场景绑定到收件心跳；不进入模型或 MCP 的事实字段。
        result.update(map_id=after["map_id"], scene_generation=after["scene_generation"])
        if "activity" in sections:
            result["activity"] = _activity(backend, after, current["id"])
        if "party" in sections and isinstance(party := current.get("party"), dict):
            result.update(party_id=party.get("id"), party_generation=party.get("generation"))
        result.update(scene_facts(backend, after, current, sections))
    if "stage" in reports:
        stage = reports["stage"]
        actor = stage.get("character")
        map_id = after["map_id"]
        if (
            stage.get("stage") != "IN_GAME"
            or not isinstance(actor, dict)
            or actor.get("id") != player["id"]
            or actor.get("name") != player["name"]
        ):
            raise ClientError("chat_character_changed", "无法确认当前角色和地图。")
        try:
            name = Catalog(backend.root).map_name(map_id)
        except ClientError:
            name = None  # 无静态名称时仍可报告原生地图编号。
        result["location"] = {"map_id": map_id, "map_name": name, "channel": stage.get("channel")}
    character = reports.get("character", {})
    if "stats" in sections:
        stats = {key: current.get(key) for key in _STATS}
        stats["mesos"] = character.get("mesos") if character.get("mesos_checksum_valid") is True else None
        result["stats"] = stats
    if "skills" in sections:
        result["skills"] = _skills(character)
    if "inventory" in reports and not sections.isdisjoint(("inventory", "appearance", "equipment")):
        result.update(_possessions(backend, reports["inventory"], sections))
    if "quests" in reports:
        try:
            result["quests"] = QuestSupervisor(backend.root, read_only=True).list_from_snapshot(
                reports["quests"],
                reports.get("inventory"),
                current,
            )
        except (ClientError, SupervisorError):
            result["quests"] = None  # 任务资料缺失或记录损坏，不把错误原文交给模型。
    return result
