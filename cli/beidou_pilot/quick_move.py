"""Identity-bound requests to the running companion Bot."""

import json
import sys
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_manager, is_bot_sidecar
from .quick_mailbox import bot_mailbox, publish_quick_command, quick_observe
from .observations import NativeObserver


def quick_targets(backend: Backend, instance_id: str, character_id: int) -> JsonObject:
    quick_observe(backend, instance_id, character_id)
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


def quick_move(backend: Backend, instance_id: str, character_id: int, move_kind: str, target: str) -> JsonObject:
    from .cli import control

    if any(ord(char) < 32 or ord(char) == 127 for char in target):
        raise ClientError("invalid_target", "移动目标不能含控制字符。")
    target = target.strip()
    if move_kind not in ("map", "npc", "point", "platform", "player") or not 1 <= len(target) <= 64:
        raise ClientError("invalid_target", "移动目标无效。")
    if move_kind == "map" and (not target.isascii() or not target.isdecimal() or len(target) > 9 or int(target) <= 0):
        raise ClientError("invalid_target", "地图目标必须是 1 至 9 位的正整数地图 ID。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick move"):
        state, _ = quick_observe(backend, instance_id, character_id)
        active = [
            script
            for script in state.get("scripts", [])
            if script["status"] == "running" and not is_bot_sidecar(script)
        ]
        legacy = len(active) == 1 and any(module["name"] == "lib.idle" for module in active[0].get("modules", []))
        agent = len(active) == 1 and is_agent_manager(active[0])
        if len(active) != 1 or not (legacy or agent):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求移动。")
        route_path = None
        if agent:
            observed = backend.read("observe")
            targets_path = queue.parent / "targets.json"
            try:
                targets = json.loads(targets_path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError, UnicodeDecodeError) as error:
                raise ClientError("targets_unavailable", "当前地图可移动对象尚未发布，请稍后再试。") from error
            character = observed.get("character")
            if (observed.get("instance_id") != instance_id or observed.get("native_values_valid") is not True
                    or not isinstance(character, dict) or character.get("id") != character_id):
                raise ClientError("character_changed", "当前角色或实例已变化，请刷新后再试。")
            if (observed.get("map_checksum_valid") is not True or type(observed.get("map_id")) is not int
                    or observed["map_id"] <= 0 or not isinstance(targets, dict)
                    or targets.get("map_id") != observed["map_id"]):
                raise ClientError("targets_stale", "当前地图可移动对象与现场不一致，请刷新后再试。")
            start = observed["map_id"]
            if move_kind == "map":
                raise ClientError("cross_map_unavailable", "新执行框架暂不支持跨图快捷移动。")
            pool = {"platform": "platforms", "npc": "npcs", "player": "players"}.get(move_kind)
            if pool is None:
                raise ClientError("invalid_target", "移动目标类型不受支持。")
            entries = targets.get(pool)
            if not isinstance(entries, list):
                raise ClientError("targets_invalid", "当前地图可移动对象分组不可用，请刷新后再试。")
            match = next((
                item for item in entries
                if isinstance(item, dict) and (
                    (move_kind == "platform" and str(item.get("index")) == target)
                    or (move_kind != "platform" and (item.get("name") == target or str(item.get("character_id")) == target))
                )
            ), None)
            if match is None:
                raise ClientError("target_not_found", "所选目标已不在当前地图，请刷新后重选。")
        elif move_kind == "map":
            # Use the same normalized live character observation as `inspect character`.
            observed = backend.read("observe")
            start = observed.get("map_id")
            if (
                type(start) is not int
                or start <= 0
                or observed.get("instance_id") != instance_id
                or observed.get("map_checksum_valid") is not True
            ):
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
        final_state, _ = quick_observe(backend, instance_id, character_id)
        final_active = [
            script
            for script in final_state.get("scripts", [])
            if script["status"] == "running" and not is_bot_sidecar(script)
        ]
        if len(final_active) != 1 or final_active[0]["id"] != active[0]["id"]:
            raise ClientError("input_busy", "机器人会话已变化，未请求移动。")
        if agent or move_kind == "map":
            latest = backend.read("observe")
            if (
                latest.get("map_id") != start
                or latest.get("map_checksum_valid") is not True
                or latest.get("instance_id") != instance_id
                or latest.get("native_values_valid") is not True
                or not isinstance(latest.get("character"), dict)
                or latest["character"].get("id") != character_id
            ):
                raise ClientError("map_changed", "当前地图已变化或无法确认，未请求移动。")
        publish_quick_command(
            queue,
            "move",
            request_id,
            time.time_ns() // 1_000_000,
            active[0]["id"],
            character_id,
            move_kind=move_kind,
            target=target,
            route_path=route_path,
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


def quick_idle(backend: Backend, instance_id: str, character_id: int) -> JsonObject:
    from .cli import control

    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick idle"):
        state, _ = quick_observe(backend, instance_id, character_id)
        active = [
            script
            for script in state.get("scripts", [])
            if script["status"] == "running" and not is_bot_sidecar(script)
        ]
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
                    and goal.get("character_id") == character_id
                    and goal.get("executor_session_id") is None
                ):
                    return {"status": "idle", "message": "机器人已在安全待命。", "request_id": request_id}
            raise ClientError("idle_not_confirmed", "当前没有执行会话，且协调者尚未确认安全待命。")
        legacy = len(active) == 1 and any(module["name"] == "lib.idle" for module in active[0].get("modules", []))
        if len(active) != 1 or not (legacy or is_agent_manager(active[0])):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求待命。")
        publish_quick_command(queue, "stop", request_id, time.time_ns() // 1_000_000, active[0]["id"], character_id)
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
