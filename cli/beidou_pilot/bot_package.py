"""识别镜像内的 Agent 主控和执行体。"""

from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .bridge import BridgeScript


IMAGE_BOT_ROOT = Path("/opt/beidou-pilot/bot")
AGENT_SESSIONS = {
    "scheduler": ("agent_scheduler.lua", "lib.agent.scheduler"),
    "movement": ("agent_movement.lua", "lib.movement.executor"),
    "combat": ("agent_combat.lua", "lib.combat.executor"),
}


def is_bot_package(script: BridgeScript, root: Path) -> bool:
    return script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == root.as_posix()


def _bundled_marker(script: BridgeScript, name: str, root: Path) -> bool:
    if not is_bot_package(script, root):
        return False
    return any(module["name"] == name for module in script.get("modules", []))


def is_agent_manager(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, "lib.agent.manager", package_root)


def agent_executor_kind(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> str | None:
    # Runtime 列出所有传递依赖。主控引用调度代码不等于独立调度会话。
    if is_agent_manager(script, package_root):
        return None
    # 副本执行会话只在实际进场后存在，不列入启动时必须就绪的三个常驻会话。
    if _bundled_marker(script, "lib.kpq.run", package_root):
        return "kpq"
    if _bundled_marker(script, "lib.lpq.run", package_root):
        return "lpq"
    for kind, (_, marker) in AGENT_SESSIONS.items():
        if _bundled_marker(script, marker, package_root):
            return kind
    return None


def is_agent_executor(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return agent_executor_kind(script, package_root) is not None
