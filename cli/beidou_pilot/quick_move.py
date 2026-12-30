"""Quick commands for the running companion Bot.

目标身份由提交时的客户端现场推导，不要求调用方传 instance/character；
快捷操作只作用于当前唯一活动机器人。
"""

import json
from pathlib import Path
import re
import sys
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_executor, is_agent_manager
from .bridge import BridgeClient, BridgeSnapshot
from .control_lease import atomic_write_text
from .quick_mailbox import bot_mailbox, publish_quick_command, quick_observe


def _current_context(backend: Backend, *, stopping: bool = False):
    # 长帧可能让停止在读取身份时就被拒。只等新快照，不能重放邮箱写入或未确认的停止。
    deadline = time.monotonic() + 0.5 if stopping else None
    while True:
        try:
            state, character = quick_observe(backend)
            break
        except ClientError as error:
            if deadline is None or error.code != "stale_bridge_state":
                raise
            age = error.details.get("age_seconds")
            if not isinstance(age, (int, float)) or age <= 0:
                raise
            if time.monotonic() + 0.05 > deadline:
                raise
            time.sleep(0.05)
    if stopping and state["run_id"] != backend.runtime.run_id:
        raise ClientError("bridge_identity_changed", "运行会话已变化，未请求待命。")
    observed = backend.read("observe")
    actor = observed.get("character")
    if observed.get("native_values_valid") is not True or not isinstance(actor, dict):
        raise ClientError("character_unavailable", "无法确认当前角色，未执行操作。")
    if state["instance_id"] != observed.get("instance_id"):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    if character["id"] != actor.get("id"):
        raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
    return state, observed, character


def _active_scripts(state: JsonObject):
    scripts = state.get("scripts")
    if not isinstance(scripts, list):
        raise ClientError("input_busy", "无法确认当前脚本占用，未提交操作。")
    return [
        script
        for script in scripts
        if script.get("status") == "running" and not is_agent_executor(script)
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


def quick_move(backend: Backend, move_kind: str, target: str, *,
               avoid_damage: bool = False, skill_id: int | None = None,
               proximity_range: int | None = None) -> JsonObject:
    from .cli import control

    if (skill_id is not None or proximity_range is not None) and not avoid_damage:
        raise ClientError("invalid_combat_option", "指定沿途攻击参数时请开启 --avoid-damage。")
    if skill_id is not None and not 1 <= skill_id <= 2_147_483_647:
        raise ClientError("invalid_combat_option", "技能 ID 必须是正整数且不超过 2147483647。")
    if proximity_range is not None and (skill_id is None or proximity_range <= 0):
        raise ClientError("invalid_combat_option", "开发服代理射程必须为正数，并同时指定技能 ID。")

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
        if len(active) != 1 or not is_agent_manager(active[0]):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求移动。")
        combat_extra: dict[str, int] = {}
        if move_kind in ("map", "point"):
            start = observed.get("map_id")
            if type(start) is not int or start <= 0 or observed.get("map_checksum_valid") is not True:
                raise ClientError("map_unavailable", "无法确认当前地图，未请求移动。")
            if avoid_damage:
                raise ClientError("avoid_damage_unavailable", "地图和配置地点暂不支持沿途攻击。")
        else:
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
                # 经过哪些平台由执行中的路线决定，起终点的包围盒不代表行走范围。
                combat_extra["avoid_damage"] = 1
                if skill_id is not None:
                    combat_extra["skill_id"] = skill_id
                if proximity_range is not None:
                    combat_extra["proximity_range"] = proximity_range
        (queue / "move-results").mkdir(parents=True, exist_ok=True)
        final_state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
        final_active = _active_scripts(final_state)
        if len(final_active) != 1 or final_active[0]["id"] != active[0]["id"]:
            raise ClientError("input_busy", "机器人会话已变化，未请求移动。")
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
            message = "已停止移动。" if reason == "cancelled" else f"移动未完成（{reason}）。"
            raise ClientError(reason, message, {"request_id": request_id})
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            raise ClientError(reason, f"移动请求未受理（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError(
        "move_not_confirmed", "移动结果未确认，请核对机器人状态，不要重复提交。", {"request_id": request_id}
    )


def _check_pending_handoff(root: Path, state: BridgeSnapshot, character_id: int) -> None:
    # 调用方持有输入锁，且已验证没有其他控制租约。主控刚退出、宿主尚未领取时，
    # 将停止绑定到最后一次交接，避免稍后续启把刚刚确认停止的目标带回来。
    manager = next((s for s in reversed(state.get("scripts", [])) if is_agent_manager(s)), None)
    if not manager or manager.get("status") != "completed":
        return
    session = manager["id"]
    action = manager.get("return_value")
    reason = manager.get("return_reason")
    if reason not in ("reward_handoff", "agent_handoff"):
        return
    path = root / ("reward.request" if reason == "reward_handoff" else "agent-operation.request")
    try:
        try:
            with path.open("rb") as wake:
                signal = wake.read(34)
        except FileNotFoundError:
            return
        if signal != (session + "\n").encode():
            return
        if reason == "agent_handoff":
            # 兑换等交接仍会续启并交回原目标。不能把已放键误报成整个任务已停止。
            raise ClientError("idle_not_confirmed", "主控交接尚未结束，无法确认待命，请在续启后重新停止。")
        if not isinstance(action, dict) or action.get("character_id") != character_id or action.get("session") != session:
            raise ClientError("idle_not_confirmed", "奖励交接身份不符，未能确认停止。")
        atomic_write_text(root / "reward.stop", session + "\n")
    except OSError as error:
        raise ClientError("idle_not_confirmed", "未确认停止本轮交接，请核对主控状态。") from error


def quick_idle(backend: Backend, *, if_request_id: str | None = None) -> JsonObject:
    from .cli import control

    if if_request_id is not None and not re.fullmatch(r"[0-9a-f]{32}", if_request_id):
        raise ClientError("invalid_request_id", "请求编号须为 32 位小写十六进制。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, "quick idle"):
        state, _observed, character = _current_context(backend, stopping=True)
        active = _active_scripts(state)
        if not active:
            if if_request_id is not None:
                raise ClientError("target_changed", "没有活动主控，未停止指定请求。")
            # 主控退出后不能由缓存的目标判断待命；只认本次运行的原生角色、命令和全部会话。
            scripts = state["scripts"]
            terminal = {"completed", "cancelled", "failed", "rejected"}
            if (
                character.get("action_idle") is not True
                or state.get("held_keys") != []
                or state.get("command", {}).get("status") not in terminal | {"idle"}
                or any(s.get("status") not in terminal or s.get("control_released") is not True for s in scripts)
            ):
                raise ClientError("idle_not_confirmed", "无法确认当前角色待命或所有会话已释放输入。",
                                  {"reason": "no_active_session"})
            _check_pending_handoff(queue.parent, state, character["id"])
            return {"status": "idle", "manager_running": False,
                    "message": "当前任务已停止，机器人主控未运行。", "request_id": request_id}
        if len(active) != 1 or not is_agent_manager(active[0]):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求待命。")
        publish_quick_command(
            queue, "stop", request_id, time.time_ns() // 1_000_000, active[0]["id"], character["id"],
            extra={"if_request_id": if_request_id} if if_request_id is not None else None,
        )
    deadline = time.monotonic() + 17
    while time.monotonic() < deadline:
        if (queue / "done" / request_id).is_file():
            result = {"status": "idle", "message": "机器人已确认停止当前动作。", "request_id": request_id}
            if if_request_id is not None:
                result["target_request_id"] = if_request_id
            return result
        rejected = queue / "rejected" / request_id
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            raise ClientError(reason, f"待命未完成（{reason}）。", {"request_id": request_id})
        time.sleep(0.1)
    raise ClientError("idle_not_confirmed", "待命结果未确认，请核对机器人状态。", {"request_id": request_id})
