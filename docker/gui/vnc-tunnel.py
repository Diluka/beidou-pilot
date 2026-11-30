#!/usr/bin/env python3
"""把 docker exec 的分离标准流适配为 x11vnc inetd 所需的双向 socket。"""

import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time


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


def report(message: str) -> None:
    try:
        os.write(sys.stderr.fileno(), f"{message}\n".encode())
    except OSError:
        pass


def terminate(process: subprocess.Popen[bytes] | None) -> None:
    if process is not None and process.poll() is None:
        process.terminate()


def content_clip() -> str:
    tree = subprocess.check_output(["xwininfo", "-root", "-tree"], text=True)
    windows = [match for line in tree.splitlines() if (match := re.match(
        r'^(\s*)(0x[0-9a-f]+)\s+.*?\s+(\d+)x(\d+)[+-]\d+[+-]\d+\s+([+-]\d+)([+-]\d+)\s*$', line))]
    games = [window for window in windows if '("beidou.exe" "beidou.exe")' in window[0]
             and int(window[3]) > 1 and int(window[4]) > 1]
    if len(games) != 1:
        raise OSError("未能唯一确认北斗游戏窗口。")
    outer = games[0]
    children = []
    for child in windows[windows.index(outer) + 1:]:
        if len(child[1]) <= len(outer[1]):
            break
        if int(child[3]) > 1 and int(child[4]) > 1:
            children.append(child)
    content = max(children, key=lambda child: int(child[3]) * int(child[4])) if children else outer
    return f"{content[3]}x{content[4]}{int(content[5]):+d}{int(content[6]):+d}"


def serve() -> int:
    process: subprocess.Popen[bytes] | None = None
    relay: socket.socket | None = None
    child_socket: socket.socket | None = None
    terminated_by = 0
    input_eof = threading.Event()
    stop_forwarding = threading.Event()
    forwarder: threading.Thread | None = None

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
        if terminated_by:
            return 128 + terminated_by
        child_socket, relay = socket.socketpair()
        process = subprocess.Popen(
            [*X11VNC_COMMAND, "-clip", content_clip()],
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
                        report("vnc-tunnel: 控制端异常断开。")
                        return
                    length = int.from_bytes(header, "big")
                    if length > MAX_RFB_FRAME:
                        report(f"vnc-tunnel: RFB 输入帧过大：{length}。")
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
                        report("vnc-tunnel: RFB 输入帧不完整。")
                        return
                    relay.sendall(data)
            except OSError as error:
                report(f"vnc-tunnel: 输入转发失败：{error}")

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
                    report(f"vnc-tunnel: 控制端输出已关闭：{error}")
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
        signal.signal(signal.SIGTERM, previous_handler)


def main() -> int:
    try:
        return serve()
    except OSError as error:
        report(f"vnc-tunnel: {error}")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
