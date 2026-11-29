"""实例级长事务控制租约。"""

import json
import os
from pathlib import Path

from .errors import ClientError


TOKEN_ENV = "BEIDOU_CONTROL_LEASE_TOKEN"


def require_control_lease_owner(path: Path) -> None:
    """在短时命令锁内拒绝与活动长事务租约不匹配的写操作。"""
    try:
        lease = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return
    except (OSError, ValueError) as error:
        raise ClientError("input_busy", "客户端控制租约无法核验；只读命令仍可使用。") from error
    token = lease.get("token") if isinstance(lease, dict) else None
    if not isinstance(token, str) or not token or os.environ.get(TOKEN_ENV) != token:
        raise ClientError("input_busy", "任务编排器正在控制客户端；只读命令仍可使用。")
