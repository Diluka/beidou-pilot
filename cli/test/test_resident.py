"""原生桥文件协议边界：只为已确认退出的常驻会话恢复一次待命。"""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import bot_start, resident
from beidou_pilot.backend import Backend
from beidou_pilot.bridge import BridgeClient
from beidou_pilot.errors import ClientError
from beidou_pilot.supply_supervisor import SupplySupervisor
from .test_bridge import BridgeFiles, bot_controller_script, bot_session_scripts, tick_script, write_agent_package


class ResidentContract(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.files = BridgeFiles(self.root)
        self.enterContext(patch.dict(os.environ, **self.files.environment, BEIDOU_WORKBENCH_ENV="dev"))
        self.bot = self.root / "image/bot"
        write_agent_package(self.bot)
        self.enterContext(patch.object(bot_start, "IMAGE_BOT_ROOT", self.bot))
        self.enterContext(patch("beidou_pilot.supply_catalog.prepare", return_value=None))
        self.enterContext(patch("beidou_pilot.condition_catalog.prepare"))
        self.backend = Backend(self.root)
        self.state = self.files.state
        self.manager = bot_controller_script("a" * 32, str(self.bot))
        self.manager.update(status="failed", control_released=True)
        self.state.update(scripts=[self.manager], script=self.manager)
        self.files.publish()
        self.record = self.backend.runtime.run_dir / resident.RECORD
        resident.record(self.backend, self.state, self.manager["id"])

    def test_supervisor_waits_for_release_then_starts_only_idle_session(self):
        supervisor = SupplySupervisor(self.root)
        self.addCleanup(supervisor.lock_file.close)
        self.manager.update(status="cancelled", reason="cancelled")
        probe = tick_script("b" * 32)
        self.state.update(script=probe, scripts=[self.manager, probe])
        self.files.publish()
        self.assertFalse(supervisor.poll_once())
        self.assertFalse((self.files.directory / "command.txt").exists())
        probe.update(status="completed", control_released=True)
        self.files.publish()

        def receive(*args, **kwargs):
            script_id = self.files.command()[6]
            self.assertEqual(json.loads(self.record.read_text())["script_id"], script_id)
            self.assertNotEqual(script_id, self.manager["id"])
            (self.files.directory / "command.txt").unlink()
            manager = bot_controller_script(script_id, str(self.bot))
            _, workers = bot_session_scripts(str(self.bot))
            self.state.update(script=manager, scripts=[self.manager, probe, manager, *workers])
            self.files.publish()
            return self.state

        with (
            patch.object(BridgeClient, "_wait", side_effect=receive),
            patch.object(bot_start, "launch_script", wraps=bot_start.launch_script) as launch,
        ):
            supervisor.next_resident_check_ms = 0
            self.assertTrue(supervisor.poll_once())
            self.assertFalse(resident.poll(self.root))
            launch.assert_called_once()
            options = launch.call_args.kwargs
            self.assertIsNone(options["seconds"])
            context = options["extra_context"]
            self.assertEqual(context["handoff_idle"], "resident")
            self.assertFalse(context["agent_login"])
            for key in ("handoff_from", "advance_resume", "agent_resume", "reward_resume"):
                self.assertNotIn(key, context)

    def test_blocked_dialog_restarts_only_the_released_resident_run_once(self):
        marker = self.root / "state/workflow-restart.request"
        self.manager.update(status="completed", reason="script_returned", return_reason="dialog_blocked")
        for change in ({"control_released": False}, {"id": "b" * 32}, {"return_reason": "reward_handoff"}):
            with self.subTest(change=change), patch.dict(self.manager, change):
                self.files.publish()
                self.assertFalse(resident.poll(self.root))
                self.assertFalse(marker.exists())
        self.files.publish()
        self.assertTrue(resident.poll(self.root))
        self.assertEqual(marker.read_text(), self.state["run_id"] + "\n")
        marker.unlink()
        self.assertFalse(resident.poll(self.root))
        self.assertFalse(marker.exists())
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_autostart_with_lost_reply_requires_later_proof_of_failure(self):
        self.record.unlink()
        self.state.update(scripts=[], script=None)
        self.files.publish()
        with patch.object(BridgeClient, "_wait", side_effect=ClientError("bridge_timeout", "未知")) as wait:
            with self.assertRaises(ClientError) as error:
                bot_start.autostart_manager(self.backend)
            original = self.files.command()[6]
            self.assertEqual(error.exception.details["script_id"], original)
            (self.files.directory / "command.txt").unlink()
            self.assertFalse(resident.poll(self.root))
            wait.assert_called_once()
            self.manager.update(id=original)
            self.state.update(scripts=[self.manager], script=self.manager)
            self.files.publish()
            self.assertFalse(resident.poll(self.root))  # 新主控同样丢失回执。
            self.assertEqual(wait.call_count, 2)
            self.assertNotEqual(self.files.command()[6], original)

    def test_recovery_retries_only_after_write_failure_or_explicit_rejection_without_session(self):
        original = self.record.read_text()
        with patch.object(BridgeClient, "_publish", side_effect=ClientError("bridge_command_write_failed", "未发布")):
            self.assertFalse(resident.poll(self.root))
        self.assertEqual(self.record.read_text(), original)
        publish = BridgeClient._publish

        def reject(bridge, *args):
            request = publish(bridge, *args)
            new_id = self.files.command()[6]
            (self.files.directory / "command.txt").unlink()
            self.state["rejected_command"] = {"id": request, "reason": "invalid_or_stale_command"}
            self.state["scene_generation"] += 1
            if self.state["scene_generation"] == 3:
                self.state["scripts"].append(tick_script(new_id, status="rejected", control_released=True))
            self.files.publish()
            return request

        with patch.object(BridgeClient, "_publish", reject):
            self.assertFalse(resident.poll(self.root))
            self.assertEqual(self.record.read_text(), original)
            self.assertFalse(resident.poll(self.root))
            self.assertEqual(json.loads(self.record.read_text())["script_id"], self.state["scripts"][-1]["id"])
            self.assertFalse(resident.poll(self.root))
            self.assertEqual(self.state["scene_generation"], 3)

    def test_uncertain_admission_never_retries_previous_failure(self):
        def lose_reply(*args, **kwargs):
            (self.files.directory / "command.txt").unlink()
            raise ClientError("bridge_timeout", "未知")

        with patch.object(BridgeClient, "_wait", side_effect=lose_reply) as wait:
            self.assertFalse(resident.poll(self.root))
            self.assertFalse(resident.poll(self.root))
            wait.assert_called_once()

    def test_requires_matching_identity_terminal_manager_and_released_input(self):
        previous = self.record.read_text()
        for updates in (
            {"instance_id": "other"},
            {"character": {"id": 7}},
            {"run_id": "other"},
            {"ready": False},
            {"map_id": None},
            {"held_keys": [39]},
            {"command": {"status": "running"}},
            {"scripts": []},
            {"scripts": [self.manager, bot_controller_script("b" * 32, str(self.bot))]},
            {"scripts": [self.manager, *bot_session_scripts(str(self.bot))[1]]},
        ):
            with self.subTest(updates=updates), patch.dict(self.state, updates):
                self.files.publish()
                self.assertFalse(resident.poll(self.root))
        for updates in (
            {"id": "b" * 32},
            {"module_root": "/work/scripts"},
            {"status": "running"},
            {"control_released": False},
            {"status": "completed", "return_reason": "agent_handoff"},
            {"return_reason": "advance_handoff"},
            {"status": "completed", "return_reason": "reward_handoff"},
        ):
            with self.subTest(updates=updates), patch.dict(self.manager, updates):
                self.files.publish()
                self.assertFalse(resident.poll(self.root))
        self.files.publish(age=2)
        self.assertFalse(resident.poll(self.root))
        self.files.publish()
        for path in (
            self.backend.paths.control_lease,
            self.files.directory / "command.txt",
            self.root / "bot/reward.request",
            self.root / "bot/advance.request",
            self.root / "bot/agent-operation.request",
        ):
            with self.subTest(path=path):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("busy")
                self.assertFalse(resident.poll(self.root))
                self.assertEqual(path.read_text(), "busy")
                path.unlink()
        with patch("beidou_pilot.runtime.ContainerRuntime.running", False):
            self.assertFalse(resident.poll(self.root))
        self.assertEqual(self.record.read_text(), previous)
        self.assertFalse((self.files.directory / "command.txt").exists())

    def test_rechecks_final_snapshot_before_publication(self):
        for changes in ({"character": {"id": 99}}, {"held_keys": [39]}, {"instance_id": "other"}):
            with (
                self.subTest(changes=changes),
                patch.object(BridgeClient, "_ready_state", return_value={**self.state, **changes}),
            ):
                self.assertFalse(resident.poll(self.root))
                self.assertFalse((self.files.directory / "command.txt").exists())
                self.assertEqual(json.loads(self.record.read_text())["script_id"], self.manager["id"])

    def test_finite_manager_is_not_registered(self):
        self.record.unlink()
        with patch.object(BridgeClient, "_wait", side_effect=ClientError("bridge_timeout", "未知")):
            with self.assertRaises(ClientError) as error:
                bot_start.start_manager(self.backend, seconds=2)
        self.assertTrue(error.exception.details["script_submitted"])
        self.assertFalse(self.record.exists())
        self.assertFalse(resident.poll(self.root))

    def test_service_finite_start_after_resident_failure_is_not_taken_over(self):
        from beidou_pilot.client_service import respond

        runtime = self.backend.runtime
        envelope = {
            "version": 1,
            "environment": "dev",
            "runId": runtime.run_id,
            "image": runtime.image,
            "containerId": runtime.container_id,
            "characterId": runtime.character_id,
            "request": {"action": "bot-start", "seconds": 2},
        }

        def receive(*args, **kwargs):
            command = self.files.command()
            self.assertEqual(command[4:6], ["script", "2000"])
            (self.files.directory / "command.txt").unlink()
            manager = bot_controller_script(command[6], str(self.bot))
            _, workers = bot_session_scripts(str(self.bot))
            self.state.update(script=manager, scripts=[self.manager, manager, *workers])
            self.files.publish()
            return self.state

        with patch.object(BridgeClient, "_wait", side_effect=receive) as wait:
            self.assertEqual(respond(self.backend, envelope, self.fail)["data"]["status"], "running")
            self.assertFalse(resident.poll(self.root))
            for script in self.state["scripts"][1:]:
                script.update(status="cancelled", control_released=True)
            self.files.publish()
            self.assertFalse(resident.poll(self.root))
            wait.assert_called_once()
