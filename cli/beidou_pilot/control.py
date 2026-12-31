"""CLI、服务请求与主控交接共用的实例输入锁。"""

from contextlib import contextmanager
import fcntl
import json
import os
import signal
from threading import current_thread, main_thread
from typing import Iterator

from .backend import Backend, ClientError
from .control_lease import require_control_lease_owner


@contextmanager
def control(backend: Backend, name: str) -> Iterator[None]:
    backend.paths.state_directory.mkdir(parents=True, exist_ok=True)
    path = backend.paths.input_lock
    with path.open("a+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ClientError("input_busy", "另一个beidou-pilot命令正在控制客户端；只读命令仍可使用。") from error
        require_control_lease_owner(
            getattr(backend.paths, "control_lease", backend.paths.state_directory / "maple-input.lease")
        )
        handle.seek(0)
        handle.truncate()
        json.dump({"pid": os.getpid(), "command": name}, handle)
        handle.flush()
        # CLI 主线程将宿主中断交给当前操作；服务请求线程不改变进程级信号处理。
        foreground = current_thread() is main_thread()
        if foreground:
            previous_handler = signal.signal(signal.SIGTERM, signal.default_int_handler)
        try:
            yield
        finally:
            if foreground:
                signal.signal(signal.SIGTERM, previous_handler)
            fcntl.flock(handle, fcntl.LOCK_UN)
