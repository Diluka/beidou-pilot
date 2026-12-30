"""快捷补给只向本次运行的唯一 Agent 主控提交一次，按本轮事件确认。"""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.cli import dispatch, parser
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

    def test_map_transition_queues_for_the_same_character_without_claiming_success(self):
        self.files.state.update(ready=False, map_id=None, position=None)
        for character in (None, {"id": 8}):
            self.files.state["character"] = character
            self.files.publish()
            with self.assertRaises(ClientError):
                quick_supply(self.backend)
        self.files.state["character"] = {"id": 4}
        self.files.publish()
        status = dispatch(self.backend, parser().parse_args(["script", "status"]))
        self.assertEqual((status["ready"], status["command_session_id"]), (False, "manager"))
        with patch("beidou_pilot.supply_supervisor.SupplySupervisor.await_result", side_effect=AssertionError):
            reply = quick_supply(self.backend)
        self.assertEqual((reply["status"], reply["request_id"]), ("queued", self.command()))

    def test_only_explicit_potion_handoff_keeps_inbox_while_single_script_runs(self):
        short = {"id": "short", "status": "running"}
        payload = {"done": True, "command_handoff": True, "character_id": 4,
                   "operation": {"kind": "pet_mp"}, "resume": {"kind": "potion"}}
        manager = dict(self.manager, status="completed", reason="script_returned", control_released=True,
                       return_reason="agent_handoff", return_value=payload)
        for scripts in ([short], [self.manager, short], [manager, short, dict(short, id="other")],
                        [dict(manager, return_value=dict(payload, operation={"kind": "redeem"})), short]):
            self.files.state["scripts"] = scripts
            self.files.publish()
            with self.subTest(scripts=scripts), self.assertRaises(ClientError):
                quick_supply(self.backend)
        self.files.state["scripts"] = [manager, short]
        self.files.publish()
        reply = quick_supply(self.backend)
        self.assertEqual((reply["status"], reply["request_id"]), ("queued", self.command()))

    def test_released_manager_receives_one_command_during_workflow_lease(self):
        for action in ("agent", "reward", "advance"):
            payload = {"done": True, "command_handoff": True, "character_id": 4}
            if action != "agent":
                payload["session"] = self.manager["id"]
            handoff = dict(self.manager, status="completed", reason="script_returned", control_released=True,
                           return_reason=f"{action}_handoff", return_value=payload)
            self.files.state["scripts"] = [handoff]
            self.files.publish()
            status = dispatch(self.backend, parser().parse_args(["script", "status"]))
            self.assertEqual(status["command_session_id"], self.manager["id"])
            self.assertEqual(status["character_id"], 4)
        lease = self.backend.paths.control_lease
        lease.write_text("already held")
        with patch("beidou_pilot.supply_supervisor.SupplySupervisor.await_result", side_effect=AssertionError):
            reply = quick_supply(self.backend)
        self.assertEqual(reply["status"], "queued")
        self.assertEqual(reply["request_id"], self.command())
        self.assertEqual(lease.read_text(), "already held")

    def test_potion_handoff_keeps_inbox_for_all_valid_handoff_reasons(self):
        payload = {"done": True, "command_handoff": True, "character_id": 4,
                   "operation": {"kind": "pet_hp"}, "resume": {"kind": "potion"}}
        for reason in ("agent_handoff", "reward_handoff", "advance_handoff"):
            with self.subTest(reason=reason):
                handoff = dict(self.manager, status="completed", reason="script_returned", control_released=True,
                               return_reason=reason, return_value=dict(payload))
                if reason != "agent_handoff":
                    handoff["return_value"]["session"] = self.manager["id"]
                self.files.state["scripts"] = [handoff, {"id": "potion", "status": "running"}]
                self.files.publish()
                with patch("beidou_pilot.supply_supervisor.SupplySupervisor.await_result", side_effect=AssertionError):
                    reply = quick_supply(self.backend)
                self.assertEqual((reply["status"], reply["request_id"]), ("queued", self.command()))
                for path in self.queue.glob("slot*.cmd"):
                    path.unlink()

    def test_short_queue_congestion_does_not_replace_or_duplicate_requests(self):
        for slot in range(1, 9):
            (self.queue / f"slot{slot}.cmd").write_text("previous")
        self.manager.update(status="completed", reason="script_returned", control_released=True,
                            return_reason="agent_handoff", return_value={"done": True, "command_handoff": True,
                                                                          "character_id": 4})
        self.files.state["scripts"] = [self.manager]
        self.files.publish()
        claimed = self.queue / "slot1.processing"
        with patch("beidou_pilot.quick_mailbox.time.sleep",
                   side_effect=lambda _: (self.queue / "slot1.cmd").rename(claimed)):
            reply = quick_supply(self.backend)
        self.assertEqual(claimed.read_text(), "previous")
        commands = [path.read_text() for path in self.queue.glob("*.cmd")]
        self.assertEqual(commands.count("previous"), 7)
        self.assertEqual(sum(reply["request_id"] in command for command in commands), 1)

    def test_old_cancelled_foreign_or_superseded_handoff_has_no_receiver(self):
        payload = {"done": True, "command_handoff": True, "character_id": 4, "session": "manager"}
        handoff = dict(self.manager, status="completed", reason="script_returned", control_released=True,
                       return_reason="reward_handoff", return_value=payload)
        for scripts in (
            [dict(handoff, return_value=dict(payload, command_handoff=False))],
            [dict(handoff, return_value=dict(payload, character_id=5))],
            [dict(handoff, return_value=dict(payload, session="old"))],
            [dict(handoff, control_released=False)], [dict(handoff, reason="cancelled")],
            [handoff, dict(handoff, id="next", status="failed")],
            [handoff, self.worker], [handoff, dict(self.manager, module_root="/work/scripts")],
        ):
            self.files.state["scripts"] = scripts
            self.files.publish()
            with self.subTest(scripts=scripts), self.assertRaises(ClientError):
                quick_supply(self.backend)
        self.assertFalse(list(self.queue.glob("*.cmd")))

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
