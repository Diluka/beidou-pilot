"""快捷补给只向本次运行的唯一 Agent 主控提交一次，按本轮事件确认。"""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from beidou_pilot.quick_supply import quick_supply
from .test_bridge import BridgeFiles


class QuickSupplyTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.files = BridgeFiles(self.root)
        self.enterContext(patch.dict(os.environ, self.files.environment, BEIDOU_WORKBENCH_ENV="dev"))
        self.backend = Backend(self.root)
        self.queue = self.root / "bot/queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.manager = {
            "id": "manager",
            "status": "running",
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}, {"name": "lib.agent.scheduler"}],
        }
        self.worker = dict(self.manager, id="worker", modules=[{"name": "lib.agent.scheduler"}])
        self.files.state["scripts"] = [self.manager, self.worker]
        self.files.publish()

    def command(self):
        command = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
        self.assertEqual(command["kind"], "supply")
        self.assertEqual(command["session_id"], "manager")
        self.assertEqual(command["character_id"], str(self.files.runtime["character_id"]))
        self.assertFalse((self.queue / "slot2.cmd").exists())
        return command["id"]

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_live_agent_reports_only_matching_supply_outcome(self):
        def events():
            return [
                {"type": "agent/supply", "data": {"request_id": "other", "status": "complete"}},
                {"type": "agent/supply", "data": {"request_id": self.command(), "status": "partial_safe"}},
            ]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events):
            self.assertEqual(quick_supply(self.backend)["status"], "partial")

    def test_agent_completion_is_confirmed_for_current_character(self):
        def events():
            return [{"type": "agent/supply", "data": {"request_id": self.command(), "status": "complete"}}]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events):
            self.assertEqual(quick_supply(self.backend)["status"], "completed")

    def test_character_change_invalidates_delayed_completion(self):
        def events():
            self.files.state["character"]["id"] += 1
            self.files.publish()
            return [{"type": "agent/supply", "data": {"request_id": self.command(), "status": "complete"}}]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events):
            with self.assertRaises(ClientError) as error:
                quick_supply(self.backend)
        self.assertEqual(error.exception.code, "supply_not_confirmed")
        self.assertEqual(error.exception.details["request_id"], self.command())
        fence = next((self.root / "bot/supply/fences").glob("*.json"))
        self.assertEqual(json.loads(fence.read_text())["status"], "unknown")

    def test_only_one_running_bundled_manager_can_receive_requests(self):
        other = dict(self.manager, id="probe", module_root="/work/scripts")
        for scripts in (
            [], [self.worker], [other], [dict(self.manager, status="completed", control_released=True)],
            [self.manager, other], [self.manager, dict(self.manager, id="duplicate")],
        ):
            self.files.state["scripts"] = scripts
            self.files.publish()
            with self.subTest(scripts=scripts), self.assertRaises(ClientError) as error:
                quick_supply(self.backend)
            self.assertEqual(error.exception.code, "input_busy")
            self.assertFalse((self.queue / "slot1.cmd").exists())
