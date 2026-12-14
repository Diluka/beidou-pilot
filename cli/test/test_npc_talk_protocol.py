"""原生 NPC talk lane 的线协议与 Python 发布合同。"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from beidou_pilot import bridge as bridge_module
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.errors import ClientError
from test.test_bridge import BridgeFiles


class NpcTalkProtocolContract(unittest.TestCase):
    def test_agent_bridge_reuses_shop_npc_validation_and_has_final_fence(self) -> None:
        source = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        self.assertIn("NativeNpcLookup ReadUniqueNativeNpc", source)
        self.assertIn("ReadUniqueNativeNpc(request.npcObject, request.npcTemplate, admission.npc)", source)
        self.assertIn("ValidateNativeNpcTalk(admitted.request, final, reason)", source)
        self.assertIn("InvokeWithFinalFence(", source)
        self.assertIn("admitted.request, admitted.fence, final.fence", source)
        tick = source[source.index("bool TickNativeNpcTalk()") : source.index("unsigned int __fastcall KeyPressedHook")]
        self.assertIn("CreateFileA(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ", tick)
        self.assertIn("FILE_FLAG_DELETE_ON_CLOSE", tick)
        self.assertIn("ERROR_SHARING_VIOLATION", tick)
        self.assertNotIn("MoveFileExA(path.c_str()", tick)
        self.assertNotIn("npc-talk-action-claimed", tick)
        self.assertLess(tick.index("IdentityMatches(request"), tick.index("DispatchOnce(guard"))
        self.assertLess(tick.index("Expired(request"), tick.index("DispatchOnce(guard"))
        self.assertIn('Result{Status::Unknown, "npc_talk_result_unknown"}', source)

    def test_offline_cpp_protocol_contract(self) -> None:
        compiler = shutil.which("g++") or shutil.which("clang++")
        if compiler is None:
            self.skipTest("没有可用的 C++ 编译器")
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "npc-talk-contract"
            # Exercise the actual per-frame click dispatcher with only Windows I/O and game state stubbed.
            bridge = (root / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
            production = []
            for start, end in (
                ("const MapleControl::Value& Member(const MapleControl::Value& object, const std::string& name) {",
                 "std::string Quote("),
                ("std::string NpcDialogTarget(", "unsigned int __fastcall KeyPressedHook"),
            ):
                pos = bridge.index(start)
                production.append(bridge[pos:bridge.index(end, pos)])
            (Path(directory) / "modal_input.inc").write_text("\n".join(production))
            subprocess.run(
                [compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror",
                 "-I" + str(root / "beidou-ijl15/ezorsia"), "-I" + directory,
                 "-I" + str(root / "shared/lua-runtime"), str(root / "shared/lua-runtime/Observation.cpp"),
                 str(root / "cli/test/npc_talk_contract.cpp"), "-o", str(executable)],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_python_publisher_binds_native_pid_scene_character_and_npc(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            captured: list[str] = []

            def respond() -> None:
                request = files.directory / "npc-talk-action.txt"
                until = time.monotonic() + 2
                while time.monotonic() < until and not request.exists():
                    time.sleep(0.005)
                captured.extend(request.read_text(encoding="ascii").split())
                fields = captured
                request.unlink()
                (files.directory / f"npc-talk-result-{fields[4]}.json").write_text(
                    json.dumps({
                        "protocol": 1, "instance_id": fields[1], "run_id": fields[2], "pid": int(fields[3]),
                        "request_id": fields[4], "deadline_ms": int(fields[5]),
                        "scene_generation": int(fields[6]), "character_id": int(fields[7]),
                        "npc_object_id": int(fields[8]), "npc_template_id": int(fields[9]),
                        "npc_x": int(fields[10]), "npc_y": int(fields[11]),
                        "status": "sent", "reason": "npc_talk_called",
                    }),
                    encoding="utf-8",
                )

            worker = threading.Thread(target=respond)
            worker.start()
            with patch.dict(os.environ, files.environment):
                result = BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(12, len(captured))
            self.assertEqual(["1", files.state["instance_id"], files.state["run_id"], str(files.state["pid"])],
                             captured[:4])
            self.assertEqual(str(files.state["scene_generation"]), captured[6])
            self.assertEqual(str(files.state["character"]["id"]), captured[7])
            self.assertEqual(["1000000002", "1032001", "-7", "-77"], captured[8:])
            self.assertEqual(1000000002, result["npc_object_id"])
            self.assertFalse((files.directory / f"npc-talk-result-{captured[4]}.json").exists())

    def test_valid_result_cleanup_failure_preserves_original_outcome(self) -> None:
        expected = {"sent": "sent", "rejected": "npc_talk_rejected", "unknown": "npc_talk_not_confirmed"}
        for cleanup in ("unlink", "fsync"):
            for status in expected:
                with self.subTest(cleanup=cleanup, status=status), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    files = BridgeFiles(root)

                    def respond() -> None:
                        request = files.directory / "npc-talk-action.txt"
                        until = time.monotonic() + 2
                        while time.monotonic() < until and not request.exists():
                            time.sleep(0.005)
                        fields = request.read_text(encoding="ascii").split()
                        request.unlink()
                        (files.directory / f"npc-talk-result-{fields[4]}.json").write_text(
                            json.dumps({
                                "protocol": 1, "instance_id": fields[1], "run_id": fields[2],
                                "pid": int(fields[3]), "request_id": fields[4], "deadline_ms": int(fields[5]),
                                "scene_generation": int(fields[6]), "character_id": int(fields[7]),
                                "npc_object_id": int(fields[8]), "npc_template_id": int(fields[9]),
                                "npc_x": int(fields[10]), "npc_y": int(fields[11]),
                                "status": status, "reason": "contract-result",
                            }),
                            encoding="utf-8",
                        )

                    worker = threading.Thread(target=respond)
                    worker.start()
                    original_unlink = Path.unlink

                    def unlink(path: Path, *arguments: object, **keywords: object) -> None:
                        if path.name.startswith("npc-talk-result-"):
                            raise OSError("result unlink failed")
                        original_unlink(path, *arguments, **keywords)

                    fsync_calls = 0

                    def fsync(_directory: Path) -> None:
                        nonlocal fsync_calls
                        fsync_calls += 1
                        if fsync_calls == 2:
                            raise OSError("result directory fsync failed")

                    try:
                        with patch.dict(os.environ, files.environment):
                            if cleanup == "unlink":
                                with patch.object(Path, "unlink", new=unlink):
                                    BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
                            else:
                                with patch.object(bridge_module, "_fsync_directory", side_effect=fsync):
                                    BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
                    except ClientError as error:
                        outcome = error.code
                    else:
                        outcome = "sent"
                    worker.join(timeout=2)
                    self.assertFalse(worker.is_alive())
                    self.assertEqual(expected[status], outcome)

    def test_unknown_result_is_not_retryable_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)

            def respond() -> None:
                request = files.directory / "npc-talk-action.txt"
                until = time.monotonic() + 2
                while time.monotonic() < until and not request.exists():
                    time.sleep(0.005)
                fields = request.read_text(encoding="ascii").split()
                request.unlink()
                (files.directory / f"npc-talk-result-{fields[4]}.json").write_text(
                    json.dumps({
                        "protocol": 1, "instance_id": fields[1], "run_id": fields[2], "pid": int(fields[3]),
                        "request_id": fields[4], "deadline_ms": int(fields[5]),
                        "scene_generation": int(fields[6]), "character_id": int(fields[7]),
                        "npc_object_id": int(fields[8]), "npc_template_id": int(fields[9]),
                        "npc_x": int(fields[10]), "npc_y": int(fields[11]),
                        "status": "unknown", "reason": "npc_talk_result_unknown",
                    }),
                    encoding="utf-8",
                )

            worker = threading.Thread(target=respond)
            worker.start()
            with patch.dict(os.environ, files.environment), self.assertRaises(ClientError) as raised:
                BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
            worker.join(timeout=2)
            self.assertEqual("npc_talk_not_confirmed", raised.exception.code)
            self.assertEqual([], list(files.directory.glob("npc-talk-result-*.json")))

    def test_deadline_is_sampled_after_cleanup_and_snapshot(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            captured_deadline: list[int] = []

            def respond() -> None:
                request = files.directory / "npc-talk-action.txt"
                until = time.monotonic() + 2
                while time.monotonic() < until and not request.exists():
                    time.sleep(0.005)
                fields = request.read_text(encoding="ascii").split()
                captured_deadline.append(int(fields[5]))
                request.unlink()
                (files.directory / f"npc-talk-result-{fields[4]}.json").write_text(
                    json.dumps({
                        "protocol": 1, "instance_id": fields[1], "run_id": fields[2], "pid": int(fields[3]),
                        "request_id": fields[4], "deadline_ms": int(fields[5]),
                        "scene_generation": int(fields[6]), "character_id": int(fields[7]),
                        "npc_object_id": int(fields[8]), "npc_template_id": int(fields[9]),
                        "npc_x": int(fields[10]), "npc_y": int(fields[11]),
                        "status": "sent", "reason": "npc_talk_called",
                    }),
                    encoding="utf-8",
                )

            sampled = time.time()
            worker = threading.Thread(target=respond)
            worker.start()
            with patch.dict(os.environ, files.environment), patch.object(
                bridge_module.time, "time", side_effect=(sampled, sampled, sampled + 5)
            ):
                BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(int((sampled + 5) * 1000) + 2000, captured_deadline[0])

    def test_two_sequential_publications_use_distinct_claims_and_results(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            request_ids: list[str] = []

            def respond() -> None:
                for _ in range(2):
                    request = files.directory / "npc-talk-action.txt"
                    until = time.monotonic() + 2
                    while time.monotonic() < until and not request.exists():
                        time.sleep(0.005)
                    fields = request.read_text(encoding="ascii").split()
                    request_ids.append(fields[4])
                    request.unlink()
                    (files.directory / f"npc-talk-result-{fields[4]}.json").write_text(
                        json.dumps({
                            "protocol": 1, "instance_id": fields[1], "run_id": fields[2], "pid": int(fields[3]),
                            "request_id": fields[4], "deadline_ms": int(fields[5]),
                            "scene_generation": int(fields[6]), "character_id": int(fields[7]),
                            "npc_object_id": int(fields[8]), "npc_template_id": int(fields[9]),
                            "npc_x": int(fields[10]), "npc_y": int(fields[11]),
                            "status": "sent", "reason": "npc_talk_called",
                        }),
                        encoding="utf-8",
                    )

            worker = threading.Thread(target=respond)
            worker.start()
            with patch.dict(os.environ, files.environment):
                BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
                BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
            worker.join(timeout=2)
            self.assertFalse(worker.is_alive())
            self.assertEqual(2, len(request_ids))
            self.assertNotEqual(request_ids[0], request_ids[1])
            self.assertEqual([], list(files.directory.glob("npc-talk-result-*.json")))

    def test_publisher_never_replaces_unclaimed_request(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = BridgeFiles(root)
            request = files.directory / "npc-talk-action.txt"
            request.write_text("older-request\n", encoding="ascii")
            late = files.directory / ("npc-talk-result-" + "f" * 32 + ".json")
            late.write_text('{"deadline_ms":1}\n', encoding="utf-8")
            temporary = files.directory / ("npc-talk-action-" + "e" * 32 + ".tmp")
            temporary.write_text("stale\n", encoding="ascii")
            old = time.time() - 120
            os.utime(temporary, (old, old))
            with patch.dict(os.environ, files.environment), self.assertRaises(ClientError) as raised:
                BridgeClient(root).npc_talk(1000000002, 1032001, -7, -77)
            self.assertEqual("npc_talk_publish_failed", raised.exception.code)
            self.assertEqual("older-request\n", request.read_text(encoding="ascii"))
            self.assertFalse(late.exists())
            self.assertFalse(temporary.exists())


if __name__ == "__main__":
    unittest.main()
