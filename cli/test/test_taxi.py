"""固定出租车白名单、一次性点击与结果 fence 合同。"""

import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import taxi
from beidou_pilot.backend import ClientError


INTRO = {
    "npc_id": 1012000,
    "dialog_type": 0,
    "choices": [],
    "lines": [taxi.POLICIES["henesys-ellinia"].introduction],
}
MENU = {
    "npc_id": 1012000,
    "dialog_type": 4,
    "lines": [],
    "choices": [{"link_id": link, "text": text} for link, text in taxi.POLICIES["henesys-ellinia"].choices],
}
CONFIRM = {
    "npc_id": 1012000,
    "dialog_type": 1,
    "choices": [],
    "lines": [taxi.POLICIES["henesys-ellinia"].confirmation],
}


def scene(map_id=100000000, mesos=20000):
    return {
        "map": {"id": map_id},
        "character": {"id": 7, "job": 200, "mesos": mesos},
        "dialog": {"open": None},
        "npcs": [{"template_id": 1012000, "visible": True, "dx": 50, "dy": 0}],
    }


class FakeBackend:
    def __init__(self, root: Path, dialogs):
        self.root = root
        self.name = "beidou"
        self.instance = "default"
        self.paths = SimpleNamespace(runtime_directory=root / "runtime")
        self.paths.runtime_directory.mkdir(parents=True, exist_ok=True)
        self.dialogs = iter(dialogs)

    def read(self, domain):
        if domain == "shop":
            return {"open": False}
        if domain == "dialog":
            return next(self.dialogs)
        raise AssertionError(domain)


class FakeBridge:
    def __init__(self, states):
        self.states = iter(states)

    def snapshot(self):
        return next(self.states)


def native(map_id=100000000, generation=4):
    return {
        "ready": True,
        "instance_id": "instance",
        "run_id": "run",
        "scene_generation": generation,
        "map_id": map_id,
        "character": {"id": 7},
        "scripts": [],
        "command": {"status": "idle"},
        "held_keys": [],
    }


class FixedTaxiTest(unittest.TestCase):
    def test_status_reports_persisted_unknown_without_game_input(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [])
            pending = taxi._pending_path(backend)
            pending.write_text('{"policy":"henesys-ellinia","stage":"confirmation_sent"}\n')
            self.assertEqual(taxi.status(backend)["status"], "unknown")
            self.assertEqual(taxi.status(backend)["pending"]["stage"], "confirmation_sent")

    def test_exact_policy_clicks_once_and_confirms_map_generation_and_fare(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19200)]),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(
                    taxi.dialogs, "act", side_effect=lambda _b, action, selector=None: calls.append((action, selector))
                ),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(result["mesos_after"], 19200)
            self.assertEqual(calls, [("talk", "1012000"), ("next", None), ("select", "2"), ("yes", None)])
            self.assertFalse((backend.paths.runtime_directory / "fixed-taxi-pending.json").exists())

    def test_preflight_rejection_never_clicks_or_creates_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [])
            with (
                patch.object(taxi, "BridgeClient", return_value=FakeBridge([native(101000000), native(101000000)])),
                patch.object(taxi, "collect", return_value=scene(101000000)),
                patch.object(taxi.dialogs, "talk") as talk,
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_source_mismatch")
            talk.assert_not_called()
            self.assertFalse((backend.paths.runtime_directory / "fixed-taxi-pending.json").exists())

    def test_unreleased_input_rejects_before_contact_and_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [])
            busy = native()
            busy["held_keys"] = ["left"]
            with (
                patch.object(taxi, "BridgeClient", return_value=FakeBridge([native(), busy])),
                patch.object(taxi, "collect") as collect,
                patch.object(taxi.dialogs, "talk") as talk,
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "input_busy")
            collect.assert_not_called()
            talk.assert_not_called()
            self.assertFalse(taxi._pending_path(backend).exists())

    def test_talk_pre_dispatch_rejection_does_not_leave_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [])
            with (
                patch.object(taxi, "BridgeClient", return_value=FakeBridge([native(), native()])),
                patch.object(taxi, "collect", return_value=scene()),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=ClientError("npc_offscreen", "NPC仍在画外，未发送点击。"),
                ),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "npc_offscreen")
            self.assertFalse(taxi._pending_path(backend).exists())

    def test_pending_fence_survives_a_new_client_run(self):
        with tempfile.TemporaryDirectory() as directory:
            instance = Path(directory) / "runtime" / "default"
            first = FakeBackend(instance / "run-one", [])
            second = FakeBackend(instance / "run-two", [])
            pending = taxi._pending_path(first)
            pending.write_text('{"policy":"henesys-ellinia","stage":"confirmation_sent"}\n')
            self.assertEqual(pending, taxi._pending_path(second))
            self.assertEqual(taxi.status(second)["status"], "unknown")

    def test_native_identity_change_before_yes_stops_without_confirmation(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            changed = native()
            changed["ready"] = False
            bridge = FakeBridge([native(), native(), native(), changed])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene()]),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(
                    taxi.dialogs, "act", side_effect=lambda _b, action, selector=None: calls.append((action, selector))
                ),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_result_unknown")
            self.assertNotIn(("yes", None), calls)
            self.assertEqual(json.loads(taxi._pending_path(backend).read_text())["stage"], "confirmation_opened")

    def test_identity_change_after_yes_is_unknown_and_keeps_fence(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            changed = native(101000000, 5)
            changed["run_id"] = "new-run"
            bridge = FakeBridge([native(), native(), native(), native(), changed])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene()]),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(
                    taxi.dialogs, "act", side_effect=lambda _b, action, selector=None: calls.append((action, selector))
                ),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_result_unknown")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertTrue(taxi._pending_path(backend).exists())

    def test_target_snapshot_may_lag_native_scene_after_yes(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5), native(101000000, 5)])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(
                    taxi,
                    "collect",
                    side_effect=[scene(), scene(), scene(), scene(101000000, 19200)],
                ),
                patch.object(taxi.time, "sleep"),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(
                    taxi.dialogs, "act", side_effect=lambda _b, action, selector=None: calls.append((action, selector))
                ),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertFalse(taxi._pending_path(backend).exists())

    def test_wrong_fare_after_yes_is_unknown_and_does_not_repeat_confirmation(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19199)]),
                patch.object(taxi.time, "monotonic", side_effect=[0, 0, 5]),
                patch.object(taxi.time, "sleep"),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(
                    taxi.dialogs, "act", side_effect=lambda _b, action, selector=None: calls.append((action, selector))
                ),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_result_unknown")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertTrue(taxi._pending_path(backend).exists())

    def test_post_contact_mismatch_keeps_fence_and_blocks_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [{**INTRO, "npc_id": 999}])
            bridge = FakeBridge([native(), native()])
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", return_value=scene()),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, _target, before_dispatch=None: before_dispatch(),
                ) as talk,
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
                self.assertEqual(raised.exception.code, "taxi_result_unknown")
                pending = taxi._pending_path(backend)
                self.assertEqual(json.loads(pending.read_text())["stage"], "npc_opened")
                with self.assertRaises(ClientError) as replay:
                    taxi.fixed(backend, "henesys-ellinia")
                self.assertEqual(replay.exception.code, "taxi_result_unknown")
            self.assertEqual(talk.call_count, 1)


if __name__ == "__main__":
    unittest.main()
