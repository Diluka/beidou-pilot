"""Quick commands for the running companion Bot.

目标身份由提交时的客户端现场推导，不要求调用方传 instance/character；
快捷操作只作用于当前唯一活动机器人。
"""

import json
import sys
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import LEGACY_MAIN_MARKERS, is_agent_manager, is_bot_sidecar
from .bridge import BridgeClient
from .observations import NativeObserver
from .quick_mailbox import bot_mailbox, publish_quick_command


def _current_context(backend: Backend):
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    observed = backend.read("observe")
    character = observed.get("character")
    if (
        observed.get("native_values_valid") is not True
        or not isinstance(character, dict)
        or not isinstance(character.get("id"), int)
        or character["id"] <= 0
    ):
        raise ClientError("character_unavailable", "无法确认当前角色，未执行操作。")
    if state.get("instance_id") != observed.get("instance_id"):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    return state, observed, character


def _active_scripts(state: JsonObject):
    return [
        script
        for script in state.get("scripts", [])
        if script.get("status") == "running" and not is_bot_sidecar(script)
    ]


def quick_targets(backend: Backend) -> JsonObject:
    _current_context(backend)
    queue = bot_mailbox(backend)
    path = queue.parent / "targets.json"
    try:
        targets = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as error:
        raise ClientError("targets_unavailable", "当前地图可移动对象尚未发布，请等机器人就绪后再试。") from error
    except (OSError, json.JSONDecodeError, UnicodeDecodeError) as error:
        raise ClientError("targets_invalid", "当前地图可移动对象读取失败。") from error
    if not isinstance(targets, dict):
        raise ClientError("targets_invalid", "当前地图可移动对象格式无效。")
    return targets


def _is_legacy_manager(script: JsonObject) -> bool:
    modules = {module["name"] for module in script.get("modules", [])}
    return any(marker in modules for marker in LEGACY_MAIN_MARKERS)


def _combat_region(character: dict, target: dict) -> dict[str, int]:
    """顺路清怪区域：覆盖角色到目标平台的包围盒，留出竖直余量。"""
    cx = character["x"]
    cy = character["y"]
    tx = target.get("center", target.get("x", cx))
    ty = target.get("y", cy)
    if not isinstance(tx, (int, float)):
        tx = cx
    if not isinstance(ty, (int, float)):
        ty = cy
    return {
        "region_left": int(min(cx, tx) - 200),
        "region_top": int(min(cy, ty) - 150),
        "region_right": int(max(cx, tx) + 200),
        "region_bottom": int(max(cy, ty) + 150),
    }


def quick_move(backend: Backend, move_kind: str, target: str, *,
               avoid_damage: bool = False, skill_id: int | None = None,
               proximity_range: int | None = None) -> JsonObject:
    from .cli import control

    if proximity_range is not None and skill_id is None:
        raise ClientError("invalid_combat_option", "指定清怪射程时必须同时指定技能 ID。")

    if any(ord(char) < 32 or ord(char) == 127 for char in target):
        raise ClientError("invalid_target", "移动目标不能含控制字符。")
    target = target.strip()
    if move_kind not in ("map", "npc", "point", "platform", "player", "portal") or not 1 <= len(target) <= 64:
        raise ClientError("invalid_target", "移动目标无效。")
    if move_kind == "map" and (not target.isascii() or not target.isdecimal() or len(target) > 9 or int(target) <= 0):
        raise ClientError("invalid_target", "地图目标必须是 1 至 9 位的正整数地图 ID。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick move"):
        state, observed, character = _current_context(backend)
        active = _active_scripts(state)
        legacy = len(active) == 1 and _is_legacy_manager(active[0])
        agent = len(active) == 1 and is_agent_manager(active[0])
        if legacy and move_kind == "portal":
            raise ClientError("portal_unavailable", "旧行为机器人不支持传送到传送门。")
        if len(active) != 1 or not (legacy or agent):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求移动。")
        route_path = None
        combat_extra: dict[str, int] = {}
        if agent:
            targets_path = queue.parent / "targets.json"
            try:
                targets = json.loads(targets_path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError, UnicodeDecodeError) as error:
                raise ClientError("targets_unavailable", "当前地图可移动对象尚未发布，请稍后再试。") from error
            if (
                observed.get("map_checksum_valid") is not True
                or type(observed.get("map_id")) is not int
                or observed["map_id"] <= 0
                or not isinstance(targets, dict)
                or targets.get("map_id") != observed["map_id"]
            ):
                raise ClientError("targets_stale", "当前地图可移动对象与现场不一致，请刷新后再试。")
            start = observed["map_id"]
            if move_kind == "map":
                raise ClientError("cross_map_unavailable", "新执行框架暂不支持跨图快捷移动。")
            pool = {"platform": "platforms", "npc": "npcs", "player": "players", "portal": "portals"}.get(move_kind)
            if pool is None:
                raise ClientError("invalid_target", "移动目标类型不受支持。")
            entries = targets.get(pool)
            if not isinstance(entries, list):
                raise ClientError("targets_invalid", "当前地图可移动对象分组不可用，请刷新后再试。")
            match = next((
                item for item in entries
                if isinstance(item, dict) and (
                    (move_kind in ("platform", "portal") and str(item.get("index")) == target)
                    or (move_kind in ("npc", "player", "portal")
                        and (item.get("name") == target or str(item.get("character_id")) == target))
                )
            ), None)
            if match is None:
                raise ClientError("target_not_found", "所选目标已不在当前地图，请刷新后重选。")
            if avoid_damage:
                character_state = state.get("character")
                if not isinstance(character_state, dict) or not all(
                    isinstance(character_state.get(field), (int, float)) for field in ("x", "y")
                ):
                    raise ClientError("character_unavailable", "无法确认当前角色位置，未请求移动。")
                combat_extra = _combat_region(character_state, match)
                combat_extra["avoid_damage"] = 1
                if skill_id is not None:
                    combat_extra["skill_id"] = skill_id
                if proximity_range is not None:
                    combat_extra["proximity_range"] = proximity_range
        elif avoid_damage:
            raise ClientError("avoid_damage_unavailable", "旧行为机器人不支持顺路清怪。")
        elif move_kind == "map":
            start = observed.get("map_id")
            if type(start) is not int or start <= 0 or observed.get("map_checksum_valid") is not True:
                raise ClientError("map_unavailable", "无法确认当前地图，未请求移动。")
            goal = int(target)
            waypoints = []
            if start != goal:
                route = NativeObserver(backend.root, backend.name, backend.instance).route(start, goal)
                legs = route.get("legs")
                if route.get("status") != "ok" or not isinstance(legs, list) or not legs:
                    raise ClientError("no_route", "当前地图到目标没有可用普通门户路线。")
                for leg in legs:
                    if (
                        not isinstance(leg, dict)
                        or not isinstance(leg.get("from"), int)
                        or not isinstance(leg.get("portal"), str)
                    ):
                        raise ClientError("invalid_route", "路线包含无效门户。")
                    positions = leg.get("portal_at")
                    if (
                        not isinstance(positions, list)
                        or not positions
                        or not isinstance(positions[0], list)
                        or len(positions[0]) != 2
                        or not all(type(v) in (int, float) for v in positions[0])
                    ):
                        raise ClientError("invalid_route", "路线缺少门户坐标。")
                    x, y = positions[0]
                    waypoints.append({"map": leg["from"], "portal": leg["portal"], "x": x, "y": y})
            routes = queue.parent / "routes"
            routes.mkdir(parents=True, exist_ok=True)
            path = routes / f"{request_id}.json"
            path.write_text(
                json.dumps({"from": start, "goal": goal, "legs": waypoints}, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            route_path = str(path.resolve())
        (queue / "move-results").mkdir(parents=True, exist_ok=True)
        final_state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        final_active = _active_scripts(final_state)
        if len(final_active) != 1 or final_active[0]["id"] != active[0]["id"]:
            raise ClientError("input_busy", "机器人会话已变化，未请求移动。")
        if agent or move_kind == "map":
            latest = backend.read("observe")
            if latest.get("map_id") != start or latest.get("map_checksum_valid") is not True:
                raise ClientError("map_changed", "当前地图已变化或无法确认，未请求移动。")
        publish_quick_command(
            queue,
            "move",
            request_id,
            time.time_ns() // 1_000_000,
            active[0]["id"],
            character["id"],
            move_kind=move_kind,
            target=target,
            route_path=route_path,
            extra=combat_extra or None,
        )
    deadline = time.monotonic() + 600
    announced = False
    while time.monotonic() < deadline:
        if not announced and (queue / "done" / request_id).is_file():
            print("移动请求已受理，正在等待到达确认。", file=sys.stderr, flush=True)
            announced = True
        result = queue / "move-results" / request_id
        rejected = queue / "rejected" / request_id
        if result.is_file():
            content = result.read_text(encoding="utf-8").strip()
            if content == "ok":
                return {"status": "arrived", "message": "已到达目标。", "request_id": request_id}
            reason = content.removeprefix("rejected=")
            raise ClientError(reason, f"移动未完成（{reason}）。", {"request_id": request_id})
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            raise ClientError(reason, f"移动请求未受理（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError(
        "move_not_confirmed", "移动结果未确认，请核对机器人状态，不要重复提交。", {"request_id": request_id}
    )


def quick_idle(backend: Backend) -> JsonObject:
    from .cli import control

    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick idle"):
        state, _observed, character = _current_context(backend)
        active = _active_scripts(state)
        if not active:
            # The resident observer survives an executor failure. It can confirm
            # safe idle without restarting the previous behavior or its mail.
            for observer in state.get("observers", []):
                if observer.get("id") != "resident-primary-goal" or observer.get("status") != "running":
                    continue
                goal = observer.get("return_value")
                if (
                    isinstance(goal, dict)
                    and goal.get("kind") == "idle"
                    and goal.get("status") == "ready"
                    and goal.get("character_id") == character["id"]
                    and goal.get("executor_session_id") is None
                ):
                    return {"status": "idle", "message": "机器人已在安全待命。", "request_id": request_id}
            raise ClientError("idle_not_confirmed", "当前没有执行会话，且协调者尚未确认安全待命。")
        legacy = len(active) == 1 and _is_legacy_manager(active[0])
        if len(active) != 1 or not (legacy or is_agent_manager(active[0])):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求待命。")
        publish_quick_command(queue, "stop", request_id, time.time_ns() // 1_000_000, active[0]["id"], character["id"])
    deadline = time.monotonic() + 17
    while time.monotonic() < deadline:
        if (queue / "done" / request_id).is_file():
            return {"status": "idle", "message": "机器人已确认停止当前动作。", "request_id": request_id}
        rejected = queue / "rejected" / request_id
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            raise ClientError(reason, f"待命未完成（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError("idle_not_confirmed", "待命结果未确认，请核对机器人状态。", {"request_id": request_id})
