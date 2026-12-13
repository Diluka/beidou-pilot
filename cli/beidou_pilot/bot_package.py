"""Location of the public Bot bundled with the GUI client."""

from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .bridge import BridgeScript


IMAGE_BOT_ROOT = Path("/opt/beidou-pilot/bot")
LEGACY_ENTRY = Path("legacy/main.lua")
AGENT_SESSIONS = {
    "scheduler": ("agent_scheduler.lua", "lib.agent.scheduler"),
    "movement": ("agent_movement.lua", "lib.movement.executor"),
    "combat": ("agent_combat.lua", ("lib.combat.executor", "lib.combat_executor")),
}

# 旧行为主控与它的托管会话；新镜像把它们放在 legacy/ 下，旧镜像仍在包根。
# 模块标记同时接受两种布局，避免 CLI 与镜像版本错位时误判。
LEGACY_MAIN_MARKERS = ("legacy.lib.plugin_host", "lib.plugin_host", "legacy.lib.idle", "lib.idle")
SURVIVAL_MARKERS = ("legacy.lib.survival", "lib.survival")
GROWTH_MARKERS = ("legacy.lib.growth_resident", "lib.growth_resident")
PLUGIN_HOST_MARKERS = ("legacy.lib.plugin_host", "lib.plugin_host")
GROWTH_ADMISSION_MARKERS = ("legacy.lib.growth_admission", "lib.growth_admission")
BEHAVIOR_MARKERS = {
    kind: (f"legacy.lib.{kind}_resident", f"lib.{kind}_resident") for kind in ("idle", "navigate", "follow", "hunt")
}
BEHAVIOR_WORKERS = ("idle", "navigate", "follow", "hunt")
GROWTH_WORKERS = ("equipment", "ap", "sp")


def default_bot_entry(package: Path = IMAGE_BOT_ROOT) -> Path:
    agent_entry = package / "agent_main.lua"
    if agent_entry.is_file():
        return agent_entry
    return package / "main.lua"


def legacy_bot_entry(package: Path = IMAGE_BOT_ROOT) -> Path:
    entry = package / LEGACY_ENTRY
    if entry.is_file():
        return entry
    return package / "main.lua"


def _bundled_marker(script: BridgeScript, names: tuple[str, ...], root: Path) -> bool:
    if script.get("module_root", "").replace("\\", "/").removeprefix("Z:") != root.as_posix():
        return False
    modules = {module["name"] for module in script.get("modules", [])}
    return any(name in modules for name in names)


def is_agent_manager(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, ("lib.agent.manager",), package_root)


def agent_executor_kind(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> str | None:
    # Runtime 列出所有传递依赖。主控引用调度代码不等于独立调度会话。
    if is_agent_manager(script, package_root):
        return None
    for kind, (_entry, markers) in AGENT_SESSIONS.items():
        if _bundled_marker(script, (markers,) if isinstance(markers, str) else markers, package_root):
            return kind
    return None


def is_agent_executor(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return agent_executor_kind(script, package_root) is not None


def is_growth_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, GROWTH_MARKERS, package_root)


def is_survival_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, SURVIVAL_MARKERS, package_root)


def behavior_worker(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> str | None:
    return next(
        (kind for kind, markers in BEHAVIOR_MARKERS.items() if _bundled_marker(script, markers, package_root)),
        None,
    )


def is_plugin_sidecar(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    """Plugin-host 启动的非 legacy 调度会话（不是主控，也不是另一个 Bot）。"""
    return _bundled_marker(script, GROWTH_ADMISSION_MARKERS, package_root) and not _bundled_marker(
        script, PLUGIN_HOST_MARKERS, package_root
    )


def is_bot_sidecar(script: BridgeScript) -> bool:
    return (
        is_survival_script(script)
        or is_growth_script(script)
        or behavior_worker(script) is not None
        or is_plugin_sidecar(script)
        or is_agent_executor(script)
    )
