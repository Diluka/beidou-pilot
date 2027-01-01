"""工作台客户端操作：只接收结构化请求，不解释命令行或脚本。"""

from collections.abc import Callable
from typing import TypeVar

from .backend import Backend, ClientError, JsonObject
from .quick_actions import quick_bot, quick_quests
from .quick_combat import quick_combat
from .gacha_request import submit_gacha
from .quick_hunt import quick_hunt
from .quick_move import quick_idle, quick_move
from .quick_party import quick_party
from .quick_revive import quick_revive
from .quick_supply import quick_supply

T = TypeVar("T")


def execute(backend: Backend, request: JsonObject, progress: Callable[[JsonObject], None]) -> JsonObject:
    try:
        return _dispatch(backend, request, progress)
    except (OSError, UnicodeError) as error:
        raise ClientError("action_unknown", "读写客户端操作或回执失败，请核对当前状态，不要重复提交。") from error


def _dispatch(backend: Backend, request: JsonObject, progress: Callable[[JsonObject], None]) -> JsonObject:
    if not isinstance(request, dict):
        raise ClientError("usage", "操作请求必须是 JSON 对象。")

    def fields(*allowed: str) -> None:
        if request.keys() - {"action", *allowed}:
            raise ClientError("usage", "操作包含未知字段。")

    def required(key: str, expected: type[T]) -> T:
        value = request.get(key)
        if type(value) is not expected:
            raise ClientError("usage", f"缺少 {key} 或类型无效。")
        return value

    def optional(key: str, expected: type[T]) -> T | None:
        return required(key, expected) if key in request else None

    action = required("action", str)
    if action == "party":
        fields()
        return quick_party(backend, "list")
    party_action = action.removeprefix("party-")
    if action.startswith("party-") and party_action in ("invite", "leave", "disband"):
        if party_action == "invite":
            fields("sceneGeneration", "partyGeneration", "targetId")
            target = required("targetId", int)
            if not 0 < target < 2**31:
                raise ClientError("usage", "请选择其他同图玩家。")
        else:
            fields("sceneGeneration", "partyGeneration")
            target = 0
        scene = required("sceneGeneration", int)
        party = required("partyGeneration", int)
        if not (0 < scene < 2**53 and 0 < party < 2**53):
            raise ClientError("usage", "无法核对地图和队伍，请刷新后再试。")
        return quick_party(
            backend,
            party_action,
            scene_generation=scene,
            party_generation=party,
            target_id=target,
        )
    if action == "quests":
        fields()
        return quick_quests(backend)
    if action == "revive":
        fields()
        return quick_revive(backend)
    if action == "supply":
        fields()
        return quick_supply(backend)
    if action == "gacha":
        fields("count", "pool")
        count, pool = optional("count", int), optional("pool", int)
        return submit_gacha(backend, 1 if count is None else count, 1 if pool is None else pool, progress)
    if action == "idle":
        fields("ifRequestId")
        return quick_idle(backend, if_request_id=optional("ifRequestId", str))
    if action == "bot":
        fields("kind", "target", "ttl", "sessionId")
        kind = required("kind", str)
        if kind not in ("follow", "kpq", "lpq", "status"):
            raise ClientError("usage", "机器人指令不受支持。")
        return quick_bot(backend, kind, optional("target", str), required("ttl", int), required("sessionId", str))
    if action == "move":
        fields("kind", "target", "avoidDamage", "skillId", "proximityRange")
        return quick_move(
            backend,
            required("kind", str),
            required("target", str),
            progress=progress,
            avoid_damage=optional("avoidDamage", bool) or False,
            skill_id=optional("skillId", int),
            proximity_range=optional("proximityRange", int),
        )
    if action not in ("combat", "hunt"):
        raise ClientError("usage", "未知客户端操作。")
    if "mobIds" in request and "mapId" not in request:
        raise ClientError("invalid_mob_ids", "指定主攻怪物时必须提供地图编号。")
    if action == "combat" and "mapId" in request and "mobIds" not in request:
        raise ClientError("invalid_mob_ids", "区域战斗指定地图编号时必须同时指定主攻怪物。")
    hp_floor = request.get("hpFloor")
    if "hpFloor" in request and type(hp_floor) not in (int, float):
        raise ClientError("usage", "HP 下限须为数字。")
    common = ("mobIds", "mapId", "hpFloor", "skillId")
    if action == "hunt":
        fields(*common, "areaSkillId", "avoidDamage")
        return quick_hunt(
            backend,
            progress=progress,
            mob_ids=optional("mobIds", str),
            target_map_id=optional("mapId", int),
            skill_id=optional("skillId", int),
            area_skill_id=optional("areaSkillId", int),
            hp_floor=0.3 if hp_floor is None else hp_floor,
            avoid_damage=optional("avoidDamage", bool) is not False,
        )
    fields(*common, "mode", "halfWidth", "halfHeight", "objectIds", "proximityRange")
    return quick_combat(
        backend,
        progress=progress,
        mode=required("mode", str),
        half_width=required("halfWidth", int),
        half_height=required("halfHeight", int),
        object_ids=optional("objectIds", str),
        mob_ids=optional("mobIds", str),
        target_map_id=optional("mapId", int),
        skill_id=optional("skillId", int),
        proximity_range=optional("proximityRange", int),
        hp_floor=hp_floor,
    )
