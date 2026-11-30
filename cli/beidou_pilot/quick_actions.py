"""Structured quest actions for the web console."""

import sys
import uuid

from .backend import Backend, ClientError, JsonObject
from .quest_supervisor import QuestRequest, QuestSupervisor, SupervisorError
from .quick_mailbox import quick_observe


def quick_quests(backend: Backend, instance_id: str, character_id: int) -> JsonObject:
    quick_observe(backend, instance_id, character_id)
    try:
        result = QuestSupervisor(backend.root, read_only=True).structured_list()
    except SupervisorError as error:
        raise ClientError("quest_list_failed", error.message) from error
    quick_observe(backend, instance_id, character_id)
    return result


def quick_quest(backend: Backend, instance_id: str, character_id: int, quest_id: int) -> JsonObject:
    def validate() -> None:
        quick_observe(backend, instance_id, character_id)

    validate()
    supervisor = QuestSupervisor(backend.root, direct=True, identity_check=validate)
    try:
        choices = supervisor.structured_list()
        if quest_id not in {item["id"] for key in ("accepted", "available") for item in choices[key]}:
            raise ClientError("quest_not_available", "该任务不在当前可选列表中，未执行。")
        validate()
        print("任务请求已受理，正在等待执行结果。", file=sys.stderr, flush=True)
        result = supervisor.process(QuestRequest(uuid.uuid4().hex, "web", str(quest_id)))
    except SupervisorError as error:
        raise ClientError("quest_unknown" if error.uncertain else "quest_blocked", error.message) from error
    if result.status != "success":
        raise ClientError("quest_" + result.status, str(result))
    return {"status": result.status, "message": str(result)}
