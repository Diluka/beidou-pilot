from pathlib import Path
import unittest
from unittest.mock import MagicMock, patch

from beidou_pilot.errors import ClientError
from beidou_pilot.script_center import choose, open_center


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
        backend.read.return_value = _page(4, [71], "欢迎来到脚本中心")
        with patch("beidou_pilot.script_center.BridgeClient") as client:
            result = open_center(backend)
        client.return_value.script_center.assert_called_once_with("open", timeout=2.0)
        self.assertEqual(result["status"], "opened")
        self.assertEqual(result["npc_id"], 9900001)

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


if __name__ == "__main__":
    unittest.main()
