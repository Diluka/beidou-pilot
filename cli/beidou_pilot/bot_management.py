"""不经过主控的快捷操作在交接和提交前核对工作台托管开关。"""

import os
from pathlib import Path

from .errors import ClientError


def bot_root(client_root: Path) -> Path:
    return Path(os.environ["BEIDOU_BOT_ROOT"]) if "BEIDOU_BOT_ROOT" in os.environ else client_root / "bot"


def require_management(root: Path, *modules: str) -> None:
    try:
        lines = (root / "management.state").read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        lines = []
    except (OSError, UnicodeError) as error:
        raise ClientError("management_unavailable", "无法读取工作台托管配置，未执行操作。") from error
    values = dict(line.split("=", 1) for line in lines if "=" in line)
    for module in modules:
        key = "manage_" + module
        if values.get(key) != "1":
            raise ClientError("management_disabled", f"工作台已关闭 {key} 托管，未执行操作。")
