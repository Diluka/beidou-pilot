from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.quest_supervisor import SupervisorError


class QuickQuestsTest(unittest.TestCase):
    def setUp(self):
        self.backend = SimpleNamespace(
            root=Path("not-used"), name="beidou", instance="default", runtime=SimpleNamespace(character_id=7, run_id="run")
        )
        self.state = {"instance_id": "instance", "run_id": "run", "ready": True, "character": {"id": 7}}
        self.snapshot = self.enterContext(
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=self.state)
        )

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_list_error_is_reported(self, supervisor):
        supervisor.return_value.structured_list.side_effect = SupervisorError("任务列表不可用")
        with self.assertRaises(ClientError) as error:
            execute(self.backend, {"action": "quests"}, self.fail)
        self.assertEqual(error.exception.code, "quest_list_failed")

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_structured_list_and_identity_recheck(self, supervisor):
        expected = {"accepted": [{"id": 1, "name": "任务"}], "available": [], "incomplete": False}
        supervisor.return_value.structured_list.return_value = expected
        self.assertEqual(execute(self.backend, {"action": "quests"}, self.fail), expected)
        self.assertTrue(supervisor.call_args.kwargs["read_only"])
        self.snapshot.side_effect = [self.state, dict(self.state, instance_id="restarted")]
        with self.assertRaises(ClientError) as error:
            execute(self.backend, {"action": "quests"}, self.fail)
        self.assertEqual(error.exception.code, "bridge_identity_changed")

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_character_mismatch_does_not_list(self, supervisor):
        self.state["character"] = {"id": 8}
        with self.assertRaises(ClientError):
            execute(self.backend, {"action": "quests"}, self.fail)
        supervisor.assert_not_called()
