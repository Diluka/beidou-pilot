"""NPC 对话身份确认与原生提交的离线合同。"""

from pathlib import Path
import unittest
from unittest.mock import patch

from beidou_pilot import dialogs
from beidou_pilot.errors import ClientError


class FakeBackend:
    root = Path("/")
    name = "beidou"
    instance = "default"

    def __init__(
        self,
        dialog: dict[str, object],
        shop: dict[str, object] | None = None,
        *,
        baseline_ui: dict[str, object] | None = None,
        current_ui: dict[str, object] | None = None,
    ) -> None:
        self.dialog = dialog
        self.shop = shop or {"open": False}
        empty_ui = {"windows": [], "dialog": {"focused_window": None, "keyboard_handler": None}}
        self.baseline_ui = baseline_ui or empty_ui
        self.current_ui = current_ui or empty_ui
        self.ui_reads = 0
        self.desktop_actions: list[list[dict[str, object]]] = []

    def read(self, name: str) -> dict[str, object]:
        if name == "dialog":
            return self.dialog
        if name == "shop":
            return self.shop
        if name == "ui":
            self.ui_reads += 1
            return self.baseline_ui if self.ui_reads == 1 else self.current_ui
        raise AssertionError(name)

    def desktop(self, actions: list[dict[str, object]]) -> None:
        self.desktop_actions.append(actions)


class DialogTalkContract(unittest.TestCase):
    def setUp(self) -> None:
        self.npc = {"template_id": 1012100, "object_id": 1000000002, "name": "赫丽娜", "x": -7, "y": -77}
        self.snapshot = {"npcs": [self.npc], "dialog": {"open": False}}

    def _native_request(self) -> dict[str, object]:
        return {
            "request_id": "request",
            "instance_id": "client-1",
            "run_id": "run-1",
            "pid": 364,
            "scene_generation": 7,
            "character_id": 4,
        }

    def _bridge_state(self) -> dict[str, object]:
        return {
            "instance_id": "client-1",
            "run_id": "run-1",
            "pid": 364,
            "scene_generation": 7,
            "character": {"id": 4},
        }

    def _duyi_window(self) -> dict[str, object]:
        return {
            "address": "0x16ab8344",
            "instance_ref": "0x16ab8344:0x21a30cbc:0x1b4075b0",
            "vtables": ["0xafd0c4", "0xafd078", "0xafd074"],
            "width": 290,
            "height": 541,
            "game_rect": {"left": 255, "top": 25, "right": 545, "bottom": 566},
            "buttons": [
                {"control_id": 2000, "enabled": True},
                {"control_id": 2031},
                {"control_id": 2030},
                {"control_id": 2032},
            ],
        }

    def _duyi_handler(self, window: dict[str, object], offset: int = 4) -> dict[str, object]:
        return {
            "address": hex(int(str(window["address"]), 16) + offset),
            "vtables": ["0xafd078"],
        }

    def _talk(self, backend: FakeBackend, *, error: ClientError | None = None) -> tuple[dict[str, object], object]:
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "BridgeClient") as bridge,
        ):
            if error is None:
                bridge.return_value.npc_talk.return_value = {"request_id": "request"}
            else:
                bridge.return_value.npc_talk.side_effect = error
            result = dialogs.talk(backend, "1012100")
        return result, bridge.return_value.npc_talk

    def test_native_talk_uses_exact_observed_npc_without_desktop_click(self) -> None:
        backend = FakeBackend({"npc_id": 1012100, "dialog_open": True, "focused_talk_dialog_open": True})
        result, native = self._talk(backend)
        self.assertEqual("opened", result["status"])
        native.assert_called_once_with(1000000002, 1012100, -7, -77)
        self.assertEqual([], backend.desktop_actions)

    def test_matching_open_window_skips_both_fence_and_native_call(self) -> None:
        for domain in ("shop", "dialog"):
            with self.subTest(domain=domain):
                opened = {"open": True, "npc_id": self.npc["template_id"]}
                snapshot = {**self.snapshot, "dialog": opened if domain == "dialog" else {"open": False}}
                backend = FakeBackend({}, shop=opened if domain == "shop" else None)
                with (
                    patch.object(dialogs, "collect", return_value=snapshot),
                    patch.object(dialogs, "BridgeClient") as bridge,
                ):
                    result = dialogs.talk(backend, "1012100", before_dispatch=lambda: self.fail("不应占用事务"))
                self.assertEqual(result["status"], "already_open")
                self.assertEqual(result[domain], opened)
                bridge.return_value.npc_talk.assert_not_called()

    def test_verified_generic_quest_proxy_confirms_new_focused_non_hans_dialog(self) -> None:
        backend = FakeBackend(
            {"npc_id": 9010000, "dialog_open": True, "focused_talk_dialog_open": True, "lines": ["任务列表"]}
        )
        result, _ = self._talk(backend)
        self.assertEqual("opened", result["status"])
        self.assertIs(result["npc"], self.npc)
        self.assertIs(result["dialog_npc_proxy"], True)
        self.assertEqual([], backend.desktop_actions)

    def test_target_shop_confirms_same_native_talk_request(self) -> None:
        backend = FakeBackend({"dialog_open": False})
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "BridgeClient") as bridge,
        ):

            def open_shop(*_arguments: object) -> dict[str, object]:
                backend.shop = {"open": True, "npc_id": 1012100}
                return {"request_id": "request"}

            bridge.return_value.npc_talk.side_effect = open_shop
            result = dialogs.talk(backend, "1012100")
        self.assertEqual("shop_opened", result["status"])
        bridge.return_value.npc_talk.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_duyi_native_talk_confirms_new_focused_custom_window(self) -> None:
        duyi = {"template_id": 9010009, "object_id": 1000000014, "name": "Duyi", "x": 5245, "y": -116}
        old = {"address": "0x1000", "instance_ref": "0x1000:0x10:0x20", "buttons": [{"control_id": 1}]}
        window = self._duyi_window()
        focus = {"address": window["address"], "instance_ref": window["instance_ref"]}
        handler = self._duyi_handler(window)
        backend = FakeBackend(
            {"dialog_open": False},
            baseline_ui={"windows": [old], "dialog": {"focused_window": old, "keyboard_handler": old}},
            current_ui={"windows": [old, window], "dialog": {"focused_window": focus, "keyboard_handler": handler}},
        )
        with (
            patch.object(dialogs, "collect", return_value={"npcs": [duyi], "dialog": {"open": False}}),
            patch.object(dialogs, "BridgeClient") as bridge,
        ):
            bridge.return_value.npc_talk.return_value = self._native_request()
            bridge.return_value.snapshot.return_value = self._bridge_state()
            result = dialogs.talk(backend, "9010009")
        self.assertEqual("npc_window_opened", result["status"])
        self.assertIs(window, result["window"])
        bridge.return_value.snapshot.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_custom_window_requires_new_focus_keyboard_buttons_and_sent_transport(self) -> None:
        duyi = {"template_id": 9010009, "object_id": 1000000014, "name": "Duyi", "x": 5245, "y": -116}
        old = {"address": "0x1000", "instance_ref": "old-window", "buttons": [{"control_id": 1}]}
        base_window = self._duyi_window()
        scenarios = (
            "existing",
            "unfocused",
            "no_keyboard",
            "no_buttons",
            "wrong_vtables",
            "wrong_size",
            "missing_control",
            "handler_plus_eight",
            "wrong_handler_vtable",
            "invalid_handler_address",
            "handler_instance_mismatch",
            "unrelated_modal",
            "transport_unknown",
        )
        for scenario in scenarios:
            with self.subTest(scenario=scenario):
                window = {**base_window, "buttons": list(base_window["buttons"])}
                focus: dict[str, object] | None = {"address": window["address"], "instance_ref": window["instance_ref"]}
                handler: dict[str, object] | None = self._duyi_handler(window)
                baseline_windows = [old]
                current_windows = [old, window]
                error = None
                if scenario == "existing":
                    baseline_windows = [old, window]
                elif scenario == "unfocused":
                    focus = {"address": "0x3000", "instance_ref": "other-window"}
                elif scenario == "no_keyboard":
                    handler = None
                elif scenario == "no_buttons":
                    window["buttons"] = []
                elif scenario == "wrong_vtables":
                    window["vtables"] = ["0xdeadbeef"]
                elif scenario == "wrong_size":
                    window["height"] = 540
                elif scenario == "missing_control":
                    window["buttons"] = [button for button in window["buttons"] if button["control_id"] != 2032]
                elif scenario == "handler_plus_eight":
                    handler = self._duyi_handler(window, 8)
                elif scenario == "wrong_handler_vtable":
                    handler["vtables"] = ["0xafd074"]
                elif scenario == "invalid_handler_address":
                    handler["address"] = "not-an-address"
                elif scenario == "handler_instance_mismatch":
                    handler["instance_ref"] = "other-window"
                elif scenario == "unrelated_modal":
                    modal = {
                        **window,
                        "address": "0x3000",
                        "instance_ref": "unrelated-window",
                        "buttons": list(window["buttons"]),
                    }
                    current_windows.append(modal)
                    focus = modal
                    handler = self._duyi_handler(modal)
                else:
                    error = ClientError("npc_talk_not_confirmed", "unknown", self._native_request())
                backend = FakeBackend(
                    {"dialog_open": False},
                    baseline_ui={
                        "windows": baseline_windows,
                        "dialog": {"focused_window": old, "keyboard_handler": old},
                    },
                    current_ui={
                        "windows": current_windows,
                        "dialog": {"focused_window": focus, "keyboard_handler": handler},
                    },
                )
                with (
                    patch.object(dialogs, "collect", return_value={"npcs": [duyi], "dialog": {"open": False}}),
                    patch.object(dialogs, "BridgeClient") as bridge,
                    patch.object(dialogs.time, "monotonic", side_effect=(0.0, 2.0)),
                    patch.object(dialogs.time, "sleep"),
                    self.assertRaises(ClientError) as raised,
                ):
                    if error is None:
                        bridge.return_value.npc_talk.return_value = self._native_request()
                    else:
                        bridge.return_value.npc_talk.side_effect = error
                    bridge.return_value.snapshot.return_value = self._bridge_state()
                    dialogs.talk(backend, "9010009")
                self.assertEqual("talk_not_confirmed", raised.exception.code)
                bridge.return_value.snapshot.assert_not_called()

    def test_non_duyi_npc_never_claims_same_custom_window_fingerprint(self) -> None:
        window = self._duyi_window()
        focus = {"address": window["address"], "instance_ref": window["instance_ref"]}
        backend = FakeBackend(
            {"dialog_open": False},
            baseline_ui={"windows": [], "dialog": {"focused_window": None, "keyboard_handler": None}},
            current_ui={
                "windows": [window],
                "dialog": {"focused_window": focus, "keyboard_handler": self._duyi_handler(window)},
            },
        )
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "BridgeClient") as bridge,
            patch.object(dialogs.time, "monotonic", side_effect=(0.0, 2.0)),
            patch.object(dialogs.time, "sleep"),
            self.assertRaises(ClientError) as raised,
        ):
            bridge.return_value.npc_talk.return_value = self._native_request()
            dialogs.talk(backend, "1012100")
        self.assertEqual("talk_not_confirmed", raised.exception.code)
        self.assertEqual(1, backend.ui_reads)
        bridge.return_value.snapshot.assert_not_called()

    def test_custom_window_rejects_changed_native_identity(self) -> None:
        duyi = {"template_id": 9010009, "object_id": 1000000014, "name": "Duyi", "x": 5245, "y": -116}
        window = self._duyi_window()
        focus = {"address": window["address"], "instance_ref": window["instance_ref"]}
        for field in ("instance_id", "run_id", "pid", "scene_generation", "character"):
            with self.subTest(field=field):
                backend = FakeBackend(
                    {"dialog_open": False},
                    baseline_ui={"windows": [], "dialog": {"focused_window": None, "keyboard_handler": None}},
                    current_ui={
                        "windows": [window],
                        "dialog": {"focused_window": focus, "keyboard_handler": self._duyi_handler(window)},
                    },
                )
                changed = self._bridge_state()
                changed[field] = {"id": 5} if field == "character" else "changed"
                with (
                    patch.object(dialogs, "collect", return_value={"npcs": [duyi], "dialog": {"open": False}}),
                    patch.object(dialogs, "BridgeClient") as bridge,
                    self.assertRaises(ClientError) as raised,
                ):
                    bridge.return_value.npc_talk.return_value = self._native_request()
                    bridge.return_value.snapshot.return_value = changed
                    dialogs.talk(backend, "9010009")
                self.assertEqual("talk_not_confirmed", raised.exception.code)

    def test_sent_transport_wraps_each_observation_error_as_unknown(self) -> None:
        duyi = {"template_id": 9010009, "object_id": 1000000014, "name": "Duyi", "x": 5245, "y": -116}
        window = self._duyi_window()
        focus = {"address": window["address"], "instance_ref": window["instance_ref"]}
        for observation in ("dialog", "shop", "ui", "snapshot"):
            with self.subTest(observation=observation):
                backend = FakeBackend(
                    {"dialog_open": False},
                    baseline_ui={"windows": [], "dialog": {"focused_window": None, "keyboard_handler": None}},
                    current_ui={
                        "windows": [window],
                        "dialog": {"focused_window": focus, "keyboard_handler": self._duyi_handler(window)},
                    },
                )
                original_read = backend.read
                read_counts: dict[str, int] = {}

                def read(name: str) -> dict[str, object]:
                    read_counts[name] = read_counts.get(name, 0) + 1
                    failure_call = {"dialog": 1, "shop": 2, "ui": 2}.get(observation)
                    if name == observation and read_counts[name] == failure_call:
                        raise ClientError("observation_failed", f"{name} failed", {"domain": name})
                    return original_read(name)

                with (
                    patch.object(dialogs, "collect", return_value={"npcs": [duyi], "dialog": {"open": False}}),
                    patch.object(dialogs, "BridgeClient") as bridge,
                    patch.object(backend, "read", side_effect=read),
                    self.assertRaises(ClientError) as raised,
                ):
                    bridge.return_value.npc_talk.return_value = self._native_request()
                    if observation == "snapshot":
                        bridge.return_value.snapshot.side_effect = ClientError(
                            "observation_failed", "snapshot failed", {"domain": "snapshot"}
                        )
                    else:
                        bridge.return_value.snapshot.return_value = self._bridge_state()
                    dialogs.talk(backend, "9010009")
                self.assertEqual("talk_not_confirmed", raised.exception.code)
                self.assertEqual("unknown", raised.exception.details["talk_result"])
                self.assertEqual(self._native_request(), raised.exception.details["request"])
                self.assertEqual("observation_failed", raised.exception.details["observation_error"]["code"])
                self.assertIn("observed_candidate", raised.exception.details)
                if observation == "snapshot":
                    self.assertIs(window, raised.exception.details["observed_candidate"])
                bridge.return_value.npc_talk.assert_called_once()
                self.assertEqual([], backend.desktop_actions)

    def test_unknown_transport_only_observes_and_never_replays(self) -> None:
        backend = FakeBackend({"npc_id": 1012100, "dialog_open": True, "focused_talk_dialog_open": True})
        result, native = self._talk(
            backend,
            error=ClientError("npc_talk_not_confirmed", "unknown", {"request_id": "request"}),
        )
        self.assertEqual("opened", result["status"])
        native.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_explicit_rejection_propagates_without_observation_or_replay(self) -> None:
        backend = FakeBackend({"dialog_open": False})
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "BridgeClient") as bridge,
            self.assertRaises(ClientError) as raised,
        ):
            bridge.return_value.npc_talk.side_effect = ClientError("npc_talk_rejected", "not invoked")
            dialogs.talk(backend, "1012100")
        self.assertEqual("npc_talk_rejected", raised.exception.code)
        bridge.return_value.npc_talk.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_unknown_or_unfocused_proxy_remains_unconfirmed_without_replay(self) -> None:
        scenarios = (
            {"npc_id": 9010001, "dialog_open": True, "focused_talk_dialog_open": True},
            {"npc_id": 9010000, "dialog_open": True, "focused_talk_dialog_open": False},
        )
        for dialog in scenarios:
            with self.subTest(dialog=dialog):
                backend = FakeBackend(dialog)
                with (
                    patch.object(dialogs, "collect", return_value=self.snapshot),
                    patch.object(dialogs, "BridgeClient") as bridge,
                    self.assertRaises(ClientError) as raised,
                ):
                    bridge.return_value.npc_talk.return_value = {"request_id": "request"}
                    dialogs.talk(backend, "1012100")
                self.assertEqual("talk_not_confirmed", raised.exception.code)
                bridge.return_value.npc_talk.assert_called_once()
                self.assertEqual([], backend.desktop_actions)

    def test_no_result_times_out_without_native_or_desktop_replay(self) -> None:
        backend = FakeBackend({"dialog_open": False})
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "BridgeClient") as bridge,
            patch.object(dialogs.time, "monotonic", side_effect=(0.0, 2.0)),
            patch.object(dialogs.time, "sleep"),
            self.assertRaises(ClientError) as raised,
        ):
            bridge.return_value.npc_talk.return_value = {"request_id": "request"}
            dialogs.talk(backend, "1012100")
        self.assertEqual("talk_not_confirmed", raised.exception.code)
        bridge.return_value.npc_talk.assert_called_once()
        self.assertEqual([], backend.desktop_actions)


class AdvanceTest(unittest.TestCase):
    def setUp(self):
        self.incomplete = {
            "dialog_open": None,
            "script_dialog_open": None,
            "focused_talk_dialog_open": None,
            "registered_talk_dialog_open": None,
            "registered_talk_count": None,
            "npc_id": None,
            "dialog_type": None,
            "lines": [],
            "choices": [],
            "buttons": [],
            "unavailable": ["Active dialog references changed while collecting the observation"],
        }
        self.closed = {
            **self.incomplete,
            "script_dialog_open": False,
            "focused_talk_dialog_open": False,
            "registered_talk_dialog_open": False,
            "registered_talk_count": 0,
            "unavailable": [],
        }
        self.page = {
            "dialog_open": True,
            "npc_id": 1012100,
            "dialog_type": 0,
            "lines": ["介绍"],
            "choices": [],
            "buttons": [{"control_id": 8193, "root_rect": {"left": 10, "top": 10, "right": 20, "bottom": 20}}],
        }
        self.confirm = {
            **self.page,
            "dialog_type": 1,
            "lines": ["确认？"],
            "buttons": [{"control_id": 6, "root_rect": {"left": 30, "top": 10, "right": 40, "bottom": 20}}],
        }
        self.backend = FakeBackend(self.page)

        def read(name):
            if name == "stage":
                return {"game_geometry": {"x": 0, "y": 0, "width": 100, "height": 100}}
            if name == "observe":
                return {"character_id": 7}
            self.assertEqual(name, "dialog")
            return self.backend.dialog

        self.enterContext(patch.object(self.backend, "read", side_effect=read))
        self.click = self.enterContext(patch.object(dialogs.win32_input, "click_root"))

    def test_ordinary_page_stops_before_unapproved_confirmation_then_accepts_once(self):
        self.click.side_effect = lambda *_: setattr(self.backend, "dialog", self.confirm)
        result = dialogs.advance(self.backend)
        self.assertEqual(result["status"], "confirmation_required")
        self.assertEqual(result["pages"], [{"npc_id": 1012100, "lines": ["介绍"]}])
        self.click.assert_called_once_with(self.backend, 15, 15)
        self.click.reset_mock()
        self.click.side_effect = lambda *_: setattr(self.backend, "dialog", self.closed)
        result = dialogs.advance(self.backend, accept=True)
        self.assertEqual(result["status"], "closed")
        self.assertEqual(result["state"], {"character_id": 7})
        self.click.assert_called_once_with(self.backend, 35, 15)

    def test_choices_input_and_exhausted_budget_never_dispatch(self):
        for change, status, seconds in (
            ({"choices": [{"link_id": 2}]}, "choice_required", 20),
            ({"dialog_type": 3}, "input_required", 20),
            ({}, "budget_reached", 0),
        ):
            with self.subTest(status=status):
                self.backend.dialog = {**self.page, **change}
                self.assertEqual(dialogs.advance(self.backend, accept=True, seconds=seconds)["status"], status)
                self.click.assert_not_called()

    def test_unchanged_page_stops_without_a_second_click(self):
        result = dialogs.advance(self.backend)
        self.assertEqual(result["status"], "unchanged")
        self.assertEqual(result["dialog"], self.page)
        self.click.assert_called_once()

    def test_confirmation_replaced_before_dispatch_skips_old_action(self):
        menu = {**self.page, "dialog_type": 4, "choices": [{"link_id": 2}]}
        self.backend.read.side_effect = [self.confirm, menu]
        result = dialogs.advance(self.backend, accept=True)
        self.assertEqual(result, {"status": "choice_required", "pages": [], "dialog": menu})
        self.click.assert_not_called()

    def test_incomplete_frame_after_next_waits_for_menu_or_stops_on_same_page(self):
        menu = {**self.page, "dialog_type": 4, "choices": [{"link_id": 2}]}
        for page, expected in ((menu, "choice_required"), (self.page, "unchanged")):
            with self.subTest(expected=expected):
                self.click.reset_mock()
                pages = iter([self.page, self.page, self.incomplete, page])
                read = self.backend.read.side_effect
                with patch.object(
                    self.backend, "read", side_effect=lambda name: next(pages) if name == "dialog" else read(name)
                ):
                    result = dialogs.advance(self.backend)
                self.assertEqual(result["status"], expected)
                self.assertEqual(result["dialog"], page)
                self.assertEqual(result["pages"], [{"npc_id": 1012100, "lines": ["介绍"]}])
                self.click.assert_called_once()

    def test_incomplete_frames_exhaust_budget_without_claiming_closure_or_replaying(self):
        self.click.side_effect = lambda *_: setattr(self.backend, "dialog", self.incomplete)
        clock = 0.0

        def sleep(seconds):
            nonlocal clock
            clock += seconds

        with (
            patch.object(dialogs.time, "monotonic", side_effect=lambda: clock),
            patch.object(dialogs.time, "sleep", side_effect=sleep),
            self.assertRaises(ClientError) as raised,
        ):
            dialogs.advance(self.backend, seconds=0.1)
        self.assertAlmostEqual(clock, 0.1)
        self.assertEqual(raised.exception.code, "dialog_not_confirmed")
        self.click.assert_called_once()

    def test_initial_unknown_sources_are_not_a_closed_dialog(self):
        menu = {**self.page, "dialog_type": 4, "choices": [{"link_id": 2}]}
        self.backend.read.side_effect = [{**self.closed, "registered_talk_count": None}, menu]
        result = dialogs.advance(self.backend)
        self.assertEqual(result["status"], "choice_required")
        self.click.assert_not_called()


if __name__ == "__main__":
    unittest.main()
