"""任务列表与固定槽聊天查询的离线合同。"""

from dataclasses import replace
from pathlib import Path
import tempfile
import time
import unittest

from beidou_pilot import quest_supervisor
from beidou_pilot.quest_catalog import ItemCondition, Objective, Prerequisite, QuestRecord


def response(command: str, data: dict[str, object]) -> dict[str, object]:
    return {"ok": True, "command": command, "backend": "beidou", "instance": "default", "data": data}


def request_text(
    request_id: str, sender: str, selector: str, *, created_ms: int | None = None, run_id: str = "test-run"
) -> str:
    created_ms = created_ms if created_ms is not None else int(time.time() * 1000)
    return f"id={request_id}\nsender={sender}\nselector={selector}\ncreated_ms={created_ms}\nrun_id={run_id}\n"


QUEST_2132 = QuestRecord(
    quest_id=2132,
    name="新手法师的第一次修炼",
    start_npc=1032001,
    jobs=frozenset({200, 210, 211, 212, 220, 221, 222, 230, 231, 232, 1200, 1210, 1211, 1212}),
    min_level=None,
    max_level=40,
    prerequisites=(),
    accept_items=(),
    objectives=(Objective("mob", 210100, 8),),
    accept_unsupported=(),
    completion_unsupported=(),
    accept_info_numbers=frozenset(),
    completion_info_numbers=frozenset(),
)
QUEST_2137 = QuestRecord(
    quest_id=2137,
    name="新手弓箭手的第二次修炼",
    start_npc=1012100,
    jobs=frozenset({300, 310, 311, 312, 320, 321, 322, 1300, 1310, 1311, 1312}),
    min_level=None,
    max_level=40,
    prerequisites=(Prerequisite(2136, 2),),
    accept_items=(),
    objectives=(Objective("mob", 210100, 40),),
    accept_unsupported=(),
    completion_unsupported=(),
    accept_info_numbers=frozenset(),
    completion_info_numbers=frozenset(),
)


class FakeQuestCatalog:
    def __init__(self, *entries: QuestRecord) -> None:
        self.values = entries or (QUEST_2132,)

    def entries(self) -> tuple[QuestRecord, ...]:
        return self.values

    def get(self, quest_id: int) -> QuestRecord | None:
        return next((quest for quest in self.values if quest.quest_id == quest_id), None)

    @staticmethod
    def is_internal_counter(_quest_id: int) -> bool:
        return False


class FakeStaticCatalog:
    @staticmethod
    def monster_name(monster_id: int) -> str | None:
        return {210100: "绿水灵", 130100: "木妖"}.get(monster_id)

    @staticmethod
    def item_name(item_id: int) -> str | None:
        return {4000003: "树枝"}.get(item_id)


class FakeCli:
    def __init__(
        self,
        *,
        quest_state: str = "started",
        progress: str | None = "003",
        job: int = 200,
        level: int = 8,
        quest_id: int = 2132,
        prerequisite_completed: bool = True,
    ) -> None:
        self.quest_state = quest_state
        self.progress = progress
        self.job = job
        self.level = level
        self.quest_id = quest_id
        self.prerequisite_completed = prerequisite_completed
        self.calls: list[list[str]] = []

    def __call__(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.calls.append(arguments)
        quest_record = {"quest_id": self.quest_id, "state": self.quest_state, "progress": self.progress}
        if arguments == ["inspect", "quests"]:
            records = [] if self.quest_state == "not_in_client_records" else [quest_record]
            if self.prerequisite_completed:
                records.append({"quest_id": 2136, "state": "completed", "progress": None})
            return response("inspect", {"quests": records, "unavailable": []})
        if arguments == ["inspect", "inventory"]:
            return response("inspect", {"items": [], "equipped": [], "native_values_valid": True})
        if arguments == ["inspect", "character"]:
            return response("inspect", {"character": {"id": 7, "job": self.job, "level": self.level}})
        raise AssertionError(arguments)


class QuestSupervisorContract(unittest.TestCase):
    def make_supervisor(self, root: Path, fake: FakeCli, *quests: QuestRecord) -> quest_supervisor.QuestSupervisor:
        return quest_supervisor.QuestSupervisor(
            root,
            fake,
            root / "bot/quest",
            quest_catalog=FakeQuestCatalog(*(quests or (QUEST_2132,))),
            catalog=FakeStaticCatalog(),
        )

    def chat_list(self, supervisor: quest_supervisor.QuestSupervisor) -> str:
        slot = supervisor.root / "slot1"
        slot.with_suffix(".request").write_text(request_text("list", "玩家", ""), encoding="utf-8")
        self.assertEqual(1, supervisor.poll_once())
        reply = slot.with_suffix(".reply").read_text(encoding="utf-8")
        return reply.split("\nmessage=", 1)[1].rstrip("\n")

    def test_request_and_multiline_reply_preserve_utf8(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "request"
            path.write_text(request_text("请求-1", "玩家甲", "新手法师的第一次修炼"), encoding="utf-8")
            request = quest_supervisor.parse_request(path)
        self.assertEqual(
            ("请求-1", "玩家甲", "新手法师的第一次修炼"), (request.request_id, request.sender, request.selector)
        )
        self.assertEqual(
            "run_id=test-run\ncreated_ms=12345\nsender=玩家甲\nmessage=第一行\n第二行\n",
            quest_supervisor.QuestSupervisor._reply_text(request, "第一行\n第二行", created_ms=12345),
        )

    def test_chat_lists_only_static_eligible_or_started_tasks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            eligible = FakeCli(quest_state="not_in_client_records", progress=None)
            eligible_message = self.chat_list(self.make_supervisor(root, eligible))
        self.assertEqual("静态条件可接：2132 新手法师的第一次修炼", eligible_message)
        self.assertEqual([["inspect", "quests"], ["inspect", "inventory"], ["inspect", "character"]], eligible.calls)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            ineligible = FakeCli(quest_state="not_in_client_records", progress=None, job=100)
            ineligible_message = self.chat_list(self.make_supervisor(root, ineligible))
        self.assertEqual("当前没有已接任务，也没有可完整核验为可接的任务。", ineligible_message)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            unknown = FakeCli(quest_state="unknown", progress=None)
            unknown_message = self.chat_list(self.make_supervisor(root, unknown))
        self.assertEqual("状态未知、未列出：2132 新手法师的第一次修炼", unknown_message)

    def test_incomplete_quest_observation_does_not_claim_static_availability(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None)
            supervisor = self.make_supervisor(root, fake)

            def incomplete_records(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments == ["inspect", "quests"]:
                    fake.calls.append(arguments)
                    return response("inspect", {"quests": [], "unavailable": ["quests"]})
                return fake(arguments, timeout)

            supervisor.runner = incomplete_records
            listed = self.chat_list(supervisor)
            self.assertEqual({"accepted": [], "available": [], "incomplete": True}, supervisor.structured_list())
        self.assertEqual(
            "状态未知、未列出：客户端任务记录不完整，静态可接任务未列出",
            listed,
        )

    def test_full_quest_observation_rejects_duplicate_and_invalid_ids(self) -> None:
        cases = (
            [
                {"quest_id": 2132, "state": "started", "progress": "001"},
                {"quest_id": 2132, "state": "completed", "progress": None},
            ],
            [{"quest_id": 0, "state": "started", "progress": "001"}],
            [{"quest_id": 65536, "state": "started", "progress": "001"}],
            [{"quest_id": True, "state": "started", "progress": "001"}],
        )
        for index, records in enumerate(cases):
            with self.subTest(index=index), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                fake = FakeCli()
                supervisor = self.make_supervisor(root, fake)

                def invalid_records(arguments: list[str], timeout: float) -> dict[str, object]:
                    if arguments == ["inspect", "quests"]:
                        fake.calls.append(arguments)
                        return response("inspect", {"quests": records, "unavailable": []})
                    return fake(arguments, timeout)

                supervisor.runner = invalid_records
                with self.assertRaisesRegex(quest_supervisor.SupervisorError, "无法识别"):
                    supervisor._quest_records()

    def test_interrupted_processing_requests_retry_without_repeating_query(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            quest_root = root / "bot/quest"
            quest_root.mkdir(parents=True)
            processing = quest_root / "slot2.processing"
            processing.write_text(request_text("stale-1", "玩家乙", ""), encoding="utf-8")
            fake = FakeCli()
            supervisor = self.make_supervisor(root, fake)
            self.assertEqual(1, supervisor.poll_once())
            reply = (quest_root / "slot2.reply").read_text(encoding="utf-8")
            self.assertEqual(0, supervisor.poll_once())
            self.assertFalse(processing.exists())
        self.assertIn("sender=玩家乙", reply)
        self.assertIn("重新发送 #任务", reply)
        self.assertEqual([], fake.calls)

    def test_stale_or_cross_run_slot_never_queries_client(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli()
            supervisor = self.make_supervisor(Path(temporary), fake)
            for index, text in enumerate(
                (request_text("expired", "甲", "", created_ms=1), request_text("old", "乙", "", run_id="previous")), 1
            ):
                slot = supervisor.root / f"slot{index}"
                slot.with_suffix(".request").write_text(text, encoding="utf-8")
                self.assertEqual(1, supervisor.poll_once())
                self.assertIn("重新发送 #任务", slot.with_suffix(".reply").read_text(encoding="utf-8"))
            self.assertEqual([], fake.calls)

    def test_equipped_item_satisfies_static_acceptance_condition(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None)
            quest = replace(QUEST_2132, accept_items=(ItemCondition(1042003, 1),))
            requires_absence = replace(quest, quest_id=9000, accept_items=(ItemCondition(1042003, 0),))

            def equipped_inventory(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments == ["inspect", "inventory"]:
                    fake.calls.append(arguments)
                    return response(
                        "inspect",
                        {"native_values_valid": True, "items": [], "equipped": [{"item_id": 1042003, "quantity": 1}]},
                    )
                return fake(arguments, timeout)

            supervisor = quest_supervisor.QuestSupervisor(
                root,
                equipped_inventory,
                root / "bot/quest",
                quest_catalog=FakeQuestCatalog(quest, requires_absence),
                catalog=FakeStaticCatalog(),
            )
            message = self.chat_list(supervisor)
        self.assertEqual("静态条件可接：2132 新手法师的第一次修炼", message)

    def test_started_task_lists_by_real_id(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                quest_id=2137,
                progress="001",
                job=300,
            )
            supervisor = self.make_supervisor(root, fake, QUEST_2137)
            listed = self.chat_list(supervisor)
        self.assertEqual("已接任务：2137 新手弓箭手的第二次修炼（进行中；绿水灵 1/40）", listed)

    def test_structured_list_respects_prerequisites_while_chat_holds_slots(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            chat = self.make_supervisor(root, FakeCli())
            fake = FakeCli(job=300, prerequisite_completed=False)
            supervisor = quest_supervisor.QuestSupervisor(
                root, fake, chat.root, quest_catalog=FakeQuestCatalog(QUEST_2132, QUEST_2137), read_only=True
            )
            self.assertEqual(
                {"accepted": [{"id": 2132, "name": "新手法师的第一次修炼"}], "available": [], "incomplete": False},
                supervisor.structured_list(),
            )
            fake.prerequisite_completed = True
            self.assertEqual(
                [{"id": 2137, "name": "新手弓箭手的第二次修炼"}], supervisor.structured_list()["available"]
            )

    def test_chat_reports_verified_progress_and_uncertain_targets(self) -> None:
        objectives = (Objective("mob", 210100, 8), Objective("mob", 130100, 3))
        for progress, targets, status in (
            ("008003", objectives, "待交；绿水灵 8/8，木妖 3/3"),
            ("008", objectives, "进行中；多目标击杀进度编码暂不能确认"),
            (None, objectives, "进行中；击杀进度原文无法解析"),
            (None, (Objective("item", 4000003, 2),), "进行中；树枝 0/2"),
        ):
            with self.subTest(progress=progress, targets=targets), tempfile.TemporaryDirectory() as temporary:
                quest = replace(QUEST_2132, objectives=targets)
                supervisor = self.make_supervisor(Path(temporary), FakeCli(progress=progress), quest)
                self.assertIn(status, self.chat_list(supervisor))

    def test_chat_slot_replies_without_taking_control_for_named_quests(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(progress="002")
            supervisor = self.make_supervisor(root, fake)
            for index, selector in enumerate(("2132", "新手法师的第一次修炼"), 1):
                slot = supervisor.root / f"slot{index}"
                slot.with_suffix(".request").write_text(
                    request_text(f"chat-{index}", "玩家丙", selector), encoding="utf-8"
                )
                self.assertEqual(1, supervisor.poll_once())
                reply = slot.with_suffix(".reply").read_text(encoding="utf-8")
                self.assertIn("sender=玩家丙", reply)
                self.assertIn("只支持查询任务列表", reply)
            self.assertEqual([], fake.calls)

    def test_slot_request_is_claimed_and_reply_blocks_reprocessing(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            quest_root = root / "bot/quest"
            quest_root.mkdir(parents=True)
            (quest_root / "slot1.request").write_text(request_text("list-slot", "玩家丙", ""), encoding="utf-8")
            fake = FakeCli(progress="002")
            supervisor = self.make_supervisor(root, fake)
            self.assertEqual(1, supervisor.poll_once())
            reply = (quest_root / "slot1.reply").read_text(encoding="utf-8")
            (quest_root / "slot1.processing").write_text(request_text("list-slot", "玩家丙", ""), encoding="utf-8")
            self.assertEqual(0, supervisor.poll_once())
            self.assertEqual(reply, (quest_root / "slot1.reply").read_text(encoding="utf-8"))
            self.assertFalse((quest_root / "slot1.request").exists())
            self.assertFalse((quest_root / "slot1.processing").exists())
            self.assertIn("sender=玩家丙", reply)
            self.assertIn("message=已接任务：2132 新手法师的第一次修炼（进行中；绿水灵 2/8）", reply)
            self.assertEqual([["inspect", "quests"], ["inspect", "inventory"], ["inspect", "character"]], fake.calls)

    def test_second_supervisor_cannot_recover_active_processing(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            first = self.make_supervisor(root, FakeCli())
            try:
                with self.assertRaises(quest_supervisor.SupervisorError):
                    self.make_supervisor(root, FakeCli())
            finally:
                first.close()

    def test_bootstrap_starts_and_monitors_supervisor(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        dockerfile = (repo / "docker/gui/Dockerfile").read_text(encoding="utf-8")
        entrypoint = (repo / "docker/gui/entrypoint.sh").read_text(encoding="utf-8")
        bootstrap = (repo / "docker/gui/bootstrap.sh").read_text(encoding="utf-8")
        compose = (repo / "docker/compose.yaml").read_text(encoding="utf-8")
        self.assertIn("BEIDOU_QUEST_ROOT=/work/bot/quest", dockerfile)
        self.assertIn("BEIDOU_QUEST_ROOT: /work/bot/quest", compose)
        self.assertIn('BEIDOU_QUEST_ROOT="$BEIDOU_QUEST_ROOT"', entrypoint)
        self.assertIn("python3 -m beidou_pilot.quest_supervisor", bootstrap)
        self.assertIn("python3 -m beidou_pilot.supply_supervisor", bootstrap)
        self.assertIn('kill -0 "$xvfb_pid" "$wm_pid" "$quest_supervisor_pid" "$supply_supervisor_pid"', bootstrap)


if __name__ == "__main__":
    unittest.main()
