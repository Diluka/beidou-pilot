from pathlib import Path
import unittest
from unittest.mock import MagicMock, patch

from beidou_pilot.errors import ClientError
from beidou_pilot.script_center import choose, click, open_center


def _page(dialog_type: int, link_ids: list[int], text: str = "page") -> dict[str, object]:
    return {
        "dialog_open": True,
        "npc_id": 9900001,
        "dialog_type": dialog_type,
        "lines": [text],
        "choices": [{"link_id": link_id, "text": f"选项{link_id}"} for link_id in link_ids],
        "buttons": [],
    }


class ScriptCenterTests(unittest.TestCase):
    def test_open_center_confirms_script_center_dialog(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.side_effect = [{"dialog_open": False}, _page(4, [71], "欢迎来到脚本中心")]
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            result = open_center(backend)
        client.return_value.script_center.assert_called_once_with("open", timeout=2.0)
        self.assertEqual(result["status"], "opened")
        self.assertEqual(result["npc_id"], 9900001)

    def test_already_open_needs_no_input(self):
        backend = MagicMock()
        backend.read.return_value = _page(4, [71])
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            self.assertEqual(open_center(backend)["status"], "opened")
        client.assert_not_called()

    def test_uncertain_page_does_not_advance_or_resubmit(self):
        backend = MagicMock()
        backend.read.side_effect = [_page(4, [71]), {"dialog_open": None}, _page(4, [0], "after")]
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            self.assertEqual(choose(backend, "71")["after"]["lines"], ["after"])
        client.return_value.script_center.assert_called_once()

    def test_open_center_times_out_without_replay(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.return_value = {"dialog_open": False}
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            with self.assertRaises(ClientError) as error:
                open_center(backend, timeout=0.1)
        self.assertEqual(error.exception.code, "script_center_not_confirmed")
        client.return_value.script_center.assert_called_once()

    def test_choose_sends_page_type_and_link_id(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.side_effect = [_page(4, [69, 71, 70], "menu"), _page(4, [0], "super teleport")]
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            result = choose(backend, "71")
        client.return_value.script_center.assert_called_once_with(
            "talk_more", dialog_type=4, choice=1, selection=71, timeout=2.0
        )
        self.assertEqual(result["status"], "advanced")
        self.assertEqual(result["choice"]["link_id"], 71)

    def test_choose_rejects_text_input_pages(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.return_value = _page(2, [1], "input")
        with patch("beidou_pilot.script_center.BridgeClient"):
            with self.assertRaises(ClientError) as error:
                choose(backend, "1")
        self.assertEqual(error.exception.code, "input_required")

    def test_choose_reports_unchanged_page_without_replay(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.return_value = _page(4, [71], "menu")
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            with self.assertRaises(ClientError) as error:
                choose(backend, "71", timeout=0.1)
        self.assertEqual(error.exception.code, "script_center_not_confirmed")
        client.return_value.script_center.assert_called_once()


def _choice_page(link_ids: list[int], text: str = "menu") -> dict[str, object]:
    return {
        "dialog_open": True,
        "npc_id": 9900001,
        "dialog_type": 4,
        "lines": [text],
        "choices": [
            {
                "link_id": link_id,
                "text": f"选项{link_id}",
                "game_rect": {"left": 100 + link_id * 10, "top": 200, "right": 160 + link_id * 10, "bottom": 220},
            }
            for link_id in link_ids
        ],
        "buttons": [],
    }


class ScriptCenterClickTests(unittest.TestCase):
    def test_click_posts_choice_center_as_window_message(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.side_effect = [_choice_page([69, 71], "menu"), _page(4, [0], "super teleport")]
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            result = click(backend, "71")
        client.return_value.script_center.assert_called_once_with("click", x=840, y=210, timeout=2.0)
        self.assertEqual(result["status"], "clicked")
        self.assertEqual(result["target"]["link_id"], 71)

    def test_click_rejects_pages_without_choices(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.return_value = _page(0, [], "next page")
        with patch("beidou_pilot.script_center.BridgeClient"):
            with self.assertRaises(ClientError) as error:
                click(backend, "1")
        self.assertEqual(error.exception.code, "choice_required")

    def test_click_reports_unchanged_page_without_replay(self) -> None:
        backend = MagicMock(root=Path("/unused"), name="beidou", instance="default")
        backend.read.return_value = _choice_page([71], "menu")
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            with self.assertRaises(ClientError) as error:
                click(backend, "71", timeout=0.1)
        self.assertEqual(error.exception.code, "script_center_not_confirmed")
        client.return_value.script_center.assert_called_once()


if __name__ == "__main__":
    unittest.main()
