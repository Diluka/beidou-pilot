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
                self.assertEqual(quick_supply(backend, "instance", 7), {"status": "already_full", "message": "已满"})
                with self.assertRaises(ClientError):
                    quick_supply(backend, "wrong", 7)
