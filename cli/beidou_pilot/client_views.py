"""CLI 和常驻服务共用的客户端只读投影。"""

from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import time
from typing import cast

from .backend import Backend, ClientError, JsonObject
from .rules import advancement


_READS = ThreadPoolExecutor(max_workers=1, thread_name_prefix="client-view")


def read(root: Path, view: Callable[[Backend], JsonObject], timeout: float = 10) -> JsonObject:
    """每次重新核对容器登记。只用于观察：超时后已开始的读取可能结束得更晚，结果丢弃。"""

    def observe() -> JsonObject:
        backend = Backend(root, os.environ.get("MAPLE_BACKEND", "beidou"), os.environ.get("MAPLE_INSTANCE", "default"))
        return view(backend)

    pending = _READS.submit(observe)
    try:
        return pending.result(timeout=timeout)
    except TimeoutError as error:
        pending.cancel()
        raise ClientError("query_timeout", "客户端查询超时。") from error
    except (OSError, ValueError, KeyError) as error:
        raise ClientError("query_unavailable", "客户端读数不可用。") from error


def manager_heartbeat(root: Path, manager: str) -> JsonObject:
    """主控就绪与当前活动必须依据同一个运行中的主控和新鲜心跳。"""
    heartbeat = json.loads((root / "state.json").read_text(encoding="utf-8"))
    if not isinstance(heartbeat, dict) or heartbeat.get("mode") != "agent":
        raise ClientError("state_invalid", "不是机器人主控心跳。")
    if heartbeat.get("session_id") != manager:
        raise ClientError("session_mismatch", "主控会话已变化。")
    stamp = heartbeat.get("ts_ms")
    if type(stamp) is not int or not 0 <= time.time_ns() // 1_000_000 - stamp <= 5000:
        raise ClientError("state_stale", "主控心跳已过期。")
    return heartbeat


def status(backend: Backend) -> JsonObject:
    stage = backend.read("stage")
    result: JsonObject = {
        "stage": stage["stage"],
        "running": stage["running"],
        "channel": stage.get("channel"),
        "character": stage.get("character"),
        "unavailable": stage.get("unavailable", []),
        "image": backend.runtime.image,
        "source_revision": backend.runtime.source_revision,
        "run_id": backend.runtime.run_id,
    }
    if stage["stage"] == "IN_GAME":
        state = backend.read("observe")
        result.update(
            character=state["character"],
            instance_id=state["instance_id"],
            native_values_valid=state["native_values_valid"],
            position=state["position"],
            map_id=state["map_id"],
            advancement=advancement(cast(JsonObject, state["character"])),
        )
    return result


def bridge_status(backend: Backend) -> JsonObject:
    from .bridge import BridgeClient

    return cast(JsonObject, BridgeClient(backend.root, backend.name, backend.instance).snapshot())


def shop_status(backend: Backend, *, groups: bool) -> JsonObject:
    from .control_lease import require_maintenance
    from .shop import read_shop

    if groups:
        require_maintenance()
    return read_shop(backend, include_recharges=groups, names=False)


def script_status(backend: Backend, session: str | None = None) -> JsonObject:
    from .bridge import BridgeSnapshot, script_by_id
    from .quick_mailbox import bound_character, command_receiver

    state = cast(BridgeSnapshot, bridge_status(backend))
    script = state.get("script")
    if session is not None:
        if not re.fullmatch(r"[0-9a-fA-F]{32}", session):
            raise ClientError("invalid_bridge_options", "--session须为script status中的32位脚本ID。")
        script = script_by_id(state, session)
        if script is None:
            raise ClientError("script_session_mismatch", "当前原生状态没有指定脚本会话。", {"script_id": session})
    try:
        character_id = bound_character(backend, state)["id"]
    except ClientError as error:
        if error.code not in ("bridge_identity_changed", "character_unavailable", "character_changed"):
            raise
        # 仍可诊断脚本和放键，但不能把无身份的现场交给投递端。
        character_id = None
    receiver = command_receiver(state, character_id) if character_id else None
    report: JsonObject = {
        "source": "client-native-bridge",
        "supported": "scripts" in state,
        "ready": state["ready"],
        "map_id": state.get("map_id"),
        "character_id": character_id,
        "command_session_id": receiver["id"] if receiver else None,
        "instance_id": state["instance_id"],
        "run_id": state["run_id"],
        "scene_generation": state.get("scene_generation"),
        "script": cast(JsonObject | None, script),
        "command": cast(JsonObject, state["command"]),
        "held_keys": state["held_keys"],
    }
    if "scripts" in state:
        report["scripts"] = cast(list[JsonObject], state["scripts"])
    if "observers" in state:
        report["observers"] = state["observers"]
    return report


def inspect(backend: Backend, kind: str, identifier: int | None = None) -> JsonObject:
    if kind == "character":
        return backend.read("observe")
    if kind == "inventory":
        return backend.inventory([1, 2, 3, 4, 5], equipped=True)
    if kind == "quests" and identifier is not None:
        return backend.read("quests", "--quest-id", str(identifier))
    return backend.read("character" if kind == "skills" else kind)
