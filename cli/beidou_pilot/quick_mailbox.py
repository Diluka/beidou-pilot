"""Current-character and atomic mailbox boundaries for Web quick actions."""

from collections.abc import Callable
import fcntl
import json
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


def bound_character(backend: Backend, state: BridgeSnapshot) -> BridgeCharacter:
    """命令收件与状态投影使用同一运行身份，不从地图就绪与否推断角色。"""
    if not state.get("instance_id") or state["run_id"] != backend.runtime.run_id:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    character = state.get("character")
    if (
        not isinstance(character, dict)
        or type(character.get("id")) is not int
        or not 0 < character["id"] < 2**31
    ):
        raise ClientError("character_unavailable", "无法确认当前角色读数，请刷新后核对。")
    if character["id"] != backend.runtime.character_id:
        raise ClientError("character_changed", "当前角色与工作台启动时绑定的角色不符，请核对运行状态。")
    return character


def quick_observe(
    backend: Backend, *, original: BridgeSnapshot | None = None, inbox_only: bool = False,
) -> tuple[BridgeSnapshot, BridgeCharacter]:
    """从同一份新鲜桥快照取角色与会话；交接时仍须属于首次观察的进程。"""
    state = BridgeClient(backend.root, backend.name, backend.instance).snapshot()
    if original is not None and (
        state["instance_id"] != original["instance_id"] or state["run_id"] != original["run_id"]
    ):
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    character = bound_character(backend, state)
    if not inbox_only and state.get("ready") is not True:
        raise ClientError("character_unavailable", "无法确认当前角色读数，请刷新后核对。")
    return state, character


def handoff_active(backend: Backend, state: BridgeSnapshot, receiver: BridgeScript) -> bool:
    """主控先发布唤醒再退出；监督器先取得工作流锁和同一会话租约再消费唤醒。"""
    reason = str(receiver["return_reason"])
    sender = "agent-operation" if reason == "agent_handoff" else reason.removesuffix("_handoff")
    session = receiver["id"]
    try:
        try:
            with (bot_root(backend.root) / f"{sender}.request").open("rb") as wake:
                return wake.read(35) in ((session + "\n").encode(), (session + "\r\n").encode())
        except FileNotFoundError:
            pass
        with (backend.root / "state/maple-workflow.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                lease = json.loads(backend.paths.control_lease.read_text(encoding="utf-8"))
                return (
                    isinstance(lease, dict)
                    and lease.get("owner") == "supply"
                    and lease.get("sender") == sender
                    and lease.get("session_id") == lease.get("request_id") == session
                    and lease.get("instance_id") == state["instance_id"]
                    and lease.get("run_id") == state["run_id"]
                    and isinstance(lease.get("token"), str)
                    and bool(lease["token"])
                )
    except (OSError, ValueError):
        return False
    return False


def _retains_inbox(previous: BridgeScript, character_id: int) -> bool:
    handoff = previous.get("return_value")
    reason = previous.get("return_reason")
    return (
        previous["status"] == "completed" and previous.get("reason") == "script_returned"
        and previous.get("control_released") is True and previous.get("error") is None
        and reason in ("agent_handoff", "reward_handoff", "advance_handoff")
        and isinstance(handoff, dict) and handoff.get("done") is True and handoff.get("command_handoff") is True
        and type(handoff.get("character_id")) is int and handoff["character_id"] == character_id
        and (reason == "agent_handoff" or handoff.get("session") == previous["id"])
    )


def command_receiver(state: BridgeSnapshot, character_id: int) -> BridgeScript | None:
    """只认唯一主控，或最后一次正常退出且明确保留收件权的交接。"""
    manager = previous = None
    workers = single = False
    for script in state.get("scripts") or []:
        if script["status"] != "running":
            if script.get("control_released") is not True:
                return None
            if is_agent_manager(script):
                previous = script
        elif script.get("error") is not None:
            return None
        elif is_agent_executor(script):
            workers = True
        elif is_agent_manager(script) and not manager:
            manager = script
        elif not single and "module_root" not in script and "modules" not in script:
            single = True
        else:
            return None
    if manager or workers:
        return None if single else manager
    if not previous or not _retains_inbox(previous, character_id):
        return None
    if single:
        # 配药短脚本本身不收件，仍投给明确交接宠物药栏的前驱主控。
        match previous["return_value"]:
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


def check_handoff(backend: Backend, state: BridgeSnapshot, receiver: BridgeScript) -> None:
    if receiver["status"] == "completed" and not handoff_active(backend, state, receiver):
        raise ClientError("input_busy", "无法确认本次交接仍有接替者，未提交指令。")


def check_receiver(
    backend: Backend, state: BridgeSnapshot, final: BridgeSnapshot, session_id: str, character_id: int, map_id: int | None,
) -> BridgeScript:
    current = require_receiver(final, character_id)
    if final["instance_id"] != state["instance_id"] or final["run_id"] != state["run_id"]:
        raise ClientError("bridge_identity_changed", "运行实例已变化，请刷新后再试。")
    actor = final.get("character")
    if not actor or type(actor.get("id")) is not int or actor["id"] != character_id:
        raise ClientError("character_changed", "当前角色已变化，请刷新后再试。")
    if map_id is not None and (
        not final["ready"] or state["map_id"] != map_id or final["map_id"] != map_id
        or final["scene_generation"] != state["scene_generation"]
    ):
        raise ClientError("map_changed", "当前地图已变化或尚未就绪，未提交指令。")
    if current["id"] != session_id:
        # 两次采样间发生交接仍绑定原会话，只有明确继承该前驱的新主控能接收。
        previous = next((s for s in reversed(final["scripts"]) if s is not current and is_agent_manager(s)), None)
        if (
            current["status"] != "running" or not previous or previous["id"] != session_id
            or not _retains_inbox(previous, character_id)
        ):
            raise ClientError("input_busy", "机器人会话已变化，未提交指令。")
        return previous
    check_handoff(backend, final, current)
    return current


def queued(request_id: str) -> JsonObject:
    return {"status": "queued", "request_id": request_id, "message": "指令已排队，尚未确认执行，请勿重复提交。"}


def publish_quick_command(
    queue: Path,
    kind: Literal["supply", "revive", "stop", "move", "combat", "hunt", "follow", "status", "kpq", "lpq", "gacha"],
    request_id: str,
    created_ms: int,
    session_id: str,
    character_id: int,
    *,
    move_kind: str | None = None,
    target: str | None = None,
    ttl: int = 300,
    progress: Callable[[JsonObject], None] | None = None,
    extra: Mapping[str, str | int | float] | None = None,
) -> None:
    if not (queue / "done").is_dir() or not (queue / "rejected").is_dir():
        raise ClientError("mailbox_missing", "机器人邮箱不可用，未执行操作。")
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=queue, prefix=".quick-", delete=False) as file:
        temporary = Path(file.name)
        if kind == "revive":
            ttl = 15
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
        # 只在全部槽位都未写入时短等；发布成功后绝不重投。
        for attempt in range(1 if kind == "revive" else 31):
            if attempt:
                time.sleep(0.05)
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
