"""通过实际子进程入口验证 open 的原生阶段观察边界。"""

import fcntl
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from .test_bridge import BridgeFiles


class NativeStageContract(unittest.TestCase):
    def setUp(self) -> None:
        temporary = self.enterContext(tempfile.TemporaryDirectory())
        self.files = BridgeFiles(Path(temporary))
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.backend = Backend(self.files.root)
        self.request = self.files.directory / "observation-request.txt"

    def test_unanswered_native_stage_request_crosses_engine_as_transient_report(self) -> None:
        report = self.backend.read("stage", "--open-deadline", str(time.monotonic() + .5))
        request = self.request.read_text().split()
        self.assertEqual("stage", request[3])
        self.assertEqual("STARTING", report["stage"])
        self.assertTrue(report["running"])
        self.assertEqual(self.files.runtime["run_id"], report["client"]["run_id"])
        error = report["observation_error"]
        self.assertEqual("native_observation_timeout", error["code"])
        self.assertEqual({"domain": "stage", "request_id": request[2]}, error["details"])

    def test_missing_snapshot_and_busy_lane_remain_transient_without_publishing(self) -> None:
        snapshot = self.files.directory / "state.json"
        snapshot.unlink()
        starting = self.backend.read("stage", "--open-deadline", str(time.monotonic() + .5))
        self.assertEqual("STARTING", starting["stage"])
        self.assertEqual("native_observation_not_ready", starting["observation_error"]["code"])
        self.files.publish()
        with (self.files.directory / "observation.lock").open("a") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            busy = self.backend.read("stage", "--open-deadline", str(time.monotonic() + .5))
        self.assertEqual("STARTING", busy["stage"])
        self.assertEqual("native_observation_busy", busy["observation_error"]["code"])
        self.assertFalse(self.request.exists())

    def test_invalid_native_response_still_fails_the_actual_engine(self) -> None:
        (self.files.directory / "observation.json").write_text("not JSON")
        with self.assertRaises(ClientError) as failed:
            self.backend.read("stage", "--open-deadline", str(time.monotonic() + .5))
        self.assertEqual("backend_failed", failed.exception.code)
        self.assertEqual("stage", failed.exception.details["engine"])

    def test_expired_open_deadline_does_not_publish_a_request(self) -> None:
        report = self.backend.read("stage", "--open-deadline", str(time.monotonic()))
        self.assertEqual("STARTING", report["stage"])
        self.assertFalse(self.request.exists())
