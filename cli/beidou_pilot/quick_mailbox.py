"""Current-character and atomic mailbox boundaries for Web quick actions."""

import os
from pathlib import Path
import tempfile
from typing import Literal, Mapping

from .backend import Backend, ClientError, JsonObject
from .bridge import BridgeClient, BridgeSnapshot


def bot_mailbox(backend: Backend) -> Path:
    # GUI runtime is per run, while Lua and the native chat bridge share the role's persistent mailbox.
    root = Path(os.environ["BEIDOU_BOT_ROOT"]) if "BEIDOU_BOT_ROOT" in os.environ else backend.root / "bot"
    return root / "queue"


def quick_observe(backend: Backend, instance_id: str, character_id: int) -> tuple[BridgeSnapshot, JsonObject]:
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    if state["instance_id"] != instance_id:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    observed = backend.read("observe")
    if observed.get("instance_id") != instance_id:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    character = observed.get("character")
    if not isinstance(character, dict) or observed.get("native_values_valid") is not True:
        raise ClientError("character_unavailable", "无法确认当前角色读数，未执行操作。")
    if character.get("id") != character_id:
        raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
    return state, character


def publish_quick_command(
    queue: Path, kind: Literal["supply", "revive", "stop", "move", "combat", "hunt"], request_id: str,
    created_ms: int, session_id: str,
    character_id: int, *, move_kind: str | None = None, target: str | None = None, route_path: str | None = None,
    extra: Mapping[str, str | int | float] | None = None,
) -> None:
    if not (queue / "done").is_dir() or not (queue / "rejected").is_dir():
        raise ClientError("mailbox_missing", "机器人邮箱不可用，未执行操作。")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=queue, prefix=".quick-", delete=False) as file:
        temporary = Path(file.name)
        file.write(
            f"id={request_id}\nkind={kind}\nttl=15\nsource=cli\ncreated_ms={created_ms}\n"
            f"session_id={session_id}\ncharacter_id={character_id}\n"
        )
        if move_kind is not None:
            file.write(f"move_kind={move_kind}\ntarget={target}\n")
            if route_path is not None:
                file.write(f"route_path={route_path}\n")
        for key, value in (extra or {}).items():
            if value is not None:
                file.write(f"{key}={value}\n")
    try:
        for slot in range(1, 9):
            try:
                os.link(temporary, queue / f"slot{slot}.cmd")
            except FileExistsError:
                continue
            return
        raise ClientError("mailbox_full", "机器人邮箱已满，未执行操作。")
    finally:
        temporary.unlink()
