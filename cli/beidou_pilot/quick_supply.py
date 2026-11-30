"""Submit one explicit supply request through the companion Bot mailbox."""

import sys
import time
import uuid

from .backend import Backend
from .errors import ClientError, JsonObject
from .quick_mailbox import bot_mailbox, publish_quick_command, quick_observe
from .supply_supervisor import SupplyRequest, SupplySupervisor, SupplySupervisorError


def quick_supply(backend: Backend, expected_instance_id: str, expected_character_id: int) -> JsonObject:
    from .cli import control

    queue = bot_mailbox(backend)
    request_id = uuid.uuid4().hex

    def check_character() -> None:
        try:
            quick_observe(backend, expected_instance_id, expected_character_id)
        except ClientError as error:
            raise SupplySupervisorError(error.message, uncertain=True) from error

    def progress(message: str) -> None:
        print(message, file=sys.stderr, flush=True)

    with control(backend, "quick supply"):
        state, _ = quick_observe(backend, expected_instance_id, expected_character_id)
        active = [script for script in state.get("scripts", []) if script["status"] == "running"]
        if len(active) != 1 or not any(module["name"] == "lib.idle" for module in active[0].get("modules", [])):
            raise ClientError("input_busy", "没有唯一活动机器人，未请求补给。")
        created_ms = time.time_ns() // 1_000_000
        request = SupplyRequest(request_id, "cli", created_ms, state["run_id"], expected_instance_id)
        supervisor = SupplySupervisor(
            backend.root, consume_slots=False, progress=progress, character_check=check_character
        )
        try:
            supervisor._validate_request(request)
        except SupplySupervisorError as error:
            raise ClientError("supply_identity", error.message) from error
        publish_quick_command(queue, "supply", request_id, created_ms, active[0]["id"], expected_character_id)

    print("补给请求已提交，等待安全撤退与购买确认。", file=sys.stderr, flush=True)
    try:
        supervisor._process(None, None, request)
        fence = supervisor._read_fence(request)
    except SupplySupervisorError as error:
        raise ClientError("supply_not_confirmed", error.message, {"request_id": request_id}) from error
    outcomes = {
        "already-full": "already_full",
        "cycle:resume_requested": "completed",
        "cycle:partial_resumed": "partial",
    }
    if fence and fence.get("status") == "completed" and str(fence.get("step")) in outcomes:
        return {"status": outcomes[str(fence["step"])], "message": str(fence["message"])}
    message = str(fence.get("message") or "补给结果未确认。") if fence else "补给结果未确认。"
    raise ClientError("supply_not_confirmed", message, {"request_id": request_id})
