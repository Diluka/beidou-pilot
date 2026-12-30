"""Current-character and atomic mailbox boundaries for Web quick actions."""

import os
from pathlib import Path
import tempfile
import time
from typing import Literal, Mapping

from .backend import Backend, ClientError, JsonObject
from .bot_management import bot_root
from .bot_package import is_agent_executor, is_agent_manager
from .bridge import BridgeCharacter, BridgeClient, BridgeScript, BridgeSnapshot


def bot_mailbox(backend: Backend) -> Path:
    # GUI runtime is per run, while Lua and the native chat bridge share the role's persistent mailbox.
    return bot_root(backend.root) / "queue"


def quick_observe(
    backend: Backend, *, original: BridgeSnapshot | None = None, inbox_only: bool = False,
) -> tuple[BridgeSnapshot, BridgeCharacter]:
    """从同一份新鲜桥快照取角色与会话；交接时仍须属于首次观察的进程。"""
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    if not state.get("instance_id") or (inbox_only and state["run_id"] != backend.runtime.run_id) or (
        original and (state["instance_id"] != original["instance_id"] or state["run_id"] != original["run_id"])
    ):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    character = state.get("character")
    if (
        (not inbox_only and not state["ready"])
        or not isinstance(character, dict)
        or type(character.get("id")) is not int
        or not 0 < character["id"] < 2**31
    ):
        raise ClientError("character_unavailable", "无法确认当前角色读数，请刷新后核对。")
    if character["id"] != backend.runtime.character_id:
        raise ClientError("character_changed", "当前角色与工作台启动时绑定的角色不符，请核对运行状态。")
    return state, character


def _retains_inbox(previous: BridgeScript, character_id: int) -> bool:
    handoff = previous.get("return_value")
    reason = previous.get("return_reason")
    return (
        previous.get("status") == "completed" and previous.get("reason") == "script_returned"
        and previous.get("control_released") is True and previous.get("error") is None
        and reason in ("agent_handoff", "reward_handoff", "advance_handoff")
        and isinstance(handoff, dict) and handoff.get("done") is True and handoff.get("command_handoff") is True
        and type(handoff.get("character_id")) is int and handoff["character_id"] == character_id
        and (reason == "agent_handoff" or handoff.get("session") == previous["id"])
    )


def command_receiver(state: BridgeSnapshot, character_id: int) -> BridgeScript | None:
    """只认唯一活动主控，或本轮最后正常交接、明确保留收件权的主控。"""
    manager = previous = None
    workers = single = False
    for script in state.get("scripts") or []:
        if script["status"] == "running":
            if "module_root" not in script and "modules" not in script and not single:
                single = True
            elif is_agent_executor(script):
                workers = True
            elif manager or not is_agent_manager(script) or script.get("error") is not None:
                return None
            else:
                manager = script
        elif script.get("control_released") is not True:
            return None
        elif is_agent_manager(script):
            previous = script
    if manager or workers or not previous:
        return None if single else manager
    if not _retains_inbox(previous, character_id):
        return None
    if single:
        # 配药使用三秒单文件脚本，收件方仍是交接主控，绝不把短脚本当主控。
        match previous.get("return_value"):
            case {"operation": {"kind": "pet_hp" | "pet_mp"}, "resume": {"kind": "potion"}}:
                return previous
            case _:
                return None
    return previous


def require_receiver(state: BridgeSnapshot, character_id: int) -> BridgeScript:
    receiver = command_receiver(state, character_id)
    if not receiver:
        raise ClientError("input_busy", "没有可确认的唯一 Agent 主控或交接，未提交指令。")
    return receiver


def check_receiver(
    state: BridgeSnapshot, final: BridgeSnapshot, receiver: BridgeScript, character_id: int, map_id: int,
) -> BridgeScript:
    current = require_receiver(final, character_id)
    if current["id"] != receiver["id"]:
        # 两次采样间刚刚交接，仍投给原会话；只有带其接力身份的主控才可接收。
        previous = next((s for s in final["scripts"] if s["id"] == receiver["id"]), None)
        if not previous or not _retains_inbox(previous, character_id):
            raise ClientError("input_busy", "机器人会话已变化，未提交指令。")
        current = previous
    if final["instance_id"] != state["instance_id"] or final["run_id"] != state["run_id"]:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    if not final["character"] or final["character"]["id"] != character_id:
        raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
    if (not final["ready"] or state["map_id"] != map_id or final["map_id"] != map_id
            or final["scene_generation"] != state["scene_generation"]):
        raise ClientError("map_changed", "当前地图已变化或尚未就绪，未提交指令。")
    return current


def queued(request_id: str) -> JsonObject:
    return {"status": "queued", "request_id": request_id, "message": "指令已排队，尚未确认执行，请勿重复提交。"}


def publish_quick_command(
    queue: Path, kind: Literal["supply", "revive", "stop", "move", "combat", "hunt"], request_id: str,
    created_ms: int, session_id: str,
    character_id: int, *, move_kind: str | None = None, target: str | None = None,
    extra: Mapping[str, str | int | float] | None = None,
) -> None:
    if not (queue / "done").is_dir() or not (queue / "rejected").is_dir():
        raise ClientError("mailbox_missing", "机器人邮箱不可用，未执行操作。")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=queue, prefix=".quick-", delete=False) as file:
        temporary = Path(file.name)
        ttl = 15 if kind == "revive" else 300
        file.write(
            f"id={request_id}\nkind={kind}\nttl={ttl}\nsource=cli\ncreated_ms={created_ms}\n"
            f"session_id={session_id}\ncharacter_id={character_id}\n"
        )
        if move_kind is not None:
            file.write(f"move_kind={move_kind}\ntarget={target}\n")
        for key, value in (extra or {}).items():
            if value is not None:
                file.write(f"{key}={value}\n")
    try:
        for attempt in range(31):
            if attempt:
                time.sleep(0.05)
            for slot in range(1, 9):
                try:
                    os.link(temporary, queue / f"slot{slot}.cmd")
                except FileExistsError:
                    continue
                return
        raise ClientError("mailbox_full", "机器人邮箱已满，未执行操作。")
    finally:
        temporary.unlink()
