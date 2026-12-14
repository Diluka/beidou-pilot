from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.quick_actions import quick_quest, quick_quests
from beidou_pilot.quest_supervisor import QuestResult


class QuickQuestsTest(unittest.TestCase):
    def setUp(self):
        self.backend = SimpleNamespace(
            root=Path("not-used"), name="beidou", instance="default", runtime=SimpleNamespace(character_id=7)
        )
        self.state = {"instance_id": "instance", "run_id": "run", "ready": True, "character": {"id": 7}}
        self.snapshot = self.enterContext(
            patch("beidou_pilot.quick_mailbox.BridgeClient.snapshot", return_value=self.state)
        )

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_disabled_quest_keeps_list_but_never_accepts_execution(self, supervisor):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.dict("os.environ", {"BEIDOU_BOT_ROOT": str(root)}))
        (root / "config.conf").write_text("manage_quest=0\n", encoding="utf-8")
        with self.assertRaises(ClientError) as error:
            quick_quest(self.backend, 3)
        self.assertEqual(error.exception.code, "management_disabled")
        supervisor.assert_not_called()
        supervisor.return_value.structured_list.return_value = {"accepted": []}
        self.assertEqual(quick_quests(self.backend), {"accepted": []})

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_quest_requires_choice_and_structured_success(self, supervisor):
        worker = supervisor.return_value
        worker.process.return_value = QuestResult("已完成", "success")
        for selector in (3, "任务"):
            self.assertEqual(quick_quest(self.backend, selector), {"status": "success", "message": "已完成"})
            self.assertEqual(worker.process.call_args.args[0].selector, str(selector))
        worker.structured_list.assert_not_called()
        for selector in (0, "0", ""):
            with self.assertRaises(ClientError):
                quick_quest(self.backend, selector)
        self.assertEqual(worker.process.call_count, 2)
        for status in ("unknown", "blocked"):
            worker.process.return_value = QuestResult("未执行", status)
            with self.assertRaises(ClientError) as caught:
                quick_quest(self.backend, 3)
            self.assertEqual(caught.exception.code, "quest_" + status)

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_structured_list_and_identity_recheck(self, supervisor):
        expected = {"accepted": [{"id": 1, "name": "任务"}], "available": [], "incomplete": False}
        supervisor.return_value.structured_list.return_value = expected
        self.assertEqual(quick_quests(self.backend), expected)
        self.assertTrue(supervisor.call_args.kwargs["read_only"])
        self.snapshot.side_effect = [self.state, dict(self.state, instance_id="restarted")]
        with self.assertRaises(ClientError) as error:
            quick_quests(self.backend)
        self.assertEqual(error.exception.code, "bridge_identity_changed")

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_character_mismatch_does_not_list(self, supervisor):
        self.state["character"] = {"id": 8}
        with self.assertRaises(ClientError):
            quick_quests(self.backend)
        supervisor.assert_not_called()

    @patch("beidou_pilot.quick_actions.QuestSupervisor")
    def test_quest_rechecks_original_instance_at_handoff(self, supervisor):
        def handoff(request):
            self.snapshot.return_value = dict(self.state, instance_id="restarted")
            supervisor.call_args.kwargs["identity_check"]()

        supervisor.return_value.process.side_effect = handoff
        with self.assertRaises(ClientError) as error:
            quick_quest(self.backend, 3)
        self.assertEqual(error.exception.code, "bridge_identity_changed")
