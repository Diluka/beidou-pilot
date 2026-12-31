"""验证客户端服务读数的身份、超时和状态投影。"""

import os
from pathlib import Path
from threading import Event
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from beidou_pilot import client_views
from beidou_pilot.errors import ClientError


class ClientViewsTest(unittest.TestCase):
    def test_script_receiver_depends_on_bound_run_and_character_not_selected_session(self):
        backend = Mock(runtime=SimpleNamespace(run_id="run", character_id=7))
        manager = {
            "id": "a" * 32,
            "status": "running",
            "module_root": r"Z:\opt\beidou-pilot\bot",
            "modules": [{"name": "lib.agent.manager"}],
        }
        probe = {"id": "b" * 32, "status": "completed", "control_released": True}
        state = {
            "ready": True,
            "instance_id": "native",
            "command": {"status": "completed"},
            "held_keys": [],
            "script": manager,
            "scripts": [manager, probe],
            "observers": [],
        }
        with patch.object(client_views, "bridge_status", return_value=state):
            for run, instance, actor, ready, bound in (
                ("run", "native", 7, True, True),
                ("run", "native", 7, False, True),
                ("run", "native", 8, True, False),
                ("run", "native", 7.0, True, False),
                ("run", "native", None, False, False),
                ("run", "", 7, True, False),
                ("other", "native", 7, True, False),
            ):
                with self.subTest(run=run, instance=instance, actor=actor, ready=ready):
                    state.update(
                        run_id=run, instance_id=instance, character={"id": actor} if actor else None, ready=ready
                    )
                    report = client_views.script_status(backend, probe["id"])
                    self.assertEqual(report["character_id"], 7 if bound else None)
                    self.assertEqual(report["command_session_id"], manager["id"] if bound else None)
                    self.assertEqual(report["script"], probe)
                    self.assertEqual(report["held_keys"], [])
                    self.assertEqual(report["observers"], [])

    def test_status_rechecks_runtime_before_using_another_snapshot(self):
        runtime = SimpleNamespace(image="image", source_revision="revision", run_id="run")
        with (
            patch(
                "beidou_pilot.backend.load_runtime",
                side_effect=[runtime, ClientError("container_identity_changed", "旧运行")],
            ),
            patch("beidou_pilot.backend.Backend.read", return_value={"stage": "LOGIN", "running": True}) as read,
        ):
            self.assertEqual(client_views.read(Path.cwd(), client_views.status)["run_id"], "run")
            with self.assertRaises(ClientError) as failure:
                client_views.read(Path.cwd(), client_views.status)
            self.assertEqual(failure.exception.code, "container_identity_changed")
            read.assert_called_once_with("stage")

    def test_timed_out_result_is_discarded(self):
        release = Event()

        def blocked(_):
            release.wait(2)
            return {"sample": "stale"}

        with patch.object(client_views, "Backend"):
            try:
                with self.assertRaises(ClientError) as failure:
                    client_views.read(Path.cwd(), blocked, timeout=0.01)
                self.assertEqual(failure.exception.code, "query_timeout")
            finally:
                release.set()
            self.assertEqual(client_views.read(Path.cwd(), lambda _: {"sample": "fresh"}), {"sample": "fresh"})

    def test_shop_quote_preserves_maintenance_guard_and_skips_names(self):
        backend = Mock()
        with patch.dict(os.environ, BEIDOU_WORKBENCH_ENV=""), patch("beidou_pilot.shop.read_shop") as read:
            with self.assertRaises(ClientError) as failure:
                client_views.shop_status(backend, groups=True)
            self.assertEqual(failure.exception.code, "unsupported_capability")
            read.assert_not_called()
            os.environ["BEIDOU_WORKBENCH_ENV"] = "dev"
            client_views.shop_status(backend, groups=True)
            read.assert_called_once_with(backend, include_recharges=True, names=False)
