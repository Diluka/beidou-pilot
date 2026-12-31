"""向当前唯一主控请求一轮补给，等到主控核对实际结果。"""

import sys
import time
import uuid

from .backend import Backend
from .errors import ClientError, JsonObject
from .quick_mailbox import bot_mailbox, publish_quick_command, queued, quick_observe, require_receiver
from .supply_supervisor import SupplyRequest, SupplySupervisor, SupplySupervisorError


def quick_supply(backend: Backend) -> JsonObject:
    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex

    def check_character() -> None:
        try:
            quick_observe(backend, original=state)
        except ClientError as error:
            raise SupplySupervisorError(error.message, uncertain=True) from error

    state, character = quick_observe(backend, inbox_only=True)
    receiver = require_receiver(state, character["id"])
    created_ms = time.time_ns() // 1_000_000
    request = SupplyRequest(request_id, "cli", created_ms, state["run_id"], state["instance_id"], character["id"])
    supervisor = SupplySupervisor(backend.root, consume_slots=False, character_check=check_character)
    try:
        supervisor._validate_request(request)
    except SupplySupervisorError as error:
        raise ClientError("supply_identity", error.message) from error
    publish_quick_command(queue, "supply", request_id, created_ms, receiver["id"], character["id"])
    if not state["ready"] or receiver["status"] == "completed":
        return queued(request_id)

    print("补给请求已提交，等待本轮补给结果。", file=sys.stderr, flush=True)
    try:
        fence = supervisor.await_result(request)
    except SupplySupervisorError as error:
        raise ClientError("supply_not_confirmed", error.message, {"request_id": request_id}) from error
    outcomes = {"agent:complete": "completed", "agent:partial_safe": "partial", "agent:partial_unsafe": "partial"}
    step = fence.get("step")
    if fence.get("status") == "completed" and step in ("agent:cancelled", "agent:superseded"):
        raise ClientError(step.removeprefix("agent:"), str(fence["message"]), {"request_id": request_id})
    if fence.get("status") == "completed" and isinstance(step, str) and step in outcomes:
        return {"status": outcomes[step], "message": str(fence["message"])}
    raise ClientError("supply_not_confirmed", str(fence.get("message") or "补给结果未确认。"), {"request_id": request_id})
