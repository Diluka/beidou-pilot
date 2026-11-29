"""实例级任务控制租约合同。"""

import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.bridge import BridgeClient
from beidou_pilot.cli import control
from beidou_pilot.control_lease import TOKEN_ENV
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
