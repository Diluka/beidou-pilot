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
from beidou_pilot.supply_supervisor import SupplySupervisorError


class QuickSupplyTest(unittest.TestCase):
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
                read=lambda _: {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7}},
            )
            state = {
                "run_id": "run",
                "instance_id": "instance",
                "scripts": [{"id": "session", "status": "running", "modules": [{"name": "lib.idle"}]}],
            }
            preflights: list[str] = []

            def preflight(supervisor, request):
                self.assertEqual([], list((root / "bot/queue").glob("slot*.cmd")), "preflight must precede publish")
                preflights.append(request.request_id)
                return {"status": "ready"}

            def process(supervisor, slot, processing, request, *, preflighted=False):
                self.assertTrue(preflighted, "the explicit entry must not preflight twice")
                command = (root / "bot/queue/slot1.cmd").read_text()
                self.assertIn("id=" + request.request_id + "\n", command)
                self.assertIn("session_id=session\ncharacter_id=7\n", command)
                supervisor._write_fence(request, "completed", "already-full", "已满")

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_mailbox.BridgeClient") as bridge,
                patch("beidou_pilot.supply_supervisor.SupplySupervisor.preflight_request", preflight),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process", process),
            ):
                bridge.return_value.snapshot.return_value = state
                self.assertEqual(quick_supply(backend, "instance", 7), {"status": "already_full", "message": "已满"})
                command_id = (root / "bot/queue/slot1.cmd").read_text().splitlines()[0].split("=", 1)[1]
                self.assertEqual([command_id], preflights)
                with self.assertRaises(ClientError):
                    quick_supply(backend, "wrong", 7)
                self.assertEqual([command_id], preflights, "identity rejection happens before preflight")

    def test_preflight_rejection_never_publishes_bot_command(self):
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
                read=lambda _: {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7}},
            )
            state = {
                "run_id": "run",
                "instance_id": "instance",
                "scripts": [{"id": "session", "status": "running", "modules": [{"name": "lib.idle"}]}],
            }

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_mailbox.BridgeClient") as bridge,
                patch(
                    "beidou_pilot.supply_supervisor.SupplySupervisor.preflight_request",
                    return_value={"status": "rejected", "reason": "no_route"},
                ),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process") as process,
            ):
                bridge.return_value.snapshot.return_value = state
                with self.assertRaises(ClientError) as raised:
                    quick_supply(backend, "instance", 7)
            self.assertEqual("supply_preflight_failed", raised.exception.code)
            self.assertEqual("no_route", raised.exception.details["reason"])
            self.assertIn("未撤退", raised.exception.message)
            self.assertEqual([], list((root / "bot/queue").glob("slot*.cmd")), "a rejected preflight must not command the Bot")
            process.assert_not_called()

    def test_preflight_tool_error_maps_without_publishing(self):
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
                read=lambda _: {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7}},
            )
            state = {
                "run_id": "run",
                "instance_id": "instance",
                "scripts": [{"id": "session", "status": "running", "modules": [{"name": "lib.idle"}]}],
            }

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_mailbox.BridgeClient") as bridge,
                patch(
                    "beidou_pilot.supply_supervisor.SupplySupervisor.preflight_request",
                    side_effect=SupplySupervisorError("预检工具中断"),
                ),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process") as process,
            ):
                bridge.return_value.snapshot.return_value = state
                with self.assertRaises(ClientError) as raised:
                    quick_supply(backend, "instance", 7)
            self.assertEqual("supply_preflight_failed", raised.exception.code)
            self.assertIn("预检工具中断", raised.exception.message)
            self.assertEqual([], list((root / "bot/queue").glob("slot*.cmd")))
            process.assert_not_called()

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

            def supply_tool(arguments, *, apply):
                if arguments[:2] == ["preflight", "container"]:
                    self.assertFalse(apply)
                    self.assertEqual("--request-id", arguments[2])
                    self.assertNotIn("--decision", arguments)
                    self.assertFalse((root / "state/maple-input.lease").exists())
                    return {"status": "ready"}
                self.assertEqual(["cycle", "container", "--session", "retreated", "--apply"], arguments)
                self.assertTrue(apply)
                self.assertTrue((root / "state/maple-input.lease").exists())
                self.assertEqual(os.environ.get("BEIDOU_CONTROL_LEASE_CHARACTER_ID"), "7")
                self.assertEqual([], list((root / "bot/queue").glob("*.cmd")), "never post a command to a stopped Bot")
                return {"status": "resume_requested"}

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_supply.quick_observe", return_value=(state, {"id": 7})),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._data", return_value={**state, "script": script}),
                patch("beidou_pilot.supply_supervisor._run_supply_tool", side_effect=supply_tool) as run,
            ):
                self.assertEqual(quick_supply(backend, "instance", 7)["status"], "completed")
                self.assertEqual(run.call_count, 2)
                for update in ({"character_id": 8}, {"character_id": None}):
                    events_path.write_text(json.dumps({**event, "data": {**event["data"], **update}}) + "\n")
                    with self.assertRaisesRegex(ClientError, "没有当前角色可接续的自动低补给撤退"):
                        quick_supply(backend, "instance", 7)
                rejected = sorted((root / "bot/queue/rejected").iterdir())
                self.assertEqual(3, len(rejected), "stale explicit commands must be poisoned")
                state["scripts"] = []
                with self.assertRaisesRegex(ClientError, "没有可确认的撤退交接"):
                    quick_supply(backend, "instance", 7)
                self.assertEqual(run.call_count, 2)

    def test_preflight_failure_maps_to_structured_supply_error(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bot/queue/rejected").mkdir(parents=True)
            (root / "runtime/bridge").mkdir(parents=True)
            (root / "runtime/bridge/state.json").write_text(json.dumps({"run_id": "run", "instance_id": "instance"}))
            (root / "bot/state.json").write_text(json.dumps({"session_id": "retreated"}))
            script = {"id": "retreated", "status": "completed", "control_released": True,
                      "modules": [{"name": "lib.idle"}]}
            state = {"run_id": "run", "instance_id": "instance", "scripts": [script], "held_keys": []}
            backend = SimpleNamespace(root=root)

            def process(_supervisor, _slot, _processing, request, *, arrived_session=None):
                self.assertEqual("retreated", arrived_session)
                _supervisor._write_fence(request, "completed", "preflight:no_route", "补给预检未通过，未撤退：no_route")

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_supply.quick_observe", return_value=(state, {"id": 7})),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process", process),
            ):
                with self.assertRaises(ClientError) as raised:
                    quick_supply(backend, "instance", 7)
            self.assertEqual("supply_preflight_failed", raised.exception.code)
            self.assertEqual("no_route", raised.exception.details["reason"])
            self.assertIn("补给预检未通过", raised.exception.message)

    def test_no_transaction_recovery_maps_to_resumed_outcome(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bot/queue/rejected").mkdir(parents=True)
            (root / "runtime/bridge").mkdir(parents=True)
            (root / "runtime/bridge/state.json").write_text(json.dumps({"run_id": "run", "instance_id": "instance"}))
            (root / "bot/state.json").write_text(json.dumps({"session_id": "retreated"}))
            script = {"id": "retreated", "status": "completed", "control_released": True,
                      "modules": [{"name": "lib.idle"}]}
            state = {"run_id": "run", "instance_id": "instance", "scripts": [script], "held_keys": []}
            backend = SimpleNamespace(root=root)

            def process(_supervisor, _slot, _processing, request, *, arrived_session=None):
                _supervisor._write_fence(
                    request, "completed", "cycle:resumed_original", "补货未发生交易，已自动恢复原计划并请求回归狩猎。"
                )

            with (
                patch.dict(os.environ, {"RUN_ID": "run"}),
                patch("beidou_pilot.cli.control", return_value=nullcontext()),
                patch("beidou_pilot.quick_supply.quick_observe", return_value=(state, {"id": 7})),
                patch("beidou_pilot.supply_supervisor.SupplySupervisor._process", process),
            ):
                result = quick_supply(backend, "instance", 7)
            self.assertEqual("resumed", result["status"])
            self.assertIn("已自动恢复原计划", result["message"])
