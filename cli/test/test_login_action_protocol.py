"""原生登录/建角动作请求格式的离线合同，不运行游戏。"""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from beidou_pilot import bridge as bridge_module
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.errors import ClientError
from .test_bridge import BridgeFiles


class LoginActionProtocolContract(unittest.TestCase):
    def test_request_line_base64_and_bounds(self) -> None:
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "login-action-contract"
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I" + str(root / "beidou-ijl15/ezorsia"),
                    str(root / "cli/test/login_action_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_python_publisher_binds_run_pid_deadline_and_request_result(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            request_id = "2a06d6274c314252b87a80dc50cd058a"
            deadline_ms = int(time.time() * 1000) + 5000
            captured: list[str] = []

            def respond() -> None:
                request = files.directory / "login-action.txt"
                until = time.monotonic() + 2
                while time.monotonic() < until and not request.exists():
                    time.sleep(0.005)
                captured.extend(request.read_text(encoding="ascii").split())
                request.unlink()
                (files.directory / f"login-action-result-{request_id}.json").write_text(
                    json.dumps({
                        "protocol": 2,
                        "instance_id": files.state["instance_id"],
                        "run_id": files.state["run_id"],
                        "pid": files.state["pid"],
                        "request_id": request_id,
                        "deadline_ms": deadline_ms,
                        "action": "select_character",
                        "status": "dispatched",
                        "reason": "login_action_dispatched",
                    }),
                    encoding="utf-8",
                )

            worker = threading.Thread(target=respond)
            worker.start()
            real_fsync = os.fsync
            with (
                patch.dict(os.environ, files.environment),
                patch("beidou_pilot.bridge.os.fsync", wraps=real_fsync) as fsync,
                patch("beidou_pilot.bridge._fsync_directory",
                      wraps=bridge_module._fsync_directory) as directory_sync,
            ):
                result = BridgeClient(root).login_action(
                    "select_character", "0x12340000", "1", "7", request_id=request_id,
                    deadline_ms=deadline_ms, expected_run_id=files.state["run_id"],
                    expected_pid=files.state["pid"],
                )
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())
            self.assertEqual("dispatched", result["status"])
            self.assertEqual([
                "2", files.state["instance_id"], files.state["run_id"], str(files.state["pid"]),
                request_id, str(deadline_ms), "select_character",
            ], captured[:7])
            self.assertEqual(10, len(captured))
            self.assertGreaterEqual(fsync.call_count, 2, "请求文件和目录均须 fsync")
            directory_sync.assert_called_once_with(files.directory)

    def test_selection_expired_during_sync_is_never_published(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            files = BridgeFiles(Path(directory))
            bridge = BridgeClient(Path(directory))
            with (
                patch.object(bridge, "snapshot", return_value=files.state),
                patch("beidou_pilot.bridge.time.time", side_effect=[100, 102]),
                patch("beidou_pilot.bridge.os.link") as publish,
                self.assertRaises(ClientError) as raised,
            ):
                bridge.login_action("select_character", "0x12340000", "0", "7", deadline_ms=102000)
            self.assertEqual(raised.exception.code, "gui_native_action_rejected")
            self.assertEqual(raised.exception.details["reason"], "login_action_expired")
            publish.assert_not_called()

    def test_python_publisher_directory_sync_failure_is_unknown_after_link(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            with (
                patch.dict(os.environ, files.environment),
                patch("beidou_pilot.bridge._fsync_directory", side_effect=OSError("fsync failed")),
                self.assertRaises(ClientError) as raised,
            ):
                BridgeClient(root).login_action("accept_terms", "0x12340000")
            self.assertEqual("login_action_publish_failed", raised.exception.code)
            request = files.directory / "login-action.txt"
            self.assertTrue(request.is_file(), "hard-link 后目录 fsync 失败时请求结果未知，不得撤回请求")
            self.assertEqual("2", request.read_text(encoding="ascii").split()[0])

    def test_native_unknown_result_is_not_reported_as_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            request_id = "2a06d6274c314252b87a80dc50cd058a"
            deadline_ms = int(time.time() * 1000) + 5000
            (files.directory / f"login-action-result-{request_id}.json").write_text(
                json.dumps({
                    "protocol": 2, "instance_id": files.state["instance_id"],
                    "run_id": files.state["run_id"], "pid": files.state["pid"],
                    "request_id": request_id, "deadline_ms": deadline_ms,
                    "action": "select_character", "status": "unknown",
                    "reason": "native_action_result_unknown",
                }),
                encoding="utf-8",
            )
            with (
                patch.dict(os.environ, files.environment),
                self.assertRaises(ClientError) as raised,
            ):
                BridgeClient(root).login_action(
                    "select_character", "0x12340000", "1", "7", request_id=request_id,
                    deadline_ms=deadline_ms,
                )
            self.assertEqual("gui_native_action_unknown", raised.exception.code)

    def test_select_character_source_marks_boundary_after_final_revalidation(self) -> None:
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/LoginAction.cpp").read_text()
        observer = source.split("bool ObserveCharacterSelection(", 1)[1].split("bool Dispatch(", 1)[0]
        for required in ("LoadLogin", "RequireStep", "UniqueActiveWindow", "PageWindow", "ButtonSlot",
                         "state.login + 0x194", "state.login + 0x190", "table + 0x20",
                         "CharacterSelectionMatches"):
            self.assertIn(required, observer)
        branch = source.split('if (request.action == "select_character") {', 1)[1].split(
            'if (request.action == "check_name") {', 1
        )[0]
        self.assertRegex(
            branch,
            re.compile(
                r"ObserveCharacterSelection\(.*observed.*ObserveCharacterSelection\(.*final"
                r".*SameCharacterSelectionSnapshot\(observed, final\).*InvokeBeforeDeadline"
                r"\(request, UnixMilliseconds, invocationStarted, reason.*kCharacterListButton.*1000",
                re.DOTALL,
            ),
        )
        self.assertRegex(
            source,
            re.compile(r"invocationStarted \? \"native_action_result_unknown\".*result\.unknown = true", re.DOTALL),
        )

    def test_python_publisher_never_replaces_an_unclaimed_request(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            request = files.directory / "login-action.txt"
            request.write_text("older-request\n", encoding="ascii")
            with patch.dict(os.environ, files.environment), self.assertRaises(ClientError) as raised:
                BridgeClient(root).login_action("accept_terms", "0x12340000")
            self.assertEqual("login_action_publish_failed", raised.exception.code)
            self.assertEqual("older-request\n", request.read_text(encoding="ascii"))
