"""实例级任务控制租约合同。"""

import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.bridge import BridgeClient
from beidou_pilot.control import control
from beidou_pilot.control_lease import TOKEN_ENV, atomic_write_text, hold_workflow_lock
from beidou_pilot.errors import ClientError


class ControlLeaseContract(unittest.TestCase):
    def test_gui_control_requires_active_workflow_token(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state = root / "state"
            state.mkdir()
            lease = state / "maple-input.lease"
            lease.write_text(json.dumps({"token": "owner"}), encoding="utf-8")
            backend = SimpleNamespace(
                paths=SimpleNamespace(
                    state_directory=state,
                    input_lock=state / "maple-input.lock",
                    control_lease=lease,
                )
            )
            with self.assertRaises(ClientError):
                with control(backend, "talk"):
                    self.fail("foreign GUI command must not enter the workflow lease")
            with patch.dict("os.environ", {TOKEN_ENV: "owner"}):
                with control(backend, "talk"):
                    pass

    def test_atomic_writer_fsyncs_file_and_directory_without_fixed_temp_name(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "state/fence.json"
            real_fsync = __import__("os").fsync
            synced: list[int] = []

            def record(fd: int) -> None:
                synced.append(fd)
                real_fsync(fd)

            with patch("beidou_pilot.control_lease.os.fsync", side_effect=record):
                atomic_write_text(path, '{"status":"completed"}\n')
            self.assertEqual(path.read_text(encoding="utf-8"), '{"status":"completed"}\n')
            self.assertGreaterEqual(len(synced), 2)
            self.assertEqual(list(path.parent.glob("*.tmp")), [])

    def test_long_workflows_are_serialized_across_supervisors(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            lock = Path(temporary) / "state/maple-workflow.lock"
            with hold_workflow_lock(lock):
                with self.assertRaisesRegex(ClientError, "另一个长期编排"):
                    with hold_workflow_lock(lock):
                        self.fail("a second supervisor must not enter the active workflow")
            with hold_workflow_lock(lock):
                pass

    def test_bridge_control_requires_active_workflow_token(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "runtime/bridge").mkdir(parents=True)
            (root / "state").mkdir()
            lease = root / "state/maple-input.lease"
            lease.write_text(json.dumps({"token": "owner"}), encoding="utf-8")
            client = BridgeClient(root)
            with self.assertRaises(ClientError):
                with client._control():
                    self.fail("foreign script command must not enter the workflow lease")
            with patch.dict("os.environ", {TOKEN_ENV: "owner"}):
                with client._control():
                    pass


if __name__ == "__main__":
    unittest.main()
