"""Location of the public Bot bundled with the GUI client."""

from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .bridge import BridgeScript


IMAGE_BOT_ROOT = Path("/opt/beidou-pilot/bot")


def is_growth_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return (
        script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == package_root.as_posix()
        and any(module["name"] == "lib.growth_resident" for module in script.get("modules", []))
    )


def is_survival_script(script: BridgeScript, package_root: Path = IMAGE_BOT_ROOT) -> bool:
    return (
        script.get("module_root", "").replace("\\", "/").removeprefix("Z:") == package_root.as_posix()
        and any(module["name"] == "lib.survival" for module in script.get("modules", []))
    )
