import unittest
from unittest.mock import MagicMock, patch

from beidou_pilot.backend import ClientError
from beidou_pilot.quick_actions import quick_quest, quick_quests
from beidou_pilot.quest_supervisor import QuestResult


class QuickQuestsTest(unittest.TestCase):
    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    @patch("beidou_pilot.quick_mailbox.BridgeClient")
    def test_quest_requires_choice_and_structured_success(self, bridge, supervisor):
        backend = MagicMock()
        backend.read.return_value = {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7}}
        bridge.return_value.snapshot.return_value = {"instance_id": "instance"}
        worker = supervisor.return_value
        worker.structured_list.return_value = {
            "accepted": [],
            "available": [{"id": 3, "name": "任务"}],
            "incomplete": False,
        }
        worker.process.return_value = QuestResult("已完成", "success")
        with self.assertRaises(ClientError):
            quick_quest(backend, "instance", 7, 4)
        worker.process.assert_not_called()
        self.assertEqual(quick_quest(backend, "instance", 7, 3), {"status": "success", "message": "已完成"})
        worker.process.return_value = QuestResult("未确认", "unknown")
        with self.assertRaises(ClientError):
            quick_quest(backend, "instance", 7, 3)

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    @patch("beidou_pilot.quick_mailbox.BridgeClient")
    def test_structured_list_and_identity_recheck(self, bridge, supervisor):
        backend = MagicMock()
        backend.read.return_value = {"instance_id": "instance", "native_values_valid": True, "character": {"id": 7}}
        bridge.return_value.snapshot.return_value = {"instance_id": "instance"}
        expected = {"accepted": [{"id": 1, "name": "任务"}], "available": [], "incomplete": False}
        supervisor.return_value.structured_list.return_value = expected
        self.assertEqual(quick_quests(backend, "instance", 7), expected)
        self.assertEqual(backend.read.call_count, 2)
        self.assertTrue(supervisor.call_args.kwargs["read_only"])

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    @patch("beidou_pilot.quick_mailbox.BridgeClient")
    def test_character_mismatch_does_not_list(self, bridge, supervisor):
        backend = MagicMock()
        backend.read.return_value = {"instance_id": "instance", "native_values_valid": True, "character": {"id": 8}}
        bridge.return_value.snapshot.return_value = {"instance_id": "instance"}
        with self.assertRaises(ClientError):
            quick_quests(backend, "instance", 7)
        supervisor.assert_not_called()
