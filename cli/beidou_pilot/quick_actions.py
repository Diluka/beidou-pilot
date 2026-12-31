"""工作台任务列表和仅需确认受理的机器人指令。"""

import re
import time
from typing import Literal
import uuid

from .backend import Backend, ClientError, JsonObject
from .quest_supervisor import QuestSupervisor, SupervisorError
from .quick_mailbox import bot_mailbox, command_receiver, publish_quick_command, quick_observe


def quick_quests(backend: Backend) -> JsonObject:
    state, _ = quick_observe(backend)
    try:
        result = QuestSupervisor(backend.root, read_only=True).structured_list()
    except SupervisorError as error:
        raise ClientError("quest_list_failed", str(error)) from error
    quick_observe(backend, original=state)
    return result


def quick_bot(backend: Backend, kind: Literal["follow", "status", "kpq"], target: str | None, ttl: int) -> JsonObject:
    from .control import control

    if not 0 <= ttl <= 3600:
        raise ClientError("usage", "ttl 必须是 0 至 3600 的整数。")
    if target is not None:
        if kind != "follow" or not 1 <= len(target.strip()) <= 64 or re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", target):
            raise ClientError("invalid_target", "机器人指令目标无效。")
        target = target.strip()
    if kind == "follow" and (not target or len(target.encode()) > 64 or re.search(r"\s", target)):
        raise ClientError("invalid_follow_target", "请指定有效的跟随角色名。")
    if kind == "kpq" and ttl == 0:
        ttl = 10
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex
    with control(backend, f"quick {kind}"):
        state, actor = quick_observe(backend)
        if state["run_id"] != backend.runtime.run_id:
            raise ClientError("bridge_identity_changed", "运行会话已变化，未发布机器人指令。")
        receiver = command_receiver(state, actor["id"])
        # 已交接的主控不能再收取绑定会话的命令，也不能把旧命令转交给下一轮主控。
        if not receiver or receiver["status"] != "running":
            raise ClientError("input_busy", "没有唯一活动的机器人主控，未发布指令。")
        publish_quick_command(
            queue, kind, request_id, time.time_ns() // 1_000_000, receiver["id"], actor["id"], target=target, ttl=ttl
        )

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
    raise ClientError(
        "bot_not_confirmed", "机器人是否受理尚未确认，请核对状态，不要重复提交。", {"request_id": request_id}
    )
