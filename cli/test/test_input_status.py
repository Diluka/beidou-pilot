"""只读输入诊断不应声称输入已恢复，也不派发动作。"""

import unittest
from unittest.mock import Mock, patch

from beidou_pilot import ui
from beidou_pilot.errors import ClientError


class InputStatusTest(unittest.TestCase):
    def test_independent_observations_remain_uninterpreted(self):
        backend = Mock(root="/work", name="beidou", instance="default")
        backend.read.side_effect = lambda domain: {"domain": domain}
        bridge = Mock()
        bridge.snapshot.return_value = {"held_keys": [], "scripts": [{"control_released": True}]}
        with patch("beidou_pilot.bridge.BridgeClient", return_value=bridge):
            result = ui.input_status(backend)
        self.assertIsNone(result["input_recovered"])
        self.assertFalse(result["atomic"])
        self.assertEqual([], result["domains"]["bridge"]["data"]["held_keys"])
        self.assertTrue(result["domains"]["shop"]["available"])
        backend.desktop.assert_not_called()

    def test_partial_domain_marks_unavailable_but_retains_evidence(self):
        backend = Mock(root="/work", name="beidou", instance="default")
        backend.read.side_effect = lambda domain: {"unavailable": ["camera"]} if domain == "ui" else {"open": False}
        bridge = Mock()
        bridge.snapshot.return_value = {}
        with patch("beidou_pilot.bridge.BridgeClient", return_value=bridge):
            result = ui.input_status(backend)
        self.assertFalse(result["domains"]["ui"]["available"])
        self.assertEqual(["camera"], result["domains"]["ui"]["data"]["unavailable"])
        self.assertIsNone(result["input_recovered"])

    def test_cli_dispatches_readonly_diagnostic(self):
        from beidou_pilot.cli import dispatch, parser

        args = parser().parse_args(["ui", "input-status"])
        backend = Mock(root="/work", name="beidou", instance="default")
        backend.read.return_value = {}
        bridge = Mock()
        bridge.snapshot.return_value = {}
        with patch("beidou_pilot.bridge.BridgeClient", return_value=bridge):
            result = dispatch(backend, args)
        self.assertIsNone(result["input_recovered"])
        backend.desktop.assert_not_called()

    def test_unavailable_domain_does_not_fabricate_or_hide_other_facts(self):
        backend = Mock(root="/work", name="beidou", instance="default")
        backend.read.side_effect = lambda domain: (
            {"open": True} if domain == "shop" else (_ for _ in ()).throw(ClientError("ui_unavailable", "未知"))
        )
        bridge = Mock()
        bridge.snapshot.side_effect = ClientError("bridge_unavailable", "未知")
        with patch("beidou_pilot.bridge.BridgeClient", return_value=bridge):
            result = ui.input_status(backend)
        self.assertFalse(result["domains"]["ui"]["available"])
        self.assertEqual("bridge_unavailable", result["domains"]["bridge"]["error"]["code"])
        self.assertTrue(result["domains"]["shop"]["data"]["open"])
        backend.desktop.assert_not_called()


if __name__ == "__main__":
    unittest.main()
