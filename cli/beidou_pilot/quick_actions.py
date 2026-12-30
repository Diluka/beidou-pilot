"""Structured quest list for the web console."""

from .backend import Backend, ClientError, JsonObject
from .quest_supervisor import QuestSupervisor, SupervisorError
from .quick_mailbox import quick_observe


def quick_quests(backend: Backend) -> JsonObject:
    state, _ = quick_observe(backend)
    try:
        result = QuestSupervisor(backend.root, read_only=True).structured_list()
    except SupervisorError as error:
        raise ClientError("quest_list_failed", str(error)) from error
    quick_observe(backend, original=state)
    return result
