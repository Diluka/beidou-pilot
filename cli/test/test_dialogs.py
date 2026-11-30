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

    def __init__(self, dialog: dict[str, object], shop: dict[str, object] | None = None) -> None:
        self.dialog = dialog
        self.shop = shop or {"open": False}
        self.desktop_actions: list[list[dict[str, object]]] = []

    def read(self, name: str) -> dict[str, object]:
        if name == "dialog":
            return self.dialog
        if name == "shop":
            return self.shop
        raise AssertionError(name)

    def desktop(self, actions: list[dict[str, object]]) -> None:
        self.desktop_actions.append(actions)


class DialogTalkContract(unittest.TestCase):
    def setUp(self) -> None:
        self.npc = {"template_id": 1032001, "object_id": 1000000002, "name": "汉斯", "x": -7, "y": -77}
        self.snapshot = {"npcs": [self.npc], "dialog": {"open": False}}

    def _talk(self, backend: FakeBackend, *, error: ClientError | None = None) -> tuple[dict[str, object], object]:
        with patch.object(dialogs, "collect", return_value=self.snapshot), patch.object(
            dialogs, "BridgeClient"
        ) as bridge:
            if error is None:
                bridge.return_value.npc_talk.return_value = {"request_id": "request"}
            else:
                bridge.return_value.npc_talk.side_effect = error
            result = dialogs.talk(backend, "1032001")
        return result, bridge.return_value.npc_talk

    def test_native_talk_uses_exact_observed_npc_without_desktop_click(self) -> None:
        backend = FakeBackend({"npc_id": 1032001, "dialog_open": True, "focused_talk_dialog_open": True})
        result, native = self._talk(backend)
        self.assertEqual("opened", result["status"])
        native.assert_called_once_with(1000000002, 1032001, -7, -77)
        self.assertEqual([], backend.desktop_actions)

    def test_verified_hans_quest_proxy_confirms_new_focused_talk_dialog(self) -> None:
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
        with patch.object(dialogs, "collect", return_value=self.snapshot), patch.object(
            dialogs, "BridgeClient"
        ) as bridge:
            def open_shop(*_arguments: object) -> dict[str, object]:
                backend.shop = {"open": True, "npc_id": 1032001}
                return {"request_id": "request"}

            bridge.return_value.npc_talk.side_effect = open_shop
            result = dialogs.talk(backend, "1032001")
        self.assertEqual("shop_opened", result["status"])
        bridge.return_value.npc_talk.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_unknown_transport_only_observes_and_never_replays(self) -> None:
        backend = FakeBackend({"npc_id": 1032001, "dialog_open": True, "focused_talk_dialog_open": True})
        result, native = self._talk(
            backend,
            error=ClientError("npc_talk_not_confirmed", "unknown", {"request_id": "request"}),
        )
        self.assertEqual("opened", result["status"])
        native.assert_called_once()
        self.assertEqual([], backend.desktop_actions)

    def test_explicit_rejection_propagates_without_observation_or_replay(self) -> None:
        backend = FakeBackend({"dialog_open": False})
        with patch.object(dialogs, "collect", return_value=self.snapshot), patch.object(
            dialogs, "BridgeClient"
        ) as bridge, self.assertRaises(ClientError) as raised:
            bridge.return_value.npc_talk.side_effect = ClientError("npc_talk_rejected", "not invoked")
            dialogs.talk(backend, "1032001")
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
                with patch.object(dialogs, "collect", return_value=self.snapshot), patch.object(
                    dialogs, "BridgeClient"
                ) as bridge, self.assertRaises(ClientError) as raised:
                    bridge.return_value.npc_talk.return_value = {"request_id": "request"}
                    dialogs.talk(backend, "1032001")
                self.assertEqual("talk_not_confirmed", raised.exception.code)
                bridge.return_value.npc_talk.assert_called_once()
                self.assertEqual([], backend.desktop_actions)

    def test_no_result_times_out_without_native_or_desktop_replay(self) -> None:
        backend = FakeBackend({"dialog_open": False})
        with patch.object(dialogs, "collect", return_value=self.snapshot), patch.object(
            dialogs, "BridgeClient"
        ) as bridge, patch.object(dialogs.time, "monotonic", side_effect=(0.0, 2.0)), patch.object(
            dialogs.time, "sleep"
        ), self.assertRaises(ClientError) as raised:
            bridge.return_value.npc_talk.return_value = {"request_id": "request"}
            dialogs.talk(backend, "1032001")
        self.assertEqual("talk_not_confirmed", raised.exception.code)
        bridge.return_value.npc_talk.assert_called_once()
        self.assertEqual([], backend.desktop_actions)


if __name__ == "__main__":
    unittest.main()
