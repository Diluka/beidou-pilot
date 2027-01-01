"""工作台任务列表和仅需确认受理的机器人指令。"""

import json
import re
import time
from typing import Literal
import uuid

from .backend import Backend, ClientError, JsonObject
from .quest_supervisor import QuestSupervisor, SupervisorError
from .quick_mailbox import bot_mailbox, check_receiver, publish_quick_command, queued, quick_observe, require_receiver


def quick_quests(backend: Backend) -> JsonObject:
    state, _ = quick_observe(backend)
    try:
        result = QuestSupervisor(backend.root, read_only=True).structured_list()
    except SupervisorError as error:
        raise ClientError("quest_list_failed", str(error)) from error
    quick_observe(backend, original=state)
    return result


def quick_bot(
    backend: Backend, kind: Literal["follow", "status", "kpq", "lpq"], target: str | None, ttl: int, session_id: str
) -> JsonObject:
    if not 0 <= ttl <= 3600:
        raise ClientError("usage", "ttl 必须是 0 至 3600 的整数。")
    if target is not None:
        if kind != "follow" or not 1 <= len(target.strip()) <= 64 or re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", target):
            raise ClientError("invalid_target", "机器人指令目标无效。")
        target = target.strip()
    if kind == "follow" and (not target or len(target.encode()) > 64 or re.search(r"\s", target)):
        raise ClientError("invalid_follow_target", "请指定有效的跟随角色名。")
    signup = kind in ("kpq", "lpq")
    if signup and ttl == 0:
        ttl = 10
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    state, actor = quick_observe(backend, inbox_only=not signup)
    # 预查后的普通重启不能接走旧意图。正常交接仍把原始会话留给 Lua 核对。
    require_receiver(state, actor["id"])
    map_id = state.get("map_id") if signup else None
    if signup and (type(map_id) is not int or map_id < 0 or not state.get("scene_generation")):
        raise ClientError("map_unavailable", "无法确认当前地图，未提交报名。")
    final, _ = quick_observe(backend, original=state, inbox_only=True)
    receiver = check_receiver(backend, state, final, session_id, actor["id"], map_id)
    deferred = not final["ready"] or receiver["status"] == "completed"
    if deferred and ttl == 0:
        raise ClientError("usage", "交接或过场期间请设置大于 0 秒的指令有效期。")
    publish_quick_command(
        queue, kind, request_id, time.time_ns() // 1_000_000, receiver["id"], actor["id"], target=target, ttl=ttl
    )
    if deferred:
        return queued(request_id)

    deadline = time.monotonic() + 3
    done, rejected = queue / "done" / request_id, queue / "rejected" / request_id
    while time.monotonic() < deadline:
        if rejected.is_file():
            match = re.fullmatch(rb"rejected=([a-z0-9_]+)\r?\n", rejected.read_bytes())
            if not match:
                break
            reason = match[1].decode("ascii")
            raise ClientError(reason, f"机器人指令未受理（{reason}）。", {"request_id": request_id})
        if done.is_file():
            if done.read_bytes() not in (b"ok\n", b"ok\r\n"):
                break
            return {"status": "accepted", "request_id": request_id, "message": "机器人已受理指令，请查看实时状态。"}
        time.sleep(0.05)
    else:
        # 交易或窗口阻塞时主控会暂存请求；超时本身不能证明已排队。
        try:
            report = json.loads((queue.parent / "state.json").read_text(encoding="utf-8"))
        except (FileNotFoundError, json.JSONDecodeError, UnicodeDecodeError):
            report = None
        if isinstance(report, dict) and report.get("pending_command_id") == request_id:
            return queued(request_id)
    raise ClientError(
        "bot_not_confirmed", "机器人是否受理尚未确认，请核对状态，不要重复提交。", {"request_id": request_id}
    )
