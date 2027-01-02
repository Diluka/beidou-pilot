"""只监督本次运行明确登记的首次启动和无限期主控，不从历史脚本推断启动意图。"""

import json
import os
from pathlib import Path
import sys
import time

from . import workflow_restart
from .backend import Backend
from .bot_management import bot_root
from .bot_package import is_agent_manager, is_bot_package
from .bridge import BridgeClient, BridgeSnapshot
from .control import control
from .control_lease import atomic_write_text, hold_workflow_lock
from .errors import ClientError
from .quick_mailbox import bound_character


RECORD = "bot-resident.json"
PENDING_START = "bot-autostart.pending"
INIT_RETRY_SECONDS = 5


def check_identity(backend: Backend, state: BridgeSnapshot) -> None:
    if not state.get("ready") or not state.get("character") or state.get("map_id") is None:
        raise ClientError("bridge_not_ready", "无法确认入图角色，未启动主控。")
    bound_character(backend, state)


def _identity(backend: Backend, state: BridgeSnapshot, script_id: str) -> dict[str, str | int | None]:
    return {
        "run_id": state["run_id"],
        "instance_id": state["instance_id"],
        "character_id": backend.runtime.character_id,
        "script_id": script_id,
    }


def record(backend: Backend, state: BridgeSnapshot, script_id: str, *, rejected_command: str | None = None) -> None:
    # 在发布前替换旧会话。即使等待受理时 CLI 被中断，也只能核对新 ID，不能再按旧失败重发。
    identity = _identity(backend, state, script_id)
    if rejected_command:
        identity["rejected_command"] = rejected_command
    try:
        atomic_write_text(backend.runtime.run_dir / RECORD, json.dumps(identity) + "\n")
    except OSError as error:
        raise ClientError("bot_resident_record_failed", "无法记录常驻会话，未发布主控。") from error


def request_restart(root: Path, run_id: str, session: str, character_id: int | None, hunt: object) -> None:
    offer = root / workflow_restart.OFFER
    if workflow_restart.valid_hunt(hunt, character_id):
        atomic_write_text(offer, json.dumps({"run_id": run_id, "session": session, "restart_hunt": hunt}) + "\n")
    else:
        offer.unlink(missing_ok=True)
    atomic_write_text(root / "state/workflow-restart.request", run_id + "\n")


def recoverable(backend: Backend, state: BridgeSnapshot, package: Path) -> tuple[str, bool] | None:
    """返回本次常驻会话号和是否应重启客户端。"""
    # 正常交接（包括已消费唤醒但结果未知）只归原编排事务处理。短探针可能晚于主控结束。
    registration = backend.runtime.run_dir / RECORD
    try:
        recorded = json.loads(registration.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ClientError("bot_resident_unavailable", "无法核实常驻会话，未恢复待命。") from error
    if not isinstance(recorded, dict) or not (script_id := recorded.get("script_id")):
        return None
    rejected = recorded.pop("rejected_command", None)
    if recorded != _identity(backend, state, script_id):
        return None
    # 自备脚本的提交进程可能已退出，但桥还未取走它的命令。
    if (backend.paths.bridge / "command.txt").exists():
        return None
    root = bot_root(backend.root)
    if any((root / name).exists() for name in ("agent-operation.request", "advance.request", "reward.request")):
        return None
    if rejected:
        # 取令时已换图或没有就绪帧。桥明确拒收了本次命令，没有创建会话。
        if state["command"] != {"id": rejected, "status": "rejected", "reason": "invalid_or_stale_command"}:
            return None
        return script_id, False
    for manager in reversed(state.get("scripts", [])):
        # 初始化可能还没有加载主控模块。只允许登记的拒绝会话补位，不把被拒的子脚本当主控。
        if is_agent_manager(manager, package) or (
            manager["id"] == script_id and manager["status"] == "rejected" and is_bot_package(manager, package)
        ):
            break
    else:
        return None
    if manager["id"] != script_id or manager.get("control_released") is not True:
        return None
    restart = manager["status"] == "completed" and manager.get("return_reason") == "dialog_blocked"
    if manager["status"] == "rejected":
        tick = manager.get("tick")
        if (
            manager.get("reason") != "tick_overrun"
            or not isinstance(tick, dict)
            or tick.get("index") != 0
            # 每次发布前都会更新登记，连续初始化超限也不随监督器频繁重发。
            or time.time() - registration.stat().st_mtime < INIT_RETRY_SECONDS
        ):
            return None
    elif not restart and manager["status"] not in ("failed", "cancelled"):
        return None
    if manager.get("return_reason") in ("agent_handoff", "advance_handoff", "reward_handoff"):
        return None
    return script_id, restart


def poll(root: Path) -> bool:
    from . import bot_start

    run = os.environ.get("RUN_ID")
    if not run:
        return False
    directory = root / "runtime/runs" / run
    pending = directory / PENDING_START
    initial = not (directory / RECORD).is_file()
    if initial and not pending.is_file():
        return False
    try:
        backend = Backend(root)
        bridge = BridgeClient(root)
        state = bridge.snapshot()
        if initial:
            check_identity(backend, state)
            with hold_workflow_lock(root / "state/maple-workflow.lock"), control(backend, "resident"):
                if (directory / RECORD).exists() or (backend.paths.bridge / "command.txt").exists():
                    return False
                if bot_start._running_agent(state, check_handoff_in=bot_root(root)) is not None:
                    return False
                pending.unlink()
                bot_start.autostart_manager(backend)
                return True
        recovery = recoverable(backend, state, bot_start.IMAGE_BOT_ROOT)
        if not recovery or bot_start._running_agent(state, check_handoff_in=bot_root(root)) is not None:
            return False
        previous, restart = recovery
        check_identity(backend, state)
        with hold_workflow_lock(root / "state/maple-workflow.lock"), control(backend, "resident"):
            if restart:
                # 只认锁内重新确认的本次常驻终态，不能从旧作业或心跳补全猎令。
                current = bridge.snapshot()
                check_identity(backend, current)
                if recoverable(backend, current, bot_start.IMAGE_BOT_ROOT) != recovery:
                    return False
                if bot_start._running_agent(current, check_handoff_in=bot_root(root)) is not None:
                    return False
                manager = next(s for s in current["scripts"] if s["id"] == previous)
                result = manager.get("return_value")
                hunt = None
                if manager.get("reason") == "script_returned" and isinstance(result, dict) and result.get("done") is True:
                    hunt = result.get("restart_hunt")
                request_restart(root, run, previous, backend.runtime.character_id, hunt)
                (backend.runtime.run_dir / RECORD).unlink()
                print("遗留对话无法关闭，已请求重启当前客户端。", file=sys.stderr, flush=True)
                return True
            report = bot_start._start_default_bot(backend, None, recover=previous)
    except ClientError as error:
        if error.code not in (
            "bridge_not_ready",
            "bridge_unavailable",
            "bridge_session_unavailable",
            "stale_bridge_state",
            "bot_orphan_sessions",
            "input_busy",
        ):
            print(f"常驻主控未恢复：{error.code}", file=sys.stderr, flush=True)
        return False
    except OSError as error:
        print(f"常驻主控未恢复：{error}", file=sys.stderr, flush=True)
        return False
    if report.get("reused") or report.get("status") != "running":
        return False
    print(f"主控已恢复待命：{previous} -> {report['script_id']}", file=sys.stderr, flush=True)
    return True
