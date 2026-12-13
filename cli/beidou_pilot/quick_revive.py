"""Run a manual revive without taking input away from the companion Bot."""

import sys
import time
import uuid

from .backend import Backend, ClientError, JsonObject
from .bot_package import behavior_worker, is_agent_executor, is_agent_manager, is_bot_sidecar
from .quick_mailbox import bot_mailbox, publish_quick_command, quick_observe
from .recovery import revive


def quick_revive(backend: Backend, instance_id: str, character_id: int) -> JsonObject:
    from .cli import control

    queue = bot_mailbox(backend)
    with control(backend, "quick revive"):
        state, character = quick_observe(backend, instance_id, character_id)
        hp = character.get("hp")
        if type(hp) is not int or hp < 0:
            raise ClientError("character_unavailable", "无法确认当前角色的生命值，未尝试复活。")
        if hp != 0:
            raise ClientError("character_alive", "角色未死亡，无需复活。")

        active = [
            script
            for script in state.get("scripts", [])
            if script["status"] == "running" and not is_bot_sidecar(script)
        ]
        if not active:
            if any(
                script["status"] == "running" and (behavior_worker(script) is not None or is_agent_executor(script))
                for script in state.get("scripts", [])
            ):
                raise ClientError("input_busy", "待命会话仍在运行；未尝试直接复活。")
            result = revive(backend, expected_run=(instance_id, state["run_id"]))
            if result["status"] != "revived":
                raise ClientError("character_alive", "角色在提交前已恢复，未尝试复活。")
            return {"status": "revived", "message": "已确认当前角色复活。"}
        if len(active) != 1 or not (
            is_agent_manager(active[0])
            or any(module["name"] in ("lib.idle", "legacy.lib.idle") for module in active[0].get("modules", []))
        ):
            raise ClientError("input_busy", "已有其他活动脚本；未尝试复活。请先核对控制状态。")
        request_id = uuid.uuid4().hex
        publish_quick_command(queue, "revive", request_id, time.time_ns() // 1_000_000, active[0]["id"], character_id)

    print("复活请求已交给当前机器人，等待实际恢复确认。", file=sys.stderr, flush=True)
    deadline = time.monotonic() + 17
    while time.monotonic() < deadline:
        if (queue / "done" / request_id).is_file():
            return {"status": "revived", "message": "已确认当前角色复活。", "request_id": request_id}
        rejected = queue / "rejected" / request_id
        if rejected.is_file():
            reason = rejected.read_text(encoding="utf-8").strip().removeprefix("rejected=")
            raise ClientError(reason, f"复活未完成（{reason}）。请先核对角色状态，必要时用远程画面处理。")
        time.sleep(0.1)
    raise ClientError(
        "revive_not_confirmed", "复活请求结果未确认，请核对角色状态，不要重复提交。", {"request_id": request_id}
    )
