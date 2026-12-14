import json
import os
from contextlib import nullcontext
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

from beidou_pilot.errors import ClientError
from beidou_pilot.quick_supply import quick_supply


class QuickSupplyTest(unittest.TestCase):
    def test_live_agent_reports_only_matching_supply_outcome(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            queue = root / "bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()
            (root / "runtime/bridge").mkdir(parents=True)
            script = {
                "id": "manager",
                "status": "running",
                "module_root": r"Z:\opt\beidou-pilot\bot",
                "modules": [{"name": "lib.agent.manager"}, {"name": "lib.agent.scheduler"}],
            }
            state = {"run_id": "run", "instance_id": "instance", "scripts": [script]}
            (root / "runtime/bridge/state.json").write_text(json.dumps(state))

            def events():
                command = dict(line.split("=", 1) for line in (queue / "slot1.cmd").read_text().splitlines())
                self.assertEqual(command["kind"], "supply")
                self.assertEqual(command["session_id"], "manager")
                self.assertEqual(command["character_id"], "7")
                return [
                    {"type": "agent/supply", "data": {"request_id": "other", "status": "complete"}},
                    {"type": "agent/supply", "data": {"request_id": command["id"], "status": "partial_safe"}},
                ]

            with (
                patch.dict(os.environ, RUN_ID="run", BEIDOU_WORKBENCH_ENV="live"),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_supply.quick_observe", return_value=(state, {"id": 7})),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._events", side_effect=events),
            ):
                self.assertEqual(quick_supply(SimpleNamespace(root=root))["status"], "partial")

    def test_mailbox_binding_and_structured_outcome(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bot/queue/done").mkdir(parents=True)
            (root / "bot/queue/rejected").mkdir()
            (root / "runtime/bridge").mkdir(parents=True)
            (root / "runtime/bridge/state.json").write_text(json.dumps({"run_id": "run", "instance_id": "instance"}))
            backend = SimpleNamespace(
                root=root,
                name="gui",
                instance="default",
                runtime=SimpleNamespace(character_id=7),
            )
            state = {
                "run_id": "run",
                "instance_id": "instance",
                "ready": True,
                "character": {"id": 7},
                "scripts": [{"id": "session", "status": "running", "modules": [{"name": "lib.idle"}]}],
            }

            def process(supervisor, slot, processing, request):
                command = (root / "bot/queue/slot1.cmd").read_text()
                self.assertIn("id=" + request.request_id + "\n", command)
                self.assertIn("session_id=session\ncharacter_id=7\n", command)
                supervisor._write_fence(request, "completed", "already-full", "已满")

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_mailbox.BridgeClient") as bridge,
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process", process),
            ):
                bridge.return_value.snapshot.return_value = state
                self.assertEqual(quick_supply(backend), {"status": "already_full", "message": "已满"})
                bridge.return_value.snapshot.return_value = dict(state, instance_id="another")
                with self.assertRaises(ClientError) as error:
                    quick_supply(backend)
                self.assertEqual(error.exception.code, "supply_identity")
                self.assertFalse((root / "bot/queue/slot2.cmd").exists())

    def test_can_continue_same_run_automatic_retreat_without_mailbox_consumer(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bot").mkdir()
            (root / "runtime/bridge").mkdir(parents=True)
            (root / "runtime/bridge/state.json").write_text(json.dumps({"run_id": "run", "instance_id": "instance"}))
            (root / "bot/state.json").write_text(json.dumps({"session_id": "retreated"}))
            event = {"type": "supply/retreat", "data": {
                "session_id": "retreated", "reason": "low", "result": "arrived", "map_id": 1, "goal": 1,
                "character_id": 7,
            }}
            events_path = root / "bot/events.jsonl"
            events_path.write_text(json.dumps(event) + "\n")
            script = {"id": "retreated", "status": "completed", "control_released": True,
                      "modules": [{"name": "lib.idle"}]}
            state = {"run_id": "run", "instance_id": "instance", "scripts": [script], "held_keys": []}
            backend = SimpleNamespace(root=root)

            def cycle(session_id, *, apply):
                self.assertEqual(session_id, "retreated")
                self.assertFalse((root / "bot/queue").exists(), "never post a command to a stopped Bot")
                self.assertEqual((root / "state/maple-input.lease").exists(), apply)
                self.assertEqual(os.environ.get("BEIDOU_CONTROL_LEASE_CHARACTER_ID"), "7" if apply else None)
                return {"status": "resume_requested"} if apply else {"dry_run": True}

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_supply.quick_observe", return_value=(state, {"id": 7})),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._data", return_value={**state, "script": script}),
                patch("beidou_pilot.supply_supervisor._run_supply_tool", side_effect=cycle) as run,
            ):
                self.assertEqual(quick_supply(backend)["status"], "completed")
                self.assertEqual(run.call_count, 2)
                for update in ({"character_id": 8}, {"character_id": None}, {"request_id": "existing-explicit-request"}):
                    events_path.write_text(json.dumps({**event, "data": {**event["data"], **update}}) + "\n")
                    with self.assertRaisesRegex(ClientError, "没有当前角色可接续的自动低补给撤退"):
                        quick_supply(backend)
                state["scripts"] = []
                with self.assertRaisesRegex(ClientError, "没有可确认的撤退交接"):
                    quick_supply(backend)
                self.assertEqual(run.call_count, 2)
