"""Location of the public Bot bundled with the GUI client."""

from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .bridge import BridgeScript


IMAGE_BOT_ROOT = Path("/opt/beidou-pilot/bot")


def _bundled_marker(script: BridgeScript, name: str, root: Path) -> bool:
    return script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == root.as_posix() and any(
        module["name"] == name for module in script.get("modules", [])
    )


def is_growth_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, "lib.growth_resident", package_root)


def is_survival_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return _bundled_marker(script, "lib.survival", package_root)


BEHAVIOR_WORKERS = ("idle", "navigate", "follow", "hunt")
GROWTH_WORKERS = ("equipment", "ap", "sp")


def behavior_worker(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> str | None:
    return next(
        (kind for kind in BEHAVIOR_WORKERS if _bundled_marker(script, f"lib.{kind}_resident", package_root)), None
    )


def is_plugin_sidecar(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    """Plugin-host 启动的非 legacy 调度会话（不是主控，也不是另一个 Bot）。"""
    return _bundled_marker(script, "lib.growth_admission", package_root) and not _bundled_marker(
        script, "lib.plugin_host", package_root
    )


def is_bot_sidecar(script: BridgeScript) -> bool:
    return (
        is_survival_script(script)
        or is_growth_script(script)
        or behavior_worker(script) is not None
        or is_plugin_sidecar(script)
    )
