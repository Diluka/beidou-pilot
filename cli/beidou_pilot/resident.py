"""只监督本次运行实际提交的无限期主控，不从历史脚本推断启动意图。"""

import json
import os
from pathlib import Path
import sys

from .backend import Backend
from .bot_management import bot_root
from .bot_package import is_agent_manager
from .bridge import BridgeClient, BridgeSnapshot
from .control import control
from .control_lease import atomic_write_text, hold_workflow_lock
from .errors import ClientError
from .quick_mailbox import bound_character


RECORD = "bot-resident.json"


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


def record(backend: Backend, state: BridgeSnapshot, script_id: str) -> None:
    # 在发布前替换旧会话。即使等待受理时 CLI 被中断，也只能核对新 ID，不能再按旧失败重发。
    try:
        atomic_write_text(backend.runtime.run_dir / RECORD, json.dumps(_identity(backend, state, script_id)) + "\n")
    except OSError as error:
        raise ClientError("bot_resident_record_failed", "无法记录常驻会话，未发布主控。") from error


def request_restart(root: Path, run_id: str) -> None:
    atomic_write_text(root / "state/workflow-restart.request", run_id + "\n")


def recoverable(backend: Backend, state: BridgeSnapshot, package: Path) -> tuple[str, bool] | None:
    """返回本次常驻会话号和是否应重启客户端。"""
    # 正常交接（包括已消费唤醒但结果未知）只归原编排事务处理。短探针可能晚于主控结束。
    manager = next((s for s in reversed(state.get("scripts", [])) if is_agent_manager(s, package)), None)
    if not manager or not manager.get("id"):
        return None
    restart = manager["status"] == "completed" and manager.get("return_reason") == "dialog_blocked"
    if not restart and manager["status"] not in ("failed", "cancelled"):
        return None
    if manager.get("return_reason") in ("agent_handoff", "advance_handoff", "reward_handoff"):
        return None
    # 自备脚本的提交进程可能已退出，但桥还未取走它的命令。
    if (backend.paths.bridge / "command.txt").exists():
        return None
    root = bot_root(backend.root)
    if any((root / name).exists() for name in ("agent-operation.request", "advance.request", "reward.request")):
        return None
    try:
        recorded = json.loads((backend.runtime.run_dir / RECORD).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise ClientError("bot_resident_unavailable", "无法核实常驻会话，未恢复待命。") from error
    return (manager["id"], restart) if recorded == _identity(backend, state, manager["id"]) else None


def poll(root: Path) -> bool:
    from . import bot_start

    run = os.environ.get("RUN_ID")
    if not run or not (root / "runtime/runs" / run / RECORD).is_file():
        return False
    try:
        backend = Backend(root)
        bridge = BridgeClient(root)
        state = bridge.snapshot()
        recovery = recoverable(backend, state, bot_start.IMAGE_BOT_ROOT)
        if not recovery or bot_start._running_agent(state, check_handoff_in=bot_root(root)) is not None:
            return False
        previous, restart = recovery
        check_identity(backend, state)
        with hold_workflow_lock(root / "state/maple-workflow.lock"), control(backend, "resident"):
            if restart:
                # 关窗失败由主控决定。只消费本次常驻登记，不把旧目标交给新客户端。
                current = bridge.snapshot()
                check_identity(backend, current)
                if recoverable(backend, current, bot_start.IMAGE_BOT_ROOT) != recovery:
                    return False
                if bot_start._running_agent(current, check_handoff_in=bot_root(root)) is not None:
                    return False
                request_restart(root, run)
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
