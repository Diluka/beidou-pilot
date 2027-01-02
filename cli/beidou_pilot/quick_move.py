"""Quick commands for the running companion Bot.

目标身份由提交时的客户端现场推导，不要求调用方传 instance/character；
快捷操作只投递给本轮唯一主控或明确保留收件权的交接。
"""

from collections.abc import Callable
import json
import re
import time
import uuid

from . import workflow_restart
from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_manager
from .bridge import BridgeClient, BridgeSnapshot
from .control_lease import atomic_write_text
from .quick_mailbox import (
    bot_mailbox, check_receiver, command_receiver, handoff_active, publish_quick_command, queued, quick_observe,
    require_receiver,
)


def _current_context(
    backend: Backend, *, stopping: bool = False, inbox_only: bool = False, original: BridgeSnapshot | None = None,
):
    # 长帧可能让停止在读取身份时就被拒。只等新快照，不能重放邮箱写入或未确认的停止。
    deadline = time.monotonic() + 0.5 if stopping else None
    while True:
        try:
            state, character = quick_observe(backend, inbox_only=inbox_only, original=original)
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
    if inbox_only and not state["ready"]:
        return state, None, character
    observed = backend.read("observe")
    actor = observed.get("character")
    # observe 的 native_values_valid 随地图就绪变化；过场仍要逐项核对实例和角色。
    if (not inbox_only and observed.get("native_values_valid") is not True) or not isinstance(actor, dict):
        raise ClientError("character_unavailable", "无法确认当前角色，未执行操作。")
    if state["instance_id"] != observed.get("instance_id"):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    if type(actor.get("id")) is not int or character["id"] != actor["id"]:
        raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
    return state, observed, character


def quick_move(backend: Backend, move_kind: str, target: str, *,
               avoid_damage: bool = False, skill_id: int | None = None,
               proximity_range: int | None = None,
               progress: Callable[[JsonObject], None] | None = None) -> JsonObject:
    if (skill_id is not None or proximity_range is not None) and not avoid_damage:
        raise ClientError("invalid_combat_option", "指定沿途攻击参数时请开启沿途防御。")
    if skill_id is not None and not 1 <= skill_id <= 2_147_483_647:
        raise ClientError("invalid_combat_option", "技能 ID 必须是正整数且不超过 2147483647。")
    if proximity_range is not None and (skill_id is None or not 1 <= proximity_range <= 2000):
        raise ClientError("invalid_combat_option", "开发服代理射程须为 1 至 2000，并同时指定技能 ID。")

    if re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", target):
        raise ClientError("invalid_target", "移动目标不能含控制字符。")
    target = target.strip()
    if (move_kind not in ("map", "npc", "platform", "player", "portal")
            or target.startswith("-") or not 1 <= len(target) <= 64):
        raise ClientError("invalid_target", "移动目标无效。")
    if move_kind in ("map", "platform") and (not re.fullmatch(r"[0-9]{1,9}", target) or int(target) <= 0):
        raise ClientError("invalid_target", "地图或平台编号必须是 1 至 9 位正整数。")
    if move_kind == "map" and avoid_damage:
        raise ClientError("avoid_damage_unavailable", "前往地图不支持沿途攻击。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    state, observed, character = _current_context(backend, inbox_only=move_kind == "map")
    receiver = require_receiver(state, character["id"])
    extra: dict[str, int] = {}
    start = None
    if move_kind != "map":
        start = observed.get("map_id")
        if type(start) is not int or start <= 0 or observed.get("map_checksum_valid") is not True:
            raise ClientError("map_unavailable", "无法确认当前地图，未请求移动。")
        extra.update(map_id=start, scene_generation=state["scene_generation"])
        targets_path = queue.parent / "targets.json"
        try:
            targets = json.loads(targets_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError, UnicodeDecodeError) as error:
            raise ClientError("targets_unavailable", "当前地图可移动对象尚未发布，请稍后再试。") from error
        if (
            not isinstance(targets, dict) or targets.get("map_id") != start
            or targets.get("scene_generation") != state["scene_generation"]
        ):
            raise ClientError("targets_stale", "当前地图可移动对象与现场不一致，请刷新后再试。")
        pool = {"platform": "platforms", "npc": "npcs", "player": "players", "portal": "portals"}.get(move_kind)
        if pool is None:
            raise ClientError("invalid_target", "移动目标类型不受支持。")
        entries = targets.get(pool)
        if not isinstance(entries, list):
            raise ClientError("targets_invalid", "当前地图可移动对象分组不可用，请刷新后再试。")
        # 列表是菜单快照，不能据此否决刚出现的对象。主控收件时从本拍重新解析。
        if avoid_damage:
            # 经过哪些平台由执行中的路线决定，起终点的包围盒不代表行走范围。
            extra["avoid_damage"] = 1
            if skill_id is not None:
                extra["skill_id"] = skill_id
            if proximity_range is not None:
                extra["proximity_range"] = proximity_range
    (queue / "move-results").mkdir(parents=True, exist_ok=True)
    if start is not None:
        latest = backend.read("observe")
        if latest.get("map_id") != start or latest.get("map_checksum_valid") is not True:
            raise ClientError("map_changed", "当前地图已变化或无法确认，未请求移动。")
    final = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    receiver = check_receiver(backend, state, final, receiver["id"], character["id"], start)
    publish_quick_command(
        queue,
        "move",
        request_id,
        time.time_ns() // 1_000_000,
        receiver["id"],
        character["id"],
        progress=progress,
        move_kind=move_kind,
        target=target,
        extra=extra or None,
    )
    if not final["ready"] or receiver["status"] == "completed":
        return queued(request_id)
    deadline = time.monotonic() + 600
    announced = False
    while time.monotonic() < deadline:
        if not announced and (queue / "done" / request_id).is_file():
            if progress:
                progress({"moveAccepted": True})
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


def _check_pending_handoff(backend: Backend, state: BridgeSnapshot, character_id: int, target: str | None) -> None:
    # 调用方持有输入锁，且已验证没有其他控制租约。主控刚退出、宿主尚未领取时，
    # 将停止绑定到最后一次交接，避免稍后续启把刚刚确认停止的目标带回来。
    manager = next((s for s in reversed(state.get("scripts", [])) if is_agent_manager(s)), None)
    run = backend.runtime.run_id
    if manager and manager["status"] == "completed" and manager.get("return_reason") in (
        "dialog_blocked", "advance_handoff", "agent_handoff",
    ):
        # 租约释放后原邮箱已关闭。只有监督器签发的本次终态才可在这里确认定向停止。
        offer = workflow_restart.read_offer(backend.root, run, character_id)
        result = manager.get("return_value")
        if isinstance(result, dict) and result.get("restart_hunt"):
            # 残窗退出与监督器签发之间，普通停止也要阻断这个会话稍后提出的候选。
            before_offer = manager["return_reason"] == "dialog_blocked" and target is None
            if before_offer or (offer and offer["session"] == manager["id"]
                    and offer["restart_hunt"] == result["restart_hunt"]
                    and (target is None or offer["restart_hunt"]["request_id"] == target)):
                atomic_write_text(backend.root / workflow_restart.STOP, manager["id"] + "\n")
                return
    if target is not None:
        resume = workflow_restart.read_resume(backend.root, run, character_id)
        if resume and resume["restart_hunt"]["request_id"] == target:
            return
        raise ClientError("target_changed", "没有可确认的交接猎令，未停止指定请求。")
    if not manager or manager.get("status") != "completed":
        return
    session = manager["id"]
    action = manager.get("return_value")
    reason = manager.get("return_reason")
    if isinstance(action, dict) and action.get("command_handoff") is True:
        raise ClientError("idle_not_confirmed", "交接身份未确认，无法判断是否已停止。")
    if reason not in ("reward_handoff", "agent_handoff"):
        return
    root = bot_mailbox(backend).parent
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
    from .control import control

    if if_request_id is not None and not re.fullmatch(r"[0-9a-f]{32}", if_request_id):
        raise ClientError("invalid_request_id", "请求编号须为 32 位小写十六进制。")
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    state, observed, character = _current_context(backend, stopping=True, inbox_only=True)
    receiver = command_receiver(state, character["id"])
    if receiver and receiver["status"] == "completed" and not handoff_active(backend, state, receiver):
        if not (backend.root / workflow_restart.OFFER).is_file():
            raise ClientError("input_busy", "无法确认本次交接仍有接替者，未提交指令。")
        receiver = None
    if not receiver:
        if any(s["status"] == "running" for s in state.get("scripts") or []):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求待命。")
        if if_request_id is not None and not any(
            (backend.root / name).is_file() for name in (workflow_restart.OFFER, workflow_restart.RESUME)
        ):
            raise ClientError("target_changed", "没有活动主控，未停止指定请求。")
        if state.get("held_keys") != []:
            raise ClientError("idle_not_confirmed", "无法确认当前角色已释放输入。", {"reason": "no_active_session"})
        # 只有无收件方时才占用输入锁复核待命，避免将其他工作流的暂时放键误判为停止。
        with control(backend, "idle"):
            state, _, character = _current_context(backend, stopping=True, original=state)
            # 主控退出后不能由缓存的目标判断待命；只认本次运行的原生角色、命令和全部会话。
            scripts = state.get("scripts")
            terminal = {"completed", "cancelled", "failed", "rejected"}
            if (
                not isinstance(scripts, list)
                or character.get("action_idle") is not True
                or state.get("held_keys") != []
                or state.get("command", {}).get("status") not in terminal | {"idle"}
                or any(s.get("status") not in terminal or s.get("control_released") is not True for s in scripts)
            ):
                raise ClientError("idle_not_confirmed", "无法确认当前角色待命或所有会话已释放输入。",
                                  {"reason": "no_active_session"})
            try:
                if (backend.root / "runtime/bridge/command.txt").exists():
                    raise ClientError("idle_not_confirmed", "仍有原生命令等待受理，无法确认待命。")
                _check_pending_handoff(backend, state, character["id"], if_request_id)
                # 与首启共用输入锁；撤销未发布、等待新帧或明确拒收后等待复核的交接。
                (backend.root / workflow_restart.RESUME).unlink(missing_ok=True)
            except OSError as error:
                raise ClientError("idle_not_confirmed", "无法撤销待交接的猎令，未确认停止。") from error
            return {"status": "idle", "manager_running": False,
                    **({"target_request_id": if_request_id} if if_request_id is not None else {}),
                    "message": "当前任务已停止，机器人主控未运行。", "request_id": request_id}
    publish_quick_command(
        queue, "stop", request_id, time.time_ns() // 1_000_000, receiver["id"], character["id"],
        extra={"if_request_id": if_request_id} if if_request_id is not None else None,
    )
    if not observed or observed.get("native_values_valid") is not True or receiver["status"] == "completed":
        result = queued(request_id)
        if if_request_id is not None:
            result["target_request_id"] = if_request_id
        return result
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
