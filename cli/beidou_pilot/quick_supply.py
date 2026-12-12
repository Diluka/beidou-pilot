"""Submit one explicit supply request, including a verified automatic retreat."""

import json
import sys
import time
import uuid

from .backend import Backend
from .errors import ClientError, JsonObject
from .bot_package import behavior_worker, is_agent_manager, is_bot_sidecar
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

    arrived_session = None
    with control(backend, "quick supply"):
        state, _ = quick_observe(backend, expected_instance_id, expected_character_id)
        active = [
            script
            for script in state.get("scripts", [])
            if script["status"] == "running" and not is_bot_sidecar(script)
        ]
        created_ms = time.time_ns() // 1_000_000
        request = SupplyRequest(
            request_id, "cli", created_ms, state["run_id"], expected_instance_id, expected_character_id
        )
        supervisor = SupplySupervisor(
            backend.root, consume_slots=False, progress=progress, character_check=check_character
        )
        try:
            supervisor._validate_request(request)
        except SupplySupervisorError as error:
            raise ClientError("supply_identity", error.message) from error
        try:
            bot = json.loads((queue.parent / "state.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            bot = None
        if len(active) == 1 and is_agent_manager(active[0]):
            publish_quick_command(queue, "supply", request_id, created_ms, active[0]["id"], expected_character_id)
        elif active:
            if len(active) != 1 or not any(module["name"] == "lib.idle" for module in active[0].get("modules", [])):
                raise ClientError("input_busy", "其他脚本正在运行，未请求补给。")
            controller = active[0]["id"]
            retreat = (
                bot.get("supply_retreat") if isinstance(bot, dict) and bot.get("session_id") == controller else None
            )
            if (
                isinstance(retreat, dict)
                and retreat.get("status") == "arrived"
                and retreat.get("trigger") == "low"
                and retreat.get("request_id") is None
                and isinstance(retreat.get("handoff_id"), str)
            ):
                arrived_session = controller
            else:
                publish_quick_command(queue, "supply", request_id, created_ms, controller, expected_character_id)
        else:
            if any(
                script["status"] == "running" and behavior_worker(script) is not None
                for script in state.get("scripts", [])
            ):
                raise ClientError("input_busy", "待命会话仍在运行；未尝试直接补给。")
            # The last Bot state identifies the handoff, not a live mailbox consumer.
            # Native session history and the cycle still have to prove it belongs here.
            session_id = bot.get("session_id") if isinstance(bot, dict) else None
            for script in state.get("scripts", []):
                if (
                    script["id"] == session_id
                    and script["status"] == "completed"
                    and script["control_released"]
                    and not state["held_keys"]
                    and any(module["name"] == "lib.idle" for module in script.get("modules", []))
                ):
                    arrived_session = script["id"]
                    break
            if arrived_session is None:
                raise ClientError("supply_handoff_unavailable", "机器人未运行，也没有可确认的撤退交接；未执行补给。")

    if arrived_session is None:
        progress("补给请求已提交，等待本轮补给结果。")
    try:
        if arrived_session is None:
            supervisor._process(None, None, request)
        else:
            supervisor._process(None, None, request, arrived_session=arrived_session)
        fence = supervisor._read_fence(request)
    except SupplySupervisorError as error:
        raise ClientError("supply_not_confirmed", error.message, {"request_id": request_id}) from error
    outcomes = {
        "already-full": "already_full",
        "agent:complete": "completed",
        "agent:partial_safe": "partial",
        "agent:partial_unsafe": "partial",
        "cycle:resume_requested": "completed",
        "cycle:partial_resumed": "partial",
    }
    if fence and fence.get("status") == "completed" and str(fence.get("step")) in outcomes:
        return {"status": outcomes[str(fence["step"])], "message": str(fence["message"])}
    message = str(fence.get("message") or "补给结果未确认。") if fence else "补给结果未确认。"
    raise ClientError("supply_not_confirmed", message, {"request_id": request_id})
