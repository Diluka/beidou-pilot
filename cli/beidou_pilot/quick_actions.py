"""Structured quest actions for the web console."""

import sys
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root, require_management
from .quest_supervisor import QuestRequest, QuestSupervisor, SupervisorError
from .quick_mailbox import quick_observe


def quick_quests(backend: Backend) -> JsonObject:
    state, _ = quick_observe(backend)
    try:
        result = QuestSupervisor(backend.root, read_only=True).structured_list()
    except SupervisorError as error:
        raise ClientError("quest_list_failed", error.message) from error
    quick_observe(backend, original=state)
    return result


def quick_quest(backend: Backend, quest_id: int | str) -> JsonObject:
    selector = str(quest_id).strip()
    if (not 1 <= len(selector) <= 64 or selector.startswith("-")
            or any(ord(char) < 32 or ord(char) == 127 for char in selector)
            or (selector.isdecimal() and not 1 <= int(selector) <= 2_147_483_647)):
        raise ClientError("quest_blocked", "请输入正整数任务 ID 或精确任务名称。")

    require_management(bot_root(backend.root), "quest")
    state, character = quick_observe(backend)

    def validate() -> None:
        quick_observe(backend, original=state)

    supervisor = QuestSupervisor(backend.root, direct=True, identity_check=validate)
    try:
        validate()
        print("任务请求已受理，正在等待执行结果。", file=sys.stderr, flush=True)
        result = supervisor.process(
            QuestRequest(
                uuid.uuid4().hex, "web", selector, run_id=state["run_id"], character_id=character["id"],
                instance_id=state["instance_id"],
            )
        )
    except SupervisorError as error:
        raise ClientError("quest_unknown" if error.uncertain else "quest_blocked", error.message) from error
    if result.status != "success":
        raise ClientError("quest_" + result.status, str(result))
    return {"status": result.status, "message": str(result)}
