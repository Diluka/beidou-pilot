"""快捷补给只向本次运行的唯一 Agent 主控提交一次，按本轮事件确认。"""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.client_views import script_status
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

    def handoff(self, reason="agent_handoff", **fields):
        sender = "agent-operation" if reason == "agent_handoff" else reason.removesuffix("_handoff")
        (self.queue.parent / f"{sender}.request").write_text(self.manager["id"] + "\n")
        payload = {"done": True, "character_id": 4, "command_handoff": True, **fields}
        if reason != "agent_handoff":
            payload.setdefault("session", self.manager["id"])
        return dict(self.manager, status="completed", reason="script_returned", control_released=True,
                    return_reason=reason, return_value=payload)

    def test_transition_still_requires_the_bound_character(self):
        self.files.state.update(ready=False, map_id=None, position=None)
        for character in (None, {"id": 8}, {"id": 4.0}):
            self.files.state["character"] = character
            self.files.publish()
            with self.subTest(character=character), self.assertRaises(ClientError):
                quick_supply(self.backend)
        self.files.state["character"] = {"id": 4}
        self.files.publish()
        status = script_status(self.backend)
        self.assertEqual((status["ready"], status["command_session_id"]), (False, "manager"))
        with patch("beidou_pilot.supply_supervisor.SupplySupervisor.await_result", side_effect=AssertionError):
            reply = quick_supply(self.backend)
        self.assertEqual((reply["status"], reply["request_id"]), ("queued", self.command()))

    def test_handoff_keeps_mailbox_during_an_existing_lease_and_pet_script(self):
        lease = self.backend.paths.control_lease
        lease.write_text("already held")
        for reason in ("agent_handoff", "reward_handoff", "advance_handoff"):
            for kind in (None, "pet_hp", "pet_mp"):
                with self.subTest(reason=reason, kind=kind):
                    scripts = [self.handoff(reason)]
                    if kind:
                        scripts = [self.handoff(reason, operation={"kind": kind}, resume={"kind": "potion"}),
                                   {"id": "short", "status": "running"}]
                    self.files.state["scripts"] = scripts
                    self.files.publish()
                    status = script_status(self.backend)
                    self.assertEqual((status["command_session_id"], status["character_id"]), ("manager", 4))
                    with patch("beidou_pilot.supply_supervisor.SupplySupervisor.await_result", side_effect=AssertionError):
                        reply = quick_supply(self.backend)
                    self.assertEqual((reply["status"], reply["request_id"]), ("queued", self.command()))
                    self.assertEqual(lease.read_text(), "already held")
                    (self.queue / "slot1.cmd").unlink()

    def test_unknown_script_or_incomplete_handoff_cannot_receive(self):
        short = {"id": "short", "status": "running"}
        potion = self.handoff(operation={"kind": "pet_mp"}, resume={"kind": "potion"})
        for scripts in (
            [short], [self.manager, short], [potion, short, dict(short, id="other")],
            [potion, dict(short, modules=[])], [self.handoff(operation={"kind": "pet_hp"}), short],
            [self.handoff(operation={"kind": "redeem"}, resume={"kind": "potion"}), short],
            [self.handoff(command_handoff=False)], [self.handoff(done=False)], [self.handoff(character_id=5)],
            [self.handoff("reward_handoff", session="old")], [self.handoff("advance_handoff", session="old")],
            [dict(potion, control_released=False)], [dict(potion, reason="cancelled")], [dict(potion, error="error")],
            [potion, dict(potion, id="next", status="failed")], [potion, self.worker],
            [potion, dict(self.manager, module_root="/work/scripts")],
        ):
            self.files.state["scripts"] = scripts
            self.files.publish()
            with self.subTest(scripts=scripts), self.assertRaises(ClientError) as error:
                quick_supply(self.backend)
            self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse(list(self.queue.glob("*.cmd")))

    def test_brief_congestion_neither_replaces_nor_duplicates_requests(self):
        for slot in range(1, 9):
            (self.queue / f"slot{slot}.cmd").write_text("previous")
        self.files.state["scripts"] = [self.handoff()]
        self.files.publish()
        claimed = self.queue / "slot1.processing"
        with patch("beidou_pilot.quick_mailbox.time.sleep",
                   side_effect=lambda _: (self.queue / "slot1.cmd").rename(claimed)):
            reply = quick_supply(self.backend)
        self.assertEqual(claimed.read_text(), "previous")
        commands = [path.read_text() for path in self.queue.glob("*.cmd")]
        self.assertEqual(commands.count("previous"), 7)
        self.assertEqual(sum(reply["request_id"] in command for command in commands), 1)

    @patch.dict(os.environ, BEIDOU_WORKBENCH_ENV="live")
    def test_live_agent_reports_only_matching_supply_outcome(self):
        def events():
            return [
                {"type": "agent/supply", "data": {"request_id": "other", "status": "complete"}},
                {"type": "agent/supply", "data": {
                    "request_id": self.command(), "status": "partial_safe", "sold_slots": 2, "sold": 1700, "discarded": 3,
                }},
            ]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events):
            reply = quick_supply(self.backend)
            self.assertEqual(reply["status"], "partial")
            self.assertIn("已整槽出售 2 格。已丢弃无用禁售药 3 件。", reply["message"])

    def test_agent_completion_is_confirmed_for_current_character(self):
        def events():
            return [{"type": "agent/supply", "data": {"request_id": self.command(), "status": "complete"}}]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events):
            self.assertEqual(quick_supply(self.backend)["status"], "completed")

    def test_stop_after_acceptance_is_not_an_unknown_transaction(self):
        def events():
            return [{"type": "agent/supply", "data": {"request_id": self.command(), "status": "cancelled"}}]

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events), self.assertRaises(ClientError) as error:
            quick_supply(self.backend)
        self.assertEqual((error.exception.code, error.exception.details["request_id"]), ("cancelled", self.command()))

    def test_replaced_before_acceptance_is_not_an_unknown_transaction(self):
        def events():
            (self.queue / "rejected" / self.command()).write_text("rejected=superseded\n")
            return []

        with patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events), self.assertRaises(ClientError) as error:
            quick_supply(self.backend)
        self.assertEqual((error.exception.code, error.exception.details["request_id"]), ("superseded", self.command()))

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
