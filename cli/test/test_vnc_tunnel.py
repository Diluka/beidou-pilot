"""GUI RFB 隧道的并发双向流和子进程生命周期合同。"""

import fcntl
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("vnc_tunnel", ROOT / "docker/gui/vnc-tunnel.py")
assert SPEC is not None and SPEC.loader is not None
vnc_tunnel = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(vnc_tunnel)


class VncTunnelConfigurationTest(unittest.TestCase):
    def test_image_installs_x11vnc_and_copies_the_tunnel(self) -> None:
        dockerfile = (ROOT / "docker/gui/Dockerfile").read_text()
        self.assertIn(" x11vnc ", dockerfile)
        self.assertIn("docker/gui/vnc-tunnel.py", dockerfile)
        self.assertNotIn("-clear_keys", vnc_tunnel.X11VNC_COMMAND)

    def test_content_clip_prefers_the_game_rendering_child(self) -> None:
        tree = ('  0x101 "北斗": ("beidou.exe" "beidou.exe")  1286x752+0+0  +0+0\n'
                '    0x102 (has no name): ()  1280x720+3+29  +3+29\n')
        with patch.object(vnc_tunnel.subprocess, "check_output", return_value=tree):
            self.assertEqual("1280x720+3+29", vnc_tunnel.content_clip())

    def test_content_clip_uses_a_borderless_game_window_directly(self) -> None:
        tree = '  0x101 "北斗": ("beidou.exe" "beidou.exe")  1280x720+0+0  +0+0\n'
        with patch.object(vnc_tunnel.subprocess, "check_output", return_value=tree):
            self.assertEqual("1280x720+0+0", vnc_tunnel.content_clip())


class VncTunnelProcessTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "state").mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.write_executable("x11vnc", """#!/usr/bin/env python3
import json
import os
import signal
import sys
import time
from pathlib import Path
Path(os.environ["X11VNC_ARGUMENTS"]).write_text(json.dumps(sys.argv[1:]))
Path(os.environ["X11VNC_PID_FILE"]).write_text(str(os.getpid()))
sys.stdout.buffer.write(b"RFB 003.008\\n")
sys.stdout.buffer.flush()
if os.environ.get("X11VNC_IGNORE_TERM"):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    while True:
        time.sleep(1)
request = sys.stdin.buffer.read(4)
sys.stdout.buffer.write(b"PONG" + request)
sys.stdout.buffer.flush()
sys.stdin.buffer.read()
""")
        self.write_executable("xwininfo", """#!/bin/sh
cat <<'EOF'
  0x101 "北斗": ("beidou.exe" "beidou.exe")  1286x752+0+0  +0+0
    0x102 (has no name): ()  1280x720+3+29  +3+29
EOF
""")

    def write_executable(self, name: str, source: str) -> None:
        path = self.bin / name
        path.write_text(source)
        path.chmod(0o755)

    def arguments_path(self, name: str = "session") -> Path:
        return self.root / f"{name}-x11vnc-arguments.json"

    def pid_path(self, name: str = "session") -> Path:
        return self.root / f"{name}-x11vnc.pid"

    def start(self, name: str = "session", **environment_changes: str) -> subprocess.Popen[bytes]:
        environment = {
            **os.environ,
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "X11VNC_ARGUMENTS": str(self.arguments_path(name)),
            "X11VNC_PID_FILE": str(self.pid_path(name)),
            **environment_changes,
        }
        process = subprocess.Popen(
            [sys.executable, str(ROOT / "docker/gui/vnc-tunnel.py")],
            env=environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

        def cleanup() -> None:
            if process.poll() is None:
                process.kill()
                process.wait()
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None and not stream.closed:
                    stream.close()

        self.addCleanup(cleanup)
        return process

    def write_frame(self, process: subprocess.Popen[bytes], payload: bytes) -> None:
        assert process.stdin is not None
        process.stdin.write(len(payload).to_bytes(4, "big") + payload)
        process.stdin.flush()

    def close_input(self, process: subprocess.Popen[bytes]) -> None:
        assert process.stdin is not None
        process.stdin.close()
        process.stdin = None

    def assert_banner(self, process: subprocess.Popen[bytes]) -> None:
        assert process.stdout is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")

    def test_existing_input_lock_still_allows_connection(self) -> None:
        lock_path = self.root / "state/maple-input.lock"
        with lock_path.open("a+b") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            owner.write(b"cli owner")
            owner.flush()
            process = self.start()
            assert process.stdout is not None and process.stderr is not None
            self.assert_banner(process)
            self.write_frame(process, b"ping")
            self.assertEqual(process.stdout.read(8), b"PONGping")
            self.write_frame(process, b"")
            self.close_input(process)
            self.assertEqual(process.wait(timeout=5), 0, process.stderr.read().decode())
            owner.seek(0)
            self.assertEqual(owner.read(), b"cli owner")

    def test_two_tunnels_relay_and_cleanly_close_concurrently(self) -> None:
        first = self.start("first")
        second = self.start("second")
        assert first.stdout is not None and first.stderr is not None
        assert second.stdout is not None and second.stderr is not None
        self.assert_banner(first)
        self.assert_banner(second)
        self.write_frame(first, b"one!")
        self.write_frame(second, b"two!")
        self.assertEqual(first.stdout.read(8), b"PONGone!")
        self.assertEqual(second.stdout.read(8), b"PONGtwo!")
        self.write_frame(first, b"")
        self.write_frame(second, b"")
        self.close_input(first)
        self.close_input(second)
        self.assertEqual(first.wait(timeout=5), 0, first.stderr.read().decode())
        self.assertEqual(second.wait(timeout=5), 0, second.stderr.read().decode())
        self.assertEqual(first.stdout.read(), b"")
        self.assertEqual(second.stdout.read(), b"")
        expected = [*vnc_tunnel.X11VNC_COMMAND[1:], "-clip", "1280x720+3+29"]
        self.assertEqual(json.loads(self.arguments_path("first").read_text()), expected)
        self.assertEqual(json.loads(self.arguments_path("second").read_text()), expected)

    def test_rejects_oversized_frame_with_diagnostic_only_on_stderr(self) -> None:
        process = self.start()
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assert_banner(process)
        process.stdin.write((vnc_tunnel.MAX_RFB_FRAME + 1).to_bytes(4, "big"))
        process.stdin.flush()
        self.assertIn("RFB 输入帧过大", process.stderr.readline().decode())
        process.send_signal(signal.SIGTERM)
        self.assertEqual(process.wait(timeout=5), 128 + signal.SIGTERM)
        self.assertEqual(process.stdout.read(), b"")

    def test_host_eof_waits_for_x11vnc_and_reports_abnormal_disconnect(self) -> None:
        process = self.start(X11VNC_IGNORE_TERM="1")
        assert process.stdout is not None and process.stderr is not None
        self.assert_banner(process)
        self.close_input(process)
        self.assertIn("控制端异常断开", process.stderr.readline().decode())
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        os.kill(int(self.pid_path().read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 137, process.stderr.read().decode())

    def test_host_loss_with_closed_output_and_diagnostics_waits_for_x11vnc(self) -> None:
        process = self.start()
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assert_banner(process)
        process.stdout.close()
        process.stderr.close()
        self.write_frame(process, b"ping")
        self.close_input(process)
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        os.kill(int(self.pid_path().read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 137)

    def test_clean_close_waits_for_unresponsive_x11vnc(self) -> None:
        process = self.start(X11VNC_IGNORE_TERM="1")
        assert process.stderr is not None
        self.assert_banner(process)
        self.write_frame(process, b"")
        self.close_input(process)
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        os.kill(int(self.pid_path().read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read().decode())

    def test_sigterm_stops_x11vnc(self) -> None:
        process = self.start()
        assert process.stderr is not None
        self.assert_banner(process)
        process.send_signal(signal.SIGTERM)
        self.assertEqual(process.wait(timeout=5), 128 + signal.SIGTERM, process.stderr.read().decode())


if __name__ == "__main__":
    unittest.main()
