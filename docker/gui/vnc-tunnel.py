#!/usr/bin/env python3
"""把 docker exec 的分离标准流适配为 x11vnc inetd 所需的双向 socket。"""

import ctypes
import fcntl
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import threading
import time


DISPLAY_SOCKET = Path("/tmp/.X11-unix/X97")
MAX_RFB_FRAME = 1024 * 1024
CLEAN_CLOSE_DRAIN_SECONDS = 0.25
X11VNC_COMMAND = [
    "x11vnc",
    "-inetd",
    "-display",
    ":97",
    "-norc",
    "-nopw",
    "-q",
    "-xkb",
    "-norepeat",
    "-noclipboard",
]


class TunnelUnavailable(RuntimeError):
    """当前客户端状态不允许接管 GUI 输入。"""


def report(message: str) -> None:
    try:
        os.write(sys.stderr.fileno(), f"{message}\n".encode())
    except OSError:
        pass


def require_idle_bridge(root: Path, run_id: str) -> None:
    """锁内确认桥状态属于本次运行，且没有活动脚本或残留按键。"""
    try:
        state = json.loads((root / "runtime/bridge/state.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, UnicodeError) as error:
        raise TunnelUnavailable(f"无法读取当前桥状态：{error}") from error
    if not isinstance(state, dict) or state.get("run_id") != run_id:
        raise TunnelUnavailable("桥状态不属于当前 RUN_ID。")
    scripts = state.get("scripts")
    if scripts is None:
        legacy_script = state.get("script")
        scripts = [legacy_script] if isinstance(legacy_script, dict) else []
    command = state.get("command")
    held_keys = state.get("held_keys")
    if not isinstance(scripts, list) or not isinstance(command, dict) or not isinstance(held_keys, list):
        raise TunnelUnavailable("桥状态缺少有效的 scripts、command 或 held_keys。")
    terminal = {"idle", "completed", "cancelled", "failed", "rejected"}
    if any(
        not isinstance(script, dict)
        or script.get("status") not in terminal - {"idle"}
        or script.get("control_released") is not True
        for script in scripts
    ) or command.get("status") not in terminal:
        raise TunnelUnavailable("input_busy: 原生脚本或输入命令尚未释放控制权。")
    if held_keys:
        raise TunnelUnavailable("input_busy: 原生桥仍持有按键，不能接管 GUI 输入。")


def terminate(process: subprocess.Popen[bytes] | None) -> None:
    if process is not None and process.poll() is None:
        process.terminate()


def release_pressed_keys() -> None:
    """用 XTEST 释放 X 服务器当前仍标记为按下的全部键。"""
    if not DISPLAY_SOCKET.exists():
        return
    x11 = ctypes.CDLL("libX11.so.6")
    xtst = ctypes.CDLL("libXtst.so.6")
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XQueryKeymap.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    x11.XQueryKeymap.restype = ctypes.c_int
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
    xtst.XTestFakeKeyEvent.restype = ctypes.c_int
    display = x11.XOpenDisplay(os.environ.get("DISPLAY", ":97").encode())
    if not display:
        raise OSError("无法打开 X display")
    try:
        keymap = ctypes.create_string_buffer(32)
        if not x11.XQueryKeymap(display, keymap):
            raise OSError("XQueryKeymap 失败")
        for keycode in range(8, 256):
            if keymap.raw[keycode >> 3] & (1 << (keycode & 7)):
                if not xtst.XTestFakeKeyEvent(display, keycode, False, 0):
                    raise OSError(f"XTEST 未能释放 keycode {keycode}")
        x11.XSync(display, False)
    finally:
        x11.XCloseDisplay(display)


def release_mouse_buttons() -> None:
    failed = []
    for button in range(1, 10):
        result = subprocess.run(
            ["xdotool", "mouseup", str(button)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=sys.stderr,
            check=False,
        )
        if result.returncode:
            failed.append(button)
    if failed:
        raise OSError(f"未能确认释放鼠标按钮 {failed}")


def serve() -> int:
    root = Path(os.environ["CLIENT_ROOT"]).resolve()
    run_id = os.environ["RUN_ID"]
    lock_path = root / "state/maple-input.lock"
    process: subprocess.Popen[bytes] | None = None
    relay: socket.socket | None = None
    child_socket: socket.socket | None = None
    terminated_by = 0
    input_eof = threading.Event()
    input_released = threading.Event()
    stop_forwarding = threading.Event()
    forwarder: threading.Thread | None = None

    def release_input() -> None:
        if input_released.is_set():
            return
        release_pressed_keys()
        release_mouse_buttons()
        input_released.set()

    with lock_path.open("a+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise TunnelUnavailable("input_busy: 另一个 beidou-pilot 命令正在控制客户端。") from error
        lock.seek(0)
        lock.truncate()
        lock.write(json.dumps({"pid": os.getpid(), "command": "web remote"}).encode())
        lock.flush()

        def handle_signal(signum: int, _frame: object) -> None:
            nonlocal terminated_by
            terminated_by = signum
            stop_forwarding.set()
            terminate(process)
            if relay is not None:
                try:
                    relay.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

        previous_handler = signal.signal(signal.SIGTERM, handle_signal)
        try:
            require_idle_bridge(root, run_id)
            if terminated_by:
                return 128 + terminated_by
            child_socket, relay = socket.socketpair()
            process = subprocess.Popen(
                X11VNC_COMMAND,
                stdin=child_socket,
                stdout=child_socket,
                stderr=sys.stderr,
                close_fds=True,
            )
            child_socket.close()
            child_socket = None
            if terminated_by:
                terminate(process)

            def forward_input() -> None:
                def read_exact(length: int) -> bytes | None:
                    data = bytearray()
                    while len(data) < length:
                        chunk = os.read(sys.stdin.fileno(), length - len(data))
                        if not chunk:
                            return None
                        data.extend(chunk)
                    return bytes(data)

                try:
                    while not stop_forwarding.is_set():
                        header = read_exact(4)
                        if header is None:
                            report("vnc-tunnel: 控制端异常断开，保持输入锁。")
                            return
                        length = int.from_bytes(header, "big")
                        if length > MAX_RFB_FRAME:
                            report(f"vnc-tunnel: RFB 输入帧过大：{length}。保持输入锁。")
                            return
                        if length == 0:
                            input_eof.set()
                            time.sleep(CLEAN_CLOSE_DRAIN_SECONDS)
                            try:
                                relay.shutdown(socket.SHUT_WR)
                            except OSError:
                                pass
                            process.wait()
                            try:
                                relay.shutdown(socket.SHUT_RDWR)
                            except OSError:
                                pass
                            return
                        data = read_exact(length)
                        if data is None:
                            report("vnc-tunnel: RFB 输入帧不完整，保持输入锁。")
                            return
                        relay.sendall(data)
                except OSError as error:
                    report(f"vnc-tunnel: 输入转发失败，保持输入锁：{error}")

            forwarder = threading.Thread(target=forward_input, name="rfb-input", daemon=True)
            forwarder.start()
            output_open = True
            output_fd = sys.stdout.fileno()
            try:
                while data := relay.recv(65536):
                    if not output_open:
                        continue
                    try:
                        pending = memoryview(data)
                        while pending:
                            pending = pending[os.write(output_fd, pending):]
                    except OSError as error:
                        output_open = False
                        report(f"vnc-tunnel: 控制端输出已关闭，保持输入锁：{error}")
            except OSError:
                if not terminated_by and not input_eof.is_set() and process.poll() is None:
                    raise
            finally:
                stop_forwarding.set()
                if not input_eof.is_set():
                    terminate(process)

            if input_eof.is_set():
                return_code = process.wait()
            else:
                try:
                    return_code = process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    return_code = process.wait(timeout=3)
            if terminated_by:
                return 128 + terminated_by
            if input_eof.is_set():
                return 0
            return return_code if return_code >= 0 else 128 - return_code
        finally:
            stop_forwarding.set()
            if child_socket is not None:
                child_socket.close()
            if process is not None and not input_eof.is_set():
                terminate(process)
            if forwarder is not None:
                forwarder.join(timeout=1)
            if relay is not None:
                relay.close()
            if process is not None and process.poll() is None:
                if input_eof.is_set():
                    process.wait()
                else:
                    try:
                        process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=3)
            if process is not None:
                while not input_released.is_set():
                    try:
                        release_input()
                    except OSError as error:
                        report(f"vnc-tunnel: 输入释放失败，保持锁定：{error}")
                        if terminated_by:
                            break
                        time.sleep(1)
            signal.signal(signal.SIGTERM, previous_handler)


def main() -> int:
    try:
        return serve()
    except (KeyError, OSError, TunnelUnavailable) as error:
        report(f"vnc-tunnel: {error}")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
