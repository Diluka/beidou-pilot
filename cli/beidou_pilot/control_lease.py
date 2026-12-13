"""实例级长事务控制租约。"""

from collections.abc import Iterator
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import uuid

from .errors import ClientError


TOKEN_ENV = "BEIDOU_CONTROL_LEASE_TOKEN"
CHARACTER_ENV = "BEIDOU_CONTROL_LEASE_CHARACTER_ID"


def maintenance_supported() -> bool:
    return os.environ.get("BEIDOU_WORKBENCH_ENV") in ("dev", "live")


def require_maintenance() -> None:
    if not maintenance_supported():
        raise ClientError("unsupported_capability", "宠物维护和补给操作需要明确的 dev 或 live 工作台分区。")


def require_workflow_character(character_id: int | None) -> None:
    """Keep a child command bound to the character that owns its workflow."""
    expected = os.environ.get(CHARACTER_ENV)
    if expected is not None and str(character_id) != expected:
        raise ClientError("character_changed", "当前角色已变化，未发布编排动作。")


def _fsync_directory(path: Path) -> None:
    directory = os.open(path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def atomic_write_text(path: Path, content: str) -> None:
    """Durably replace one small protocol file and its directory entry."""
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex}.tmp")
    try:
        with temporary.open("x", encoding="utf-8") as output:
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        _fsync_directory(path.parent)
    finally:
        temporary.unlink(missing_ok=True)


def durable_unlink(path: Path) -> None:
    path.unlink(missing_ok=True)
    _fsync_directory(path.parent)


@contextmanager
def hold_workflow_lock(path: Path) -> Iterator[None]:
    """Serialize long-running supervisors before they inspect or replace a lease."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ClientError("input_busy", "另一个长期编排正在控制客户端；本次请求未执行。") from error
        yield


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
