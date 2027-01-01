"""从同一份已核实的原生桥快照提取公开的队伍与场景读数。"""

from .backend import Backend
from .bridge import BridgeCharacter, BridgeMonster, BridgeSnapshot
from .catalog import Catalog
from .errors import ClientError, JsonObject
from .quick_party import party_roster, player_details, visible_players


Monster = tuple[int | None, str | None]


def _live_monsters(rows: list[BridgeMonster]) -> tuple[dict[int, Monster], bool]:
    observed: dict[int, Monster | None] = {}
    complete = True
    for row in rows:
        if not isinstance(row, dict):
            complete = False
            continue
        oid = row.get("object_id")
        if type(oid) is not int or oid <= 0:
            complete = False
            continue
        monster = None
        active, hp = row.get("active"), row.get("hp_percent")
        if type(active) is not bool or (hp is not None and type(hp) is not int):
            complete = False
        elif active and (hp is None or hp > 0):
            template, name = row.get("template_id"), row.get("name")
            if type(template) is not int or template <= 0:
                template = None
                complete = False
            monster = (template, name if isinstance(name, str) and name.strip() else None)
        if oid in observed:
            # 同一实例的存活状态或身份冲突时，既不能计入物种，也不能认作战斗目标。
            complete = False
            if observed[oid] != monster:
                monster = None
        observed[oid] = monster
    return {oid: mob for oid, mob in observed.items() if mob is not None}, complete


def _fill_names(backend: Backend, items: list[JsonObject]) -> None:
    missing = [(item, item["id"]) for item in items if item["name"] is None and isinstance(item["id"], int)]
    if not missing:
        return
    try:
        catalog = Catalog(backend.root)
    except ClientError:
        return  # 静态资料不可用时保留原生模板号。
    for item, template in missing:
        try:
            item["name"] = catalog.monster_name(template) or None
        except ClientError:
            item["name"] = None


def monster_target(backend: Backend, state: BridgeSnapshot, object_id: int) -> JsonObject | None:
    rows = state.get("monsters")
    if not isinstance(rows, list) or type(object_id) is not int or object_id <= 0:
        return None
    live, _ = _live_monsters(rows)
    if object_id not in live:
        return None
    template, name = live[object_id]
    target: JsonObject = {"id": template, "name": name}
    _fill_names(backend, [target])
    return target


def scene_facts(backend: Backend, state: BridgeSnapshot, character: BridgeCharacter, sections: set[str]) -> JsonObject:
    result: JsonObject = {}
    if sections & {"party", "players"}:
        actor = character["id"]
        visible, complete = visible_players(state, actor)
        players = state.get("players")
        if "players" in sections and isinstance(players, list):
            # 原生远端角色池不含本人。丢失或重复的身份不能充当完整的同图列表。
            result["players"] = {"complete": complete and len(visible) == len(players), "items": list(visible.values())}
        if "party" in sections and (party := party_roster(character)) and party["status"] != "unknown":
            leader = party.get("leader_id")
            visible[actor] = player_details(character.get("name"), character.get("level"))
            result["party"] = {
                "role": "none" if party["status"] == "none" else "leader" if actor == leader else "member",
                "members": [
                    {**visible.get(cid, player_details(None, None)), "leader": cid == leader, "self": cid == actor}
                    for cid in party.get("member_ids", [])
                ],
            }
    rows = state.get("monsters")
    if "monsters" in sections and isinstance(rows, list):
        live, complete = _live_monsters(rows)
        # 未知模板逐只保留，即使同名也没有证据说明是同一种怪物。
        groups: dict[tuple[int | None, int | None], tuple[str | None, int]] = {}
        for oid, (template, name) in live.items():
            key = (template, None if template is not None else oid)
            previous, count = groups.get(key, (None, 0))
            groups[key] = (previous or name, count + 1)
        items: list[JsonObject] = [
            {"id": template, "name": name, "count": count} for (template, _), (name, count) in groups.items()
        ]
        _fill_names(backend, items)
        result["monsters"] = {"complete": complete and state.get("monsters_complete") is True, "items": items}
    return result
