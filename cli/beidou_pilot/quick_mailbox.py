"""Current-character and atomic mailbox boundaries for Web quick actions."""

from collections.abc import Callable
import os
from pathlib import Path
import tempfile
from typing import Literal, Mapping

from .backend import Backend, ClientError, JsonObject
from .bot_package import is_agent_manager, is_agent_executor
from .bridge import BridgeScript
from .bot_management import bot_root
from .bridge import BridgeCharacter, BridgeClient, BridgeSnapshot


def bot_mailbox(backend: Backend) -> Path:
    # GUI runtime is per run, while Lua and the native chat bridge share the role's persistent mailbox.
    return bot_root(backend.root) / "queue"


def quick_observe(
    backend: Backend, *, original: BridgeSnapshot | None = None
) -> tuple[BridgeSnapshot, BridgeCharacter]:
    """从同一份新鲜桥快照取角色与会话；交接时仍须属于首次观察的进程。"""
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    if not state.get("instance_id") or (
        original is not None
        and (state["instance_id"] != original["instance_id"] or state["run_id"] != original["run_id"])
    ):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    character = state.get("character")
    if (
        state.get("ready") is not True
        or not isinstance(character, dict)
        or type(character.get("id")) is not int
        or not 0 < character["id"] < 2**31
    ):
        raise ClientError("character_unavailable", "无法确认当前角色读数，请刷新后核对。")
    if character["id"] != backend.runtime.character_id:
        raise ClientError("character_changed", "当前角色与工作台启动时绑定的角色不符，请核对运行状态。")
    return state, character


def command_receiver(state: BridgeSnapshot, character_id: int) -> BridgeScript | None:
    manager = None
    previous = None
    workers = False
    for script in state.get("scripts") or []:
        if script.get("status") == "running":
            if is_agent_executor(script):
                workers = True
            elif manager or not is_agent_manager(script):
                return None
            else:
                manager = script
        elif script.get("control_released") is not True:
            return None
        elif is_agent_manager(script):
            previous = script
    if manager or workers:
        return manager
    if not previous:
        return None
    handoff = previous.get("return_value")
    return (
        previous
        if (
            previous.get("status") == "completed"
            and previous.get("reason") == "script_returned"
            and previous.get("return_reason") in ("agent_handoff", "reward_handoff", "advance_handoff")
            and isinstance(handoff, dict)
            and handoff.get("command_handoff") is True
            and handoff.get("character_id") == character_id
        )
        else None
    )


def publish_quick_command(
    queue: Path,
    kind: Literal["supply", "revive", "stop", "move", "combat", "hunt", "follow", "status", "kpq"],
    request_id: str,
    created_ms: int,
    session_id: str,
    character_id: int,
    *,
    move_kind: str | None = None,
    target: str | None = None,
    ttl: int = 15,
    progress: Callable[[JsonObject], None] | None = None,
    extra: Mapping[str, str | int | float] | None = None,
) -> None:
    if not (queue / "done").is_dir() or not (queue / "rejected").is_dir():
        raise ClientError("mailbox_missing", "机器人邮箱不可用，未执行操作。")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=queue, prefix=".quick-", delete=False) as file:
        temporary = Path(file.name)
        file.write(
            f"id={request_id}\nkind={kind}\nttl={ttl}\nsource=web\ncreated_ms={created_ms}\n"
            f"session_id={session_id}\ncharacter_id={character_id}\n"
        )
        if move_kind is not None:
            file.write(f"move_kind={move_kind}\n")
        if target is not None:
            file.write(f"target={target}\n")
        for key, value in (extra or {}).items():
            if value is not None:
                file.write(f"{key}={value}\n")
    try:
        for slot in range(1, 9):
            try:
                os.link(temporary, queue / f"slot{slot}.cmd")
            except FileExistsError:
                continue
            if progress and kind in ("move", "combat", "hunt"):
                progress({"requestId": request_id})
            return
        raise ClientError("mailbox_full", "机器人邮箱已满，未执行操作。")
    finally:
        temporary.unlink()
