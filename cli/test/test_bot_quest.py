"""bot_quest 任务目标打怪的离线合同。"""

from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tools import bot_quest


class BotQuestContract(unittest.TestCase):
    def test_hunt_runs_dedicated_quest_entry_for_the_selected_workbench(self) -> None:
        with patch.object(bot_quest, "workbench") as workbench:
            workbench.return_value.returncode = 0
            bot_quest.run_hunt("dev/hero", 120)
            workbench.assert_called_once_with(
                "dev/hero", "script", "run", "/opt/beidou-pilot/bot/quest/hunt.lua", "--seconds", "120"
            )

    def test_write_conf_contains_objectives(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "private/workbenches/dev/hero").mkdir(parents=True)
            with patch.object(bot_quest, "main_worktree", return_value=root):
                path = bot_quest.write_conf("dev/hero", 1037, [100100, 100101], 10, 2010002, 120)
                self.assertEqual(path, root / "private/workbenches/dev/hero/bot/quest.conf")
                text = path.read_text()
        self.assertEqual(
            "quest_id=1037\nmob_ids=100100,100101\ncount=10\nseconds=120\nheal_item=2010002\n",
            text,
        )

    def test_default_data_and_role_resolve_from_the_same_main_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            config = root / "private/workbenches/config/resources.json"
            config.parent.mkdir(parents=True)
            config.write_text('{"game_data":"Data"}')
            with (
                patch.object(bot_quest, "main_worktree", return_value=root),
                patch.object(bot_quest, "QuestImages") as images,
                patch.object(bot_quest, "inspect_quests", return_value=[]),
                patch("sys.stdout.write"),
            ):
                self.assertEqual(0, bot_quest.main(["objectives", "dev/hero"]))
                images.assert_called_once_with(config.parent / "Data/Quest")

    def test_progress_reads_started_record(self) -> None:
        response = {
            "ok": True,
            "data": {
                "quests": [
                    {"quest_id": 1037, "state": "started", "progress": "003"},
                    {"quest_id": 1036, "state": "completed", "progress": None},
                ]
            },
        }
        with patch.object(bot_quest, "inspect_quests", return_value=response["data"]["quests"]):
            self.assertEqual("started", bot_quest.quest_progress("dev/hero", 1037)["state"])
            self.assertEqual("003", bot_quest.quest_progress("dev/hero", 1037)["progress"])
            self.assertEqual("not_in_client_records", bot_quest.quest_progress("dev/hero", 1)["state"])

    def test_objectives_reports_errors_per_quest(self) -> None:
        quests = [{"quest_id": 1037, "state": "started", "progress": "002"}]
        with (
            patch.object(bot_quest, "inspect_quests", return_value=quests),
            patch.object(bot_quest, "QuestImages"),
            patch.object(
                bot_quest,
                "quest_definition",
                return_value={
                    "quest_id": 1037,
                    "name": "帮助打猎蜗牛",
                    "objectives": [{"mob_id": 100100, "count": 10}],
                    "npc_ids": [2005, 2103],
                    "exp": 60,
                },
            ),
        ):
            with patch("sys.stdout.write") as write:
                code = bot_quest.main(["--quest-directory", "/tmp", "objectives", "dev/hero"])
        self.assertEqual(0, code)
        printed = "".join(call.args[0] for call in write.call_args_list)
        self.assertIn("100100", printed)
        self.assertIn("2005", printed)

    def test_hunt_rejects_quest_without_objectives(self) -> None:
        with (
            patch.object(bot_quest, "QuestImages"),
            patch.object(bot_quest, "quest_definition", return_value={"quest_id": 1, "objectives": []}),
        ):
            self.assertEqual(1, bot_quest.main(["--quest-directory", "/tmp", "hunt", "dev/hero", "1"]))

    def test_workbench_name_requires_partition(self) -> None:
        for name in ("hero", "dev/../live/hero", "dev/.."):
            with self.subTest(name=name), self.assertRaises(bot_quest.QuestToolError):
                bot_quest.role_directory(name)


if __name__ == "__main__":
    unittest.main()
