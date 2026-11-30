"""Quick movement submission and request-bound terminal contract."""
import contextlib
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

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
            from beidou_pilot.backend import ClientError
            with self.assertRaises(ClientError) as error:
                quick_move(self.backend, "instance", 7, "map", "200")
            self.assertEqual("cancelled", error.exception.code)
            self.assertTrue(error.exception.details["request_id"])

    def test_idle_waits_for_receipt(self):
        def publish(queue, kind, request_id, *args):
            self.assertEqual("stop", kind)
            (queue / "done" / request_id).write_text("ok\n")
        with patch("beidou_pilot.cli.control", return_value=contextlib.nullcontext()), \
             patch("beidou_pilot.quick_move.quick_observe", return_value=(self.state, {})), \
             patch("beidou_pilot.quick_move.publish_quick_command", side_effect=publish):
            self.assertEqual("idle", quick_idle(self.backend, "instance", 7)["status"])
