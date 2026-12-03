"""Quick movement submission and request-bound terminal contract."""
import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.quick_move import quick_idle, quick_move


class QuickMoveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.queue = Path(self.tmp.name) / "bot" / "queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.backend = SimpleNamespace(root=Path(self.tmp.name), name="beidou", instance="default")
        self.state = {"scripts": [{"status": "running", "id": "session", "modules": [{"name": "lib.idle"}]}]}

    def test_move_waits_for_terminal_not_acceptance(self):
        def publish(queue, kind, request_id, *args, **kwargs):
            self.assertEqual("move", kind)
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(self.state, {})), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            result = quick_move(self.backend, "instance", 7, "npc", "guide")
        self.assertEqual("arrived", result["status"])
        self.assertTrue(result["request_id"])

    def test_map_route_and_cancelled_terminal(self):
        self.backend.read = lambda engine: {"map_id": 100, "map_checksum_valid": True, "instance_id": "instance"} if engine == "observe" else {}
        observer = SimpleNamespace(route=lambda start, goal: {"status": "ok", "legs": [
            {"from": 100, "portal": "east", "portal_at": [[42, 5]], "to": 200}]})
        def publish(queue, kind, request_id, *args, **kwargs):
            path = Path(kwargs["route_path"])
            self.assertEqual(request_id + ".json", path.name)
            self.assertEqual({"from": 100, "goal": 200, "legs": [{"map": 100, "portal": "east", "x": 42, "y": 5}]}, json.loads(path.read_text()))
            (queue / "done" / request_id).write_text("ok\n")
            (queue / "move-results" / request_id).write_text("rejected=cancelled\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(self.state, {})), \
             patch("beidou_pilot.quick_move.NativeObserver", return_value=observer), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "instance", 7, "map", "200")
            self.assertEqual("cancelled", error.exception.code)
            self.assertTrue(error.exception.details["request_id"])

    def test_plugin_driver_session_is_sidecar(self):
        from beidou_pilot.bot_package import is_bot_sidecar

        root = "Z:\\opt\\beidou-pilot\\bot"
        driver = {"id": "driver", "status": "running", "module_root": root, "modules": [{"name": "lib.growth_admission"}]}
        main = {
            "id": "main",
            "status": "running",
            "module_root": root,
            "modules": [{"name": "lib.plugin_host"}, {"name": "lib.growth_admission"}],
        }
        self.assertTrue(is_bot_sidecar(driver))
        self.assertFalse(is_bot_sidecar(main))

    def test_idle_ignores_plugin_driver_session(self):
        root = "Z:\\opt\\beidou-pilot\\bot"
        state = {"scripts": [
            {"id": "main", "status": "running", "module_root": root,
             "modules": [{"name": "lib.plugin_host"}, {"name": "lib.idle"}]},
            {"id": "driver", "status": "running", "module_root": root,
             "modules": [{"name": "lib.growth_admission"}]},
        ]}
        def publish(queue, kind, request_id, *args):
            self.assertEqual("stop", kind)
            self.assertEqual("main", args[1])
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(state, {})), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            self.assertEqual("idle", quick_idle(self.backend, "instance", 7)["status"])

    def test_idle_waits_for_receipt(self):
        def publish(queue, kind, request_id, *args):
            self.assertEqual("stop", kind)
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(self.state, {})), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            self.assertEqual("idle", quick_idle(self.backend, "instance", 7)["status"])

    def test_missing_executor_requires_independent_coordinator_confirmation(self):
        goal = {"kind": "idle", "status": "ready", "character_id": 7}
        observer = {"id": "resident-primary-goal", "status": "running", "return_value": goal}
        state = {
            "scripts": [{"id": "old", "status": "failed", "control_released": True}],
            "observers": [observer],
        }
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(state, {})), \
             patch("beidou_pilot.quick_move.publish_quick_command") as publish:
            self.assertEqual("idle", quick_idle(self.backend, "instance", 7)["status"])
            for changes in (
                {"status": "waiting_release"}, {"status": "transaction_unknown"}, {"status": "stopped"},
                {"character_id": 8}, {"executor_session_id": "old"},
            ):
                with self.subTest(changes=changes):
                    observer["return_value"] = goal | changes
                    with self.assertRaises(ClientError) as error:
                        quick_idle(self.backend, "instance", 7)
                    self.assertEqual("idle_not_confirmed", error.exception.code)
            publish.assert_not_called()
