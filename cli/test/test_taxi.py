"""固定出租车白名单、一次性点击与结果 fence 合同。"""

from itertools import count
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot import taxi, ui_workflow
from beidou_pilot.backend import ClientError


def rect(x):
    return {"left": x - 2, "right": x + 2, "top": 10, "bottom": 20}


INTRO = {
    "dialog_open": True,
    "npc_id": 1012000,
    "dialog_type": 0,
    "buttons": [{"control_id": 8193, "root_rect": rect(10)}],
    "choices": [],
    "lines": list(taxi.POLICIES["henesys-ellinia"].introduction_lines),
}
MENU = {
    "dialog_open": True,
    "npc_id": 1012000,
    "dialog_type": 4,
    "lines": list(taxi.POLICIES["henesys-ellinia"].menu_lines),
    "buttons": [],
    "choices": [
        {"link_id": link, "text": text, "root_rect": rect(20 + link * 10)}
        for link, text in taxi.POLICIES["henesys-ellinia"].choices
    ],
}
CONFIRM = {
    "dialog_open": True,
    "npc_id": 1012000,
    "dialog_type": 1,
    "buttons": [{"control_id": 6, "root_rect": rect(80)}],
    "choices": [],
    "lines": list(taxi.POLICIES["henesys-ellinia"].confirmation_lines),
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
        self.page = next(self.dialogs, None)
        self.lagging = False
        self.before_yes = None
        self.paid = False
        self.post_payment_reads = []

    def read(self, domain):
        if self.paid:
            self.post_payment_reads.append(domain)
            if domain == "observe":
                raise ClientError("native_observation_not_ready", "换图中")
        if domain == "stage":
            if self.page is CONFIRM and self.before_yes is not None:
                self.page = self.before_yes
            return {"game_geometry": {"x": 0, "y": 0, "width": 100, "height": 100}}
        if domain == "observe":
            return {}
        if domain == "shop":
            return {"open": False}
        if domain == "dialog":
            page = self.page
            if self.lagging:
                self.page = next(self.dialogs, page)
                self.lagging = False
            return page
        raise AssertionError(domain)


class FakeBridge:
    def __init__(self, states):
        self.states = iter(states)

    def snapshot(self, max_age=1.0):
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


def record_click(calls):
    def click(backend, x, y):
        action = {(10, 15): ("next", None), (40, 15): ("select", "2"), (80, 15): ("yes", None)}[x, y]
        calls.append(action)
        previous = backend.page
        backend.page = next(backend.dialogs, {"dialog_open": False})
        backend.lagging = backend.page is previous
        backend.paid = action[0] == "yes"

    return click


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
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(result["mesos_after"], 19200)
            self.assertEqual(backend.post_payment_reads, [])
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
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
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
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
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
                patch.object(ui_workflow.time, "sleep"),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertFalse(taxi._pending_path(backend).exists())

    def test_native_transition_after_yes_is_polled_until_target_ready(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            transition = native()
            transition.update(ready=False, character=None)
            bridge = FakeBridge([native(), native(), native(), native(), transition, native(101000000, 5)])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19200)]),
                patch.object(ui_workflow.time, "sleep"),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertFalse(taxi._pending_path(backend).exists())

    def test_confirmation_change_before_yes_keeps_fence_without_click(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native()])
            calls = []
            backend.before_yes = {**CONFIRM, "lines": ["另一个确认页面"]}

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
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_result_unknown")
            self.assertNotIn(("yes", None), calls)
            self.assertTrue(taxi._pending_path(backend).exists())

    def test_dialog_act_rechecks_expected_page_immediately_before_click(self):
        expected = {
            **CONFIRM,
            "buttons": [{"control_id": 6, "root_rect": {"left": 10, "top": 10, "right": 20, "bottom": 20}}],
        }
        changed = {**expected, "lines": ["另一个确认页面"]}

        class SwitchingBackend:
            def __init__(self):
                self.dialogs = iter([expected, changed])
                self.desktop_calls = []

            def read(self, domain):
                if domain == "dialog":
                    return next(self.dialogs)
                if domain == "stage":
                    return {"game_geometry": {"x": 0, "y": 0, "width": 100, "height": 100}}
                raise AssertionError(domain)

            def desktop(self, actions):
                self.desktop_calls.append(actions)
                return {}

        backend = SwitchingBackend()

        def require_expected(raw):
            if raw["lines"] != CONFIRM["lines"]:
                raise ClientError("dialog_changed", "对话已变化。")

        with self.assertRaises(ClientError) as raised:
            taxi.dialogs.act(backend, "yes", before_dispatch=require_expected)
        self.assertEqual(raised.exception.code, "dialog_changed")
        self.assertEqual(backend.desktop_calls, [])

    def test_wrong_fare_after_yes_is_unknown_and_does_not_repeat_confirmation(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19199)]),
                patch.object(ui_workflow.time, "monotonic", side_effect=count(step=5)),
                patch.object(ui_workflow.time, "sleep"),
                patch.object(
                    taxi.dialogs,
                    "talk",
                    side_effect=lambda _b, target, before_dispatch=None: (
                        before_dispatch(),
                        calls.append(("talk", target)),
                    ),
                ),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
            ):
                with self.assertRaises(ClientError) as raised:
                    taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(raised.exception.code, "taxi_result_unknown")
            self.assertEqual(calls.count(("yes", None)), 1)
            self.assertTrue(taxi._pending_path(backend).exists())

    def test_late_pages_and_lost_confirmation_receipt_only_observe(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, INTRO, MENU, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []

            def click(backend, x, y):
                record_click(calls)(backend, x, y)
                if backend.paid:
                    self.assertEqual(taxi.status(backend)["pending"]["stage"], "confirmation_sent")
                    raise ClientError("win32_input_not_confirmed", "输入回执丢失")

            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19200)]),
                patch.object(ui_workflow.time, "sleep"),
                patch.object(taxi.dialogs, "talk", side_effect=lambda _b, target, before_dispatch: before_dispatch()),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=click),
            ):
                result = taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(calls, [("next", None), ("select", "2"), ("yes", None)])
            self.assertEqual(taxi.status(backend)["status"], "idle")

    def test_incomplete_transition_is_not_a_different_destination(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []
            frames = []
            read = backend.read

            def transient(domain):
                if domain == "dialog" and frames:
                    return frames.pop(0)
                return read(domain)

            def click(backend, x, y):
                record_click(calls)(backend, x, y)
                if backend.page is MENU:
                    frames.extend([{"dialog_open": None}, {**MENU, "choices": []}])

            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19200)]),
                patch.object(backend, "read", side_effect=transient),
                patch.object(taxi.dialogs, "talk", side_effect=lambda _b, target, before_dispatch: before_dispatch()),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=click),
            ):
                self.assertEqual(taxi.fixed(backend, "henesys-ellinia")["status"], "completed")
            self.assertEqual(calls, [("next", None), ("select", "2"), ("yes", None)])

    def test_still_at_original_menu_may_select_again_but_only_pay_once(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, MENU, CONFIRM])
            bridge = FakeBridge([native(), native(), native(), native(), native(101000000, 5)])
            calls = []

            def click(backend, x, y):
                if x == 40 and ("select", "2") not in calls:
                    calls.append(("select", "2"))
                    return
                record_click(calls)(backend, x, y)

            with (
                patch.object(taxi, "BridgeClient", return_value=bridge),
                patch.object(taxi, "collect", side_effect=[scene(), scene(), scene(101000000, 19200)]),
                patch.object(taxi.dialogs, "talk", side_effect=lambda _b, target, before_dispatch: before_dispatch()),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=click),
                patch.object(ui_workflow.time, "monotonic", side_effect=count(step=2)),
            ):
                self.assertEqual(taxi.fixed(backend, "henesys-ellinia")["status"], "completed")
            self.assertEqual(calls, [("next", None), ("select", "2"), ("select", "2"), ("yes", None)])

    def test_stalled_intro_never_resends_next_or_selects_a_destination(self):
        with tempfile.TemporaryDirectory() as directory:
            backend = FakeBackend(Path(directory), [INTRO, INTRO])
            calls = []
            with (
                patch.object(taxi, "BridgeClient", return_value=FakeBridge([native(), native()])),
                patch.object(taxi, "collect", return_value=scene()),
                patch.object(ui_workflow.time, "monotonic", side_effect=count(step=5)),
                patch.object(taxi.dialogs, "talk", side_effect=lambda _b, target, before_dispatch: before_dispatch()),
                patch.object(taxi.dialogs.win32_input, "click_root", side_effect=record_click(calls)),
                self.assertRaises(ClientError) as raised,
            ):
                taxi.fixed(backend, "henesys-ellinia")
            self.assertEqual(calls, [("next", None)])
            self.assertEqual(raised.exception.details["taxi_result"], "unknown")
            self.assertEqual(raised.exception.details["workflow"]["step"], "taxi_next")
            self.assertEqual(taxi.status(backend)["status"], "unknown")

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
