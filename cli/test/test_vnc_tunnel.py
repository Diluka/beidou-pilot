"""GUI RFB 隧道的状态门禁、双向流和输入锁生命周期合同。"""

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
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("vnc_tunnel", ROOT / "docker/gui/vnc-tunnel.py")
assert SPEC is not None and SPEC.loader is not None
vnc_tunnel = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(vnc_tunnel)


class VncTunnelStateTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "runtime/bridge").mkdir(parents=True)

    def write_state(self, **changes: object) -> None:
        state = {"run_id": "current-run", "scripts": [], "command": {"status": "idle"}, "held_keys": []}
        state.update(changes)
        (self.root / "runtime/bridge/state.json").write_text(json.dumps(state))

    def test_accepts_matching_idle_bridge(self) -> None:
        self.write_state(scripts=[{"id": "done", "status": "completed", "control_released": True}])
        vnc_tunnel.require_idle_bridge(self.root, "current-run")

    def test_rejects_other_run_running_script_and_held_keys(self) -> None:
        cases = [
            ({"run_id": "older-run"}, "RUN_ID"),
            ({"scripts": [{"id": "active", "status": "running", "control_released": False}]}, "控制权"),
            ({"scripts": [{"id": "done", "status": "completed", "control_released": False}]}, "控制权"),
            ({"scripts": None, "script": {"id": "legacy", "status": "running", "control_released": False}}, "控制权"),
            ({"command": {"status": "running"}}, "输入命令"),
            ({"held_keys": [37]}, "仍持有按键"),
        ]
        for changes, message in cases:
            with self.subTest(changes=changes):
                self.write_state(**changes)
                with self.assertRaisesRegex(vnc_tunnel.TunnelUnavailable, message):
                    vnc_tunnel.require_idle_bridge(self.root, "current-run")

    def test_image_installs_x11vnc_and_copies_the_tunnel(self) -> None:
        dockerfile = (ROOT / "docker/gui/Dockerfile").read_text()
        self.assertIn(" x11vnc ", dockerfile)
        self.assertIn("docker/gui/vnc-tunnel.py", dockerfile)
        self.assertNotIn("-clear_keys", vnc_tunnel.X11VNC_COMMAND)

    def test_releases_every_key_reported_as_pressed_by_x11(self) -> None:
        x11 = type("FakeX11", (), {})()
        xtst = type("FakeXtst", (), {})()
        x11.XOpenDisplay = Mock(return_value=1)
        x11.XQueryKeymap = Mock(side_effect=lambda _display, keymap: keymap.__setitem__(6, b"\x04") or 1)
        x11.XSync = Mock()
        x11.XCloseDisplay = Mock()
        xtst.XTestFakeKeyEvent = Mock(return_value=1)
        display_socket = self.root / "X97"
        display_socket.touch()
        with patch.object(vnc_tunnel, "DISPLAY_SOCKET", display_socket), patch.object(
            vnc_tunnel.ctypes, "CDLL", side_effect=[x11, xtst]
        ):
            vnc_tunnel.release_pressed_keys()
        xtst.XTestFakeKeyEvent.assert_called_once_with(1, 50, False, 0)
        x11.XSync.assert_called_once_with(1, False)
        x11.XCloseDisplay.assert_called_once_with(1)

    def test_key_release_failure_is_not_reported_as_success(self) -> None:
        x11 = type("FakeX11", (), {})()
        xtst = type("FakeXtst", (), {})()
        x11.XOpenDisplay = Mock(return_value=1)
        x11.XQueryKeymap = Mock(side_effect=lambda _display, keymap: keymap.__setitem__(6, b"\x04") or 1)
        x11.XSync = Mock()
        x11.XCloseDisplay = Mock()
        xtst.XTestFakeKeyEvent = Mock(return_value=0)
        display_socket = self.root / "X97"
        display_socket.touch()
        with patch.object(vnc_tunnel, "DISPLAY_SOCKET", display_socket), patch.object(
            vnc_tunnel.ctypes, "CDLL", side_effect=[x11, xtst]
        ):
            with self.assertRaisesRegex(OSError, "keycode 50"):
                vnc_tunnel.release_pressed_keys()
        x11.XCloseDisplay.assert_called_once_with(1)


class VncTunnelProcessTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "state").mkdir()
        (self.root / "runtime/bridge").mkdir(parents=True)
        (self.root / "runtime/bridge/state.json").write_text(json.dumps({
            "run_id": "current-run",
            "scripts": [{"id": "done", "status": "completed", "control_released": True}],
            "command": {"status": "idle"},
            "held_keys": [],
        }))
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.arguments = self.root / "x11vnc-arguments.json"
        self.mouse = self.root / "mouse.jsonl"
        self.mouse_failure = self.root / "mouse-failure"
        self.x11vnc_pid = self.root / "x11vnc.pid"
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
        self.write_executable("xdotool", """#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path
pid = int(Path(os.environ["X11VNC_PID_FILE"]).read_text())
try:
    os.kill(pid, 0)
except ProcessLookupError:
    pass
else:
    raise SystemExit("x11vnc was still alive during input release")
failure_marker = Path(os.environ["MOUSE_FAILURE_MARKER"])
if os.environ.get("MOUSE_FAIL_ONCE") and not failure_marker.exists():
    failure_marker.write_text("failed")
    raise SystemExit(1)
with Path(os.environ["MOUSE_LOG"]).open("a") as output:
    output.write(json.dumps(sys.argv[1:]) + "\\n")
print("must-not-enter-rfb-stdout")
""")

    def write_executable(self, name: str, source: str) -> None:
        path = self.bin / name
        path.write_text(source)
        path.chmod(0o755)

    def start(self, **environment_changes: str) -> subprocess.Popen[bytes]:
        environment = {
            **os.environ,
            "CLIENT_ROOT": str(self.root),
            "RUN_ID": "current-run",
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "X11VNC_ARGUMENTS": str(self.arguments),
            "X11VNC_PID_FILE": str(self.x11vnc_pid),
            "MOUSE_LOG": str(self.mouse),
            "MOUSE_FAILURE_MARKER": str(self.mouse_failure),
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

    def assert_mouse_buttons_released(self) -> None:
        calls = [json.loads(line) for line in self.mouse.read_text().splitlines()]
        self.assertEqual(calls, [["mouseup", str(button)] for button in range(1, 10)])

    def test_busy_bridge_writes_diagnostics_only_to_stderr(self) -> None:
        (self.root / "runtime/bridge/state.json").write_text(json.dumps({
            "run_id": "current-run",
            "scripts": [{"id": "active", "status": "running", "control_released": False}],
            "command": {"status": "running"},
            "held_keys": [],
        }))
        process = self.start()
        stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 2)
        self.assertEqual(stdout, b"")
        self.assertIn("input_busy", stderr.decode())
        self.assertFalse(self.arguments.exists())
        self.assertFalse(self.mouse.exists())

    def test_existing_input_lock_fails_without_starting_or_injecting_input(self) -> None:
        with (self.root / "state/maple-input.lock").open("a+b") as owner:
            fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
            process = self.start()
            stdout, stderr = process.communicate(timeout=5)
        self.assertEqual(process.returncode, 2)
        self.assertEqual(stdout, b"")
        self.assertIn("input_busy", stderr.decode())
        self.assertFalse(self.arguments.exists())
        self.assertFalse(self.mouse.exists())

    def test_relays_rfb_over_separate_standard_streams_while_holding_input_lock(self) -> None:
        process = self.start()
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        with (self.root / "state/maple-input.lock").open("a+b") as competing:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.write_frame(process, b"ping")
        self.assertEqual(process.stdout.read(8), b"PONGping")
        self.write_frame(process, b"")
        process.stdin.close()
        process.stdin = None
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read().decode())
        self.assertEqual(process.stdout.read(), b"")
        self.assertEqual(json.loads(self.arguments.read_text()), vnc_tunnel.X11VNC_COMMAND[1:])
        self.assert_mouse_buttons_released()
        with (self.root / "state/maple-input.lock").open("a+b") as available:
            fcntl.flock(available, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_release_failure_retries_while_retaining_input_lock(self) -> None:
        process = self.start(MOUSE_FAIL_ONCE="1")
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        self.write_frame(process, b"ping")
        self.assertEqual(process.stdout.read(8), b"PONGping")
        self.write_frame(process, b"")
        process.stdin.close()
        process.stdin = None
        for _attempt in range(100):
            if self.mouse_failure.exists():
                break
            time.sleep(0.01)
        self.assertTrue(self.mouse_failure.exists())
        with (self.root / "state/maple-input.lock").open("a+b") as competing:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read().decode())
        calls = [json.loads(line) for line in self.mouse.read_text().splitlines()]
        self.assertEqual(calls, [["mouseup", str(button)] for button in range(2, 10)] + [
            ["mouseup", str(button)] for button in range(1, 10)
        ])
        with (self.root / "state/maple-input.lock").open("a+b") as available:
            fcntl.flock(available, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_host_eof_keeps_lock_instead_of_signaling_x11vnc(self) -> None:
        process = self.start(X11VNC_IGNORE_TERM="1")
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        process.stdin.close()
        process.stdin = None
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        with (self.root / "state/maple-input.lock").open("a+b") as competing:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.kill(int(self.x11vnc_pid.read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 137, process.stderr.read().decode())
        self.assert_mouse_buttons_released()
        with (self.root / "state/maple-input.lock").open("a+b") as available:
            fcntl.flock(available, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_host_loss_with_closed_output_and_diagnostics_keeps_lock(self) -> None:
        process = self.start()
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        process.stdout.close()
        process.stderr.close()
        self.write_frame(process, b"ping")
        process.stdin.close()
        process.stdin = None
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        with (self.root / "state/maple-input.lock").open("a+b") as competing:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.kill(int(self.x11vnc_pid.read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 137)

    def test_clean_close_keeps_lock_until_unresponsive_x11vnc_exits(self) -> None:
        process = self.start(X11VNC_IGNORE_TERM="1")
        assert process.stdin is not None and process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        self.write_frame(process, b"")
        process.stdin.close()
        process.stdin = None
        time.sleep(0.2)
        self.assertIsNone(process.poll())
        with (self.root / "state/maple-input.lock").open("a+b") as competing:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.kill(int(self.x11vnc_pid.read_text()), signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 0, process.stderr.read().decode())
        self.assert_mouse_buttons_released()

    def test_sigterm_stops_x11vnc_releases_mouse_and_unlocks(self) -> None:
        process = self.start()
        assert process.stdout is not None and process.stderr is not None
        self.assertEqual(process.stdout.read(12), b"RFB 003.008\n")
        process.send_signal(signal.SIGTERM)
        self.assertEqual(process.wait(timeout=5), 128 + signal.SIGTERM, process.stderr.read().decode())
        self.assert_mouse_buttons_released()
        with (self.root / "state/maple-input.lock").open("a+b") as available:
            fcntl.flock(available, fcntl.LOCK_EX | fcntl.LOCK_NB)


if __name__ == "__main__":
    unittest.main()
