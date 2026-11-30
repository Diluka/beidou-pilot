"""NPC 对话身份确认的离线合同。"""

from pathlib import Path
import unittest
from unittest.mock import patch

from beidou_pilot import dialogs
from beidou_pilot.errors import ClientError


class FakeCatalog:
    def npc(self, _template_id: int) -> dict[str, object]:
        return {"click_rect": {"left": -10, "right": 10, "top": -30, "bottom": 0}}


class FakeBackend:
    root = Path("/")

    def __init__(self, dialog: dict[str, object]) -> None:
        self.dialog = dialog
        self.dialog_reads = 0
        self.desktop_actions: list[list[dict[str, object]]] = []

    def read(self, name: str) -> dict[str, object]:
        if name == "dialog":
            self.dialog_reads += 1
            if self.dialog_reads == 1:
                return {"camera_viewport": {"left": -640, "top": -515}}
            return self.dialog
        if name == "stage":
            return {"game_geometry": {"x": 100, "y": 100, "width": 1280, "height": 720}}
        if name == "shop":
            return {"open": False}
        raise AssertionError(name)

    def desktop(self, actions: list[dict[str, object]]) -> None:
        self.desktop_actions.append(actions)


class ActionBackend:
    root = Path("/")

    def __init__(self, dialog: dict[str, object]) -> None:
        self.dialog = dialog
        self.desktop_actions: list[list[dict[str, object]]] = []

    def read(self, name: str) -> dict[str, object]:
        if name == "dialog":
            return self.dialog
        if name == "stage":
            return {"game_geometry": {"x": 100, "y": 100, "width": 1280, "height": 720}}
        if name == "observe":
            return {"character": {"id": 7}}
        raise AssertionError(name)

    def desktop(self, actions: list[dict[str, object]]) -> None:
        self.desktop_actions.append(actions)


class DialogTalkContract(unittest.TestCase):
    def setUp(self) -> None:
        self.npc = {"template_id": 1012100, "object_id": 1000000002, "name": "赫丽娜", "x": -7, "y": -77}
        self.snapshot = {"npcs": [self.npc], "dialog": {"open": False}}

    def test_verified_generic_quest_proxy_confirms_new_focused_non_hans_dialog(self) -> None:
        backend = FakeBackend(
            {"npc_id": 9010000, "dialog_open": True, "focused_talk_dialog_open": True, "lines": ["任务列表"]}
        )
        with (
            patch.object(dialogs, "collect", return_value=self.snapshot),
            patch.object(dialogs, "Catalog", return_value=FakeCatalog()),
        ):
            result = dialogs.talk(backend, "1012100")
        self.assertEqual("opened", result["status"])
        self.assertIs(result["npc"], self.npc)
        self.assertIs(result["dialog_npc_proxy"], True)
        self.assertEqual(1, len(backend.desktop_actions))

    def test_unknown_or_unfocused_proxy_remains_unconfirmed(self) -> None:
        scenarios = (
            {"npc_id": 9010001, "dialog_open": True, "focused_talk_dialog_open": True},
            {"npc_id": 9010000, "dialog_open": True, "focused_talk_dialog_open": False},
        )
        for dialog in scenarios:
            with self.subTest(dialog=dialog):
                backend = FakeBackend(dialog)
                with (
                    patch.object(dialogs, "collect", return_value=self.snapshot),
                    patch.object(dialogs, "Catalog", return_value=FakeCatalog()),
                    self.assertRaises(ClientError) as raised,
                ):
                    dialogs.talk(backend, "1012100")
                self.assertEqual("talk_not_confirmed", raised.exception.code)


class DialogActionContract(unittest.TestCase):
    @staticmethod
    def dialog(npc_id: int, *, focused: bool) -> dict[str, object]:
        return {
            "npc_id": npc_id,
            "dialog_open": True,
            "focused_talk_dialog_open": focused,
            "choices": [{"text": "新手法师的第一次修炼", "link_id": 2132}],
            "buttons": [
                {
                    "control_id": 8193,
                    "root_rect": {"left": 110, "right": 130, "top": 110, "bottom": 130},
                }
            ],
        }

    def test_explicit_override_allows_next_even_with_choices(self) -> None:
        backend = ActionBackend(self.dialog(9010000, focused=True))
        result = dialogs.act(backend, "next", allow_choice_next=True)
        self.assertEqual("next", result["action"])
        self.assertEqual(1, len(backend.desktop_actions))

    def test_other_choice_pages_still_require_explicit_selection_before_next(self) -> None:
        scenarios = ((1032001, True), (9010000, True), (9010000, False), (9010001, True))
        for npc_id, focused in scenarios:
            with self.subTest(npc_id=npc_id, focused=focused):
                backend = ActionBackend(self.dialog(npc_id, focused=focused))
                with self.assertRaises(ClientError) as raised:
                    dialogs.act(backend, "next")
                self.assertEqual("choice_required", raised.exception.code)
                self.assertEqual([], backend.desktop_actions)


if __name__ == "__main__":
    unittest.main()
