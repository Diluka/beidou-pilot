"""工作台直接查询和操作原生队伍，不占用角色输入。"""

import os
import time
import uuid
from typing import Literal

from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeCharacter, BridgeClient, BridgeParty, BridgeSnapshot


PARTY_SIZE = 6


def _valid_id(value: object) -> bool:
    return type(value) is int and 0 < value <= 2_147_483_647


def _party(state: BridgeSnapshot, instance_id: str, character_id: int) -> tuple[BridgeCharacter, BridgeParty]:
    if state["instance_id"] != instance_id:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新。")
    character = state["character"]
    if (
        state["ready"] is not True
        or character is None
        or not _valid_id(character["id"])
        or type(state["map_id"]) is not int
        or not 0 <= state["map_id"] <= 2_147_483_647
        or type(state["scene_generation"]) is not int
        or state["scene_generation"] <= 0
    ):
        raise ClientError("character_unavailable", "无法确认角色已入图。")
    if character["id"] != character_id:
        raise ClientError("character_changed", "当前角色已变化，请刷新。")
    party = character.get("party")
    if not isinstance(party, dict):
        raise ClientError("unsupported_capability", "当前原生桥不支持队伍管理，请更新客户端。")
    generation = party.get("generation")
    members = party.get("member_ids")
    if type(generation) is not int or generation <= 0:
        generation = 0
    else:
        if party.get("status") == "none" and not any(key in party for key in ("id", "leader_id", "member_ids")):
            return character, party
        if (
            party.get("status") == "joined"
            and _valid_id(party.get("id"))
            and _valid_id(party.get("leader_id"))
            and isinstance(members, list)
            and 1 <= len(members) <= PARTY_SIZE
            and all(_valid_id(member) for member in members)
            and len(set(members)) == len(members)
            and character_id in members
            and party["leader_id"] in members
        ):
            return character, party
    # 队伍事实缺失时不能推断为无队，也不能凭残缺名单推断队长。
    return character, {"status": "unknown", "generation": generation}


def _person(cid: int, name: str | None, level: int | None) -> JsonObject:
    return {
        "id": cid,
        "name": name if isinstance(name, str) and name.strip() else None,
        "level": level if type(level) is int and 0 < level <= 2_147_483_647 else None,
    }


def quick_party(
    backend: Backend,
    instance_id: str,
    character_id: int,
    action: Literal["list", "invite", "leave", "disband"],
    *,
    scene_generation: int | None = None,
    party_generation: int | None = None,
    target_id: int = 0,
) -> JsonObject:
    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    state = bridge.snapshot()
    character, party = _party(state, instance_id, character_id)
    role: str = party["status"]
    if role == "joined":
        role = "leader" if party["leader_id"] == character_id else "member"
    members = party.get("member_ids", [])
    if action != "list":
        if role == "unknown":
            raise ClientError("party_unavailable", "无法确认当前队伍，请刷新。")
        if scene_generation != state["scene_generation"] or party_generation != party["generation"]:
            raise ClientError("party_changed", "场景或队伍已变化，请重新选择。")
    if action in ("list", "invite"):
        players = state.get("players")
        complete = state.get("players_complete") is True
        if not isinstance(players, list):
            complete = False
            players = []
        visible: dict[int, JsonObject] = {}
        for player in players:
            if not isinstance(player, dict):
                complete = False
                continue
            cid = player.get("character_id")
            if cid is None or not _valid_id(cid) or cid == character_id:
                continue
            if cid in visible:
                # 同一 ID 出现多次无法唯一定位，保留成员 ID 但不作为邀请对象。
                visible[cid] = _person(cid, None, None)
            else:
                visible[cid] = _person(cid, player.get("name"), player.get("level"))
        candidates = {cid: person for cid, person in visible.items() if cid not in members and person["name"]}
        if action == "list":
            visible[character_id] = _person(character_id, character.get("name"), character.get("level"))
            return {
                "instance_id": instance_id,
                "character_id": character_id,
                "map_id": state["map_id"],
                "scene_generation": state["scene_generation"],
                "party_generation": party["generation"],
                "role": role,
                "party_id": party.get("id"),
                "leader_id": party.get("leader_id"),
                "members": [visible.get(cid, _person(cid, None, None)) for cid in members],
                "players": list(candidates.values()) if role != "unknown" else [],
                "players_complete": complete,
            }

        if role == "member":
            raise ClientError("party_blocked", "已有队伍时只有队长可以邀请。")
        if len(members) >= PARTY_SIZE:
            raise ClientError("party_blocked", "队伍已满。")
        if not complete or target_id not in candidates:
            raise ClientError("party_blocked", "无法确认同图邀请对象，请刷新后重新选择。")
    elif action == "leave" and role != "member":
        raise ClientError("party_blocked", "只有普通成员可以退出，队长请使用解散。")
    elif action == "disband" and role != "leader":
        raise ClientError("party_blocked", "只有队长可以解散队伍。")

    request_id = uuid.uuid4().hex
    deadline_ms = int(time.time() * 1000) + 3000
    temporary = bridge.directory / f"party-action-{request_id}.tmp"
    try:
        with temporary.open("x", encoding="ascii") as handle:
            handle.write(
                f"1 {instance_id} {state['run_id']} {character_id} {scene_generation} {party_generation} "
                f"{request_id} {deadline_ms} {action} {target_id}\n"
            )
        os.link(temporary, bridge.directory / "party-action.txt")
    except FileExistsError as error:
        raise ClientError("party_busy", "已有队伍操作正在处理，请稍后刷新。") from error
    except OSError as error:
        raise ClientError("party_publish_failed", "未能发布队伍请求。", {"reason": str(error)}) from error
    finally:
        temporary.unlink(missing_ok=True)

    until = time.monotonic() + 4
    dispatched = False
    while time.monotonic() < until:
        current = bridge.snapshot()
        if any(current[key] != state[key] for key in ("run_id", "pid", "scene_generation", "map_id")):
            raise ClientError("bridge_identity_changed", "运行身份或场景已变化，队伍操作结果未知，请刷新。")
        _, observed = _party(current, instance_id, character_id)
        receipt = current.get("party_action")
        if isinstance(receipt, dict) and receipt.get("request_id") == request_id and receipt.get("action") == action:
            if receipt.get("status") == "rejected":
                raise ClientError("party_rejected", "客户端拒绝队伍操作，请刷新。", {"reason": receipt.get("reason")})
            if receipt.get("status") != "dispatched":
                break
            if action == "invite":
                return {"status": "dispatched", "message": "邀请已发出，是否加入以队伍成员为准。"}
            dispatched = True
        if dispatched and observed["status"] == "none" and observed["generation"] > party["generation"]:
            if observed.get("departure") != action:
                raise ClientError("party_changed", "本人已不在队中，但实际离队原因与请求不符，请刷新确认。")
            return {"status": "completed", "message": "已退出队伍。" if action == "leave" else "队伍已解散。"}
        time.sleep(0.05)
    raise ClientError("party_unknown", "队伍操作结果未知，未自动重发，请刷新确认。", {"request_id": request_id})
