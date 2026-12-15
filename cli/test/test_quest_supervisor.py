"""GUI 容器任务编排器的离线合同。"""

from dataclasses import replace
import fcntl
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

from beidou_pilot import control_lease, quest_supervisor
from beidou_pilot.errors import ClientError
from beidou_pilot.quest_catalog import ItemCondition, Objective, Prerequisite, QuestRecord


QUEST_SCRIPTS = quest_supervisor.IMAGE_BOT_ROOT / "quest"
TRAVEL_SCRIPT = str(QUEST_SCRIPTS / "travel.lua")
QUEST_APPROACH_SCRIPT = str(QUEST_SCRIPTS / "approach.lua")
QUEST_HUNT_SCRIPT = str(QUEST_SCRIPTS / "hunt.lua")
SAFE_SPOT_SCRIPT = str(QUEST_SCRIPTS / "safe_spot.lua")
MOVEMENT_PROBE_SCRIPT = str(QUEST_SCRIPTS / "movement_probe.lua")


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
    descriptions=(),
    start_npc=1032001,
    end_npc=1032001,
    jobs=frozenset({200, 210, 211, 212, 220, 221, 222, 230, 231, 232, 1200, 1210, 1211, 1212}),
    min_level=None,
    max_level=40,
    prerequisites=(),
    accept_items=(),
    objectives=(Objective("mob", 210100, 8),),
    referenced_mobs=(210100,),
    referenced_maps=(101010000,),
    accept_answer=0,
    accept_choice="我们开始修炼吧。",
    reject_answers=frozenset({1}),
    accept_unsupported=(),
    completion_unsupported=(),
    accept_info_numbers=frozenset(),
    completion_info_numbers=frozenset(),
    auto_start=True,
    auto_complete=True,
)
QUEST_2137 = QuestRecord(
    quest_id=2137,
    name="新手弓箭手的第二次修炼",
    descriptions=(),
    start_npc=1012100,
    end_npc=1012100,
    jobs=frozenset({300, 310, 311, 312, 320, 321, 322, 1300, 1310, 1311, 1312}),
    min_level=None,
    max_level=40,
    prerequisites=(Prerequisite(2136, 2),),
    accept_items=(),
    objectives=(Objective("mob", 210100, 40),),
    referenced_mobs=(210100,),
    referenced_maps=(),
    accept_answer=None,
    accept_choice=None,
    reject_answers=frozenset(),
    accept_unsupported=(),
    completion_unsupported=(),
    accept_info_numbers=frozenset(),
    completion_info_numbers=frozenset(),
    auto_start=True,
    auto_complete=True,
)


class FakeQuestCatalog:
    def __init__(self, *entries: QuestRecord) -> None:
        self.values = entries or (QUEST_2132,)

    def entries(self) -> tuple[QuestRecord, ...]:
        return self.values

    def get(self, quest_id: int) -> QuestRecord | None:
        return next((quest for quest in self.values if quest.quest_id == quest_id), None)

    def resolve_name(self, name: str) -> QuestRecord | None:
        return next((quest for quest in self.values if quest.name == name), None)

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

    @staticmethod
    def maps_with_npc(npc_id: int) -> tuple[int, ...]:
        return {1032001: (101000003,), 1012100: (100000201,)}.get(npc_id, ())

    @staticmethod
    def maps_with_monster(monster_id: int) -> tuple[int, ...]:
        return {210100: (101010000,), 130100: (101020000,)}.get(monster_id, ())


class FakeCli:
    def __init__(
        self,
        *,
        quest_state: str = "started",
        progress: str | None = "003",
        map_id: int = 101000003,
        running_script: bool = False,
        release_on_cancel: bool = True,
        hunt_progress: str | None = "008",
        job: int = 200,
        level: int = 8,
        hunt_failure: str | None = None,
        safe_failure: str | None = None,
        dialog_open_after_advance: bool = False,
        dialog_closed_observable: bool = True,
        direct_accept_prompt: bool = False,
        travel_guide_once: bool = False,
        status_failure_after_start: bool = False,
        hunt_start_timeout: bool = False,
        safe_run_timeout: bool = False,
        skill_level: int = 20,
        quest_id: int = 2132,
        skill_id: int = 2001004,
        prerequisite_completed: bool = True,
        accept_narration: bool = False,
    ) -> None:
        self.quest_state = quest_state
        self.progress = progress
        self.map_id = map_id
        self.job = job
        self.level = level
        self.hp = 100
        self.revive_error = None
        self.hunt_failure = hunt_failure
        self.safe_failure = safe_failure
        self.dialog_open_after_advance = dialog_open_after_advance
        self.dialog_closed_observable = dialog_closed_observable
        self.direct_accept_prompt = direct_accept_prompt
        self.travel_guide_once = travel_guide_once
        self.status_failure_after_start = status_failure_after_start
        self.hunt_start_timeout = hunt_start_timeout
        self.safe_run_timeout = safe_run_timeout
        self.skill_level = skill_level
        self.quest_id = quest_id
        self.skill_id = skill_id
        self.prerequisite_completed = prerequisite_completed
        self.accept_narration = accept_narration
        self.dialog_narration = False
        self.dialog_open = False
        self.dialog_choices: list[str] = []
        self.quest_guide_open = False
        self.travel_calls = 0
        self.route_goal = map_id
        self.root: Path | None = None
        self.travel_routes: list[dict[str, object]] = []
        self.release_on_cancel = release_on_cancel
        self.hunt_progress = hunt_progress
        self.calls: list[list[str]] = []
        self.script = {
            "id": "a" * 32, "status": "running", "control_released": False,
            "module_root": r"Z:\opt\beidou-pilot\bot", "modules": [{"name": "lib.agent.manager"}],
        } if running_script else None

    def __call__(self, arguments: list[str], _timeout: float) -> dict[str, object]:
        self.calls.append(arguments)
        quest_record = {"quest_id": self.quest_id, "state": self.quest_state, "progress": self.progress}
        if arguments == ["inspect", "quests", str(self.quest_id)]:
            return response("inspect", {"quests": [quest_record], "unavailable": []})
        if arguments == ["inspect", "quests"]:
            records = [] if self.quest_state == "not_in_client_records" else [quest_record]
            if self.prerequisite_completed:
                records.append({"quest_id": 2136, "state": "completed", "progress": None})
            return response("inspect", {"quests": records, "unavailable": []})
        if arguments == ["inspect", "inventory"]:
            return response("inspect", {"items": [], "equipped": [], "native_values_valid": True, "checksums_valid": True, "unavailable": [], "capacities": {"2": 24}})
        if arguments == ["inspect", "character"]:
            return response(
                "inspect", {"map_id": self.map_id, "native_values_valid": True,
                            "character": {"id": 7, "job": self.job, "level": self.level, "hp": self.hp}}
            )
        if arguments == ["revive"]:
            assert self.script is None or self.script["control_released"] is True
            if self.revive_error:
                return {"ok": False, "error": {"code": "revive_dialog_unavailable", "message": self.revive_error}}
            self.hp = 50
            return response("revive", {"status": "revived"})
        if arguments == ["inspect", "skills"]:
            return response(
                "inspect",
                {
                    "character_id": 7,
                    "skills_complete": True,
                    "skills": {str(self.skill_id): {"level": self.skill_level}},
                },
            )
        if arguments == ["script", "status"]:
            if (
                self.status_failure_after_start
                and self.script is not None
                and self.script.get("id") == "c" * 32
                and self.script.get("status") == "running"
            ):
                raise quest_supervisor.SupervisorError("script status timeout", uncertain=True)
            scripts = [self.script] if self.script is not None else []
            return response("script", {"script": self.script, "scripts": scripts, "held_keys": []})
        if arguments[:2] == ["script", "cancel"]:
            assert self.script is not None
            self.script = {
                **self.script,
                "status": "cancelled" if self.release_on_cancel else "running",
                "control_released": self.release_on_cancel,
            }
            return response("script", {"status": self.script["status"], "script": self.script})
        if arguments[:2] == ["world-map", "route"]:
            goal = int(arguments[3])
            self.route_goal = goal
            return response(
                "world-map",
                {
                    "status": "ok",
                    "legs": [{"from": self.map_id, "portal": "east00", "portal_at": [[120, 30]], "to": goal}],
                },
            )
        if arguments[:3] == ["script", "run", TRAVEL_SCRIPT]:
            assert self.root is not None
            route = json.loads((self.root / "bot/route.json").read_text(encoding="utf-8"))
            self.travel_routes.append(route)
            self.travel_calls += 1
            if self.travel_guide_once and self.travel_calls == 1:
                self.map_id = 101000000
                self.dialog_open = True
                self.quest_guide_open = True
                return {
                    "ok": False,
                    "error": {
                        "code": "bridge_script_error",
                        "message": "travel failed",
                        "details": {
                            "script": {
                                "id": "b" * 32,
                                "status": "failed",
                                "control_released": True,
                                "return_reason": "timeout",
                            },
                            "last_state": {"held_keys": []},
                        },
                    },
                }
            self.map_id = int(route["goal"])
            report = {
                "status": "completed",
                "script": {"id": "b" * 32, "status": "completed", "control_released": True},
                "last_state": {"held_keys": []},
            }
            return response("script", report)
        if arguments[:3] == ["script", "run", QUEST_APPROACH_SCRIPT]:
            return response(
                "script",
                {
                    "status": "completed",
                    "script": {"id": "f" * 32, "status": "completed", "control_released": True},
                    "last_state": {"held_keys": []},
                },
            )
        if arguments[:3] == ["script", "start", QUEST_HUNT_SCRIPT]:
            self.script = {
                "id": "c" * 32,
                "module_root": r"Z:\opt\beidou-pilot\bot",
                "modules": [{"name": "lib.quest.combat"}],
                "status": "failed" if self.hunt_failure else "running",
                "control_released": self.hunt_failure is not None,
            }
            if self.hunt_failure:
                self.script["return_reason"] = self.hunt_failure
            else:
                self.progress = self.hunt_progress
            if self.hunt_start_timeout:
                raise quest_supervisor.SupervisorError("script start timeout", uncertain=True)
            return response(
                "script",
                {"script_id": self.script["id"], "status": "running", "seconds": None, "continuous": True},
            )
        if arguments[:3] == ["script", "run", SAFE_SPOT_SCRIPT]:
            if self.safe_run_timeout:
                self.script = {
                    "id": "d" * 32, "status": "running", "control_released": False,
                    "module_root": r"Z:\opt\beidou-pilot\bot", "modules": [{"name": "lib.quest.refuge"}],
                }
                raise quest_supervisor.SupervisorError("safe spot timeout", uncertain=True)
            if self.safe_failure:
                return {
                    "ok": False,
                    "error": {
                        "code": "bridge_script_error",
                        "message": "safe spot failed",
                        "details": {
                            "script": {
                                "id": "d" * 32,
                                "status": "failed",
                                "control_released": True,
                                "return_reason": self.safe_failure,
                            },
                            "last_state": {"held_keys": []},
                        },
                    },
                }
            return response(
                "script",
                {
                    "status": "completed",
                    "script": {
                        "id": "d" * 32,
                        "status": "completed",
                        "control_released": True,
                        "return_reason": "arrived_safe",
                    },
                    "last_state": {"held_keys": []},
                },
            )
        if arguments[:1] == ["talk"]:
            self.quest_guide_open = False
            self.dialog_open = True
            self.dialog_choices = (
                ["我们开始修炼吧。"]
                if self.quest_state == "not_in_client_records" and self.direct_accept_prompt
                else ["新手法师的第一次修炼 (可完成)"]
                if self.quest_state == "started"
                else ["新手法师的第一次修炼"]
            )
            return response("talk", {"status": "opened"})
        if arguments[:2] == ["dialog", "select"]:
            selector = arguments[2]
            if selector not in self.dialog_choices:
                return {"ok": False, "error": {"code": "target_not_found", "message": "missing choice"}}
            self.dialog_narration = (
                self.accept_narration
                and selector == "新手法师的第一次修炼"
                and self.quest_state == "not_in_client_records"
            )
            self.dialog_choices = (
                []
                if self.dialog_narration
                else ["我们开始修炼吧。"]
                if selector == "新手法师的第一次修炼" and self.quest_state == "not_in_client_records"
                else []
            )
            return response("dialog", {"action": "select"})
        if arguments[:2] == ["dialog", "advance"]:
            if self.dialog_narration:
                self.dialog_narration = False
                self.dialog_choices = ["我们开始修炼吧。"]
                return response("dialog", {"status": "choice_required"})
            if self.quest_guide_open:
                self.quest_guide_open = False
                self.dialog_open = False
                return response("dialog", {"status": "closed"})
            self.quest_state = "started" if self.quest_state == "not_in_client_records" else "completed"
            self.progress = "000" if self.quest_state == "started" else None
            self.dialog_open = self.dialog_open_after_advance
            self.dialog_choices = []
            return response("dialog", {"status": "closed"})
        if arguments[:2] == ["dialog", "read"]:
            if self.quest_guide_open:
                dialog = {
                    "dialog_open": True,
                    "focused_talk_dialog_open": True,
                    "registered_talk_dialog_open": True,
                    "registered_talk_count": 1,
                    "npc_id": 9000066,
                    "dialog_type": 0,
                    "lines": ["你需要前往相应的地图收集进度，去寻找踪迹吧！"],
                    "choices": [],
                }
            elif self.dialog_open:
                dialog = {"dialog_open": True, "choices": [{"text": text} for text in self.dialog_choices]}
            elif self.dialog_closed_observable:
                dialog = {
                    "dialog_open": None,
                    "script_dialog_open": False,
                    "focused_talk_dialog_open": False,
                    "registered_talk_dialog_open": False,
                    "registered_talk_count": 0,
                }
            else:
                dialog = {"dialog_open": None}
            return response("dialog", dialog)
        if arguments[:2] == ["dialog", "end"]:
            self.dialog_open = False
            self.quest_guide_open = False
            self.dialog_choices = []
            return response("dialog", {"status": "closed"})
        if arguments[:3] == ["script", "run", MOVEMENT_PROBE_SCRIPT]:
            return response(
                "script",
                {
                    "status": "completed",
                    "script": {
                        "id": "e" * 32,
                        "status": "completed",
                        "control_released": True,
                        "return_reason": "movement_confirmed",
                    },
                    "last_state": {"held_keys": []},
                },
            )
        raise AssertionError(f"unexpected CLI call: {arguments}")


class ConsumableValidationTest(unittest.TestCase):
    def test_inventory_validation(self):
        valid = {"native_values_valid": True, "checksums_valid": True, "unavailable": [], "capacities": {"2": 24},
                 "items": [{"inventory_type": 2, "slot": 1, "item_id": 2000000, "quantity": 1}]}
        self.assertEqual(quest_supervisor.QuestSupervisor._consumable_count(valid, 2000000), 1)
        for key, value in (("native_values_valid", False), ("checksums_valid", False),
                           ("unavailable", ["items"]), ("items", None), ("capacities", {}), ("capacities", {"2": 0})):
            with self.subTest(key=key), self.assertRaises(quest_supervisor.SupervisorError):
                quest_supervisor.QuestSupervisor._consumable_count({**valid, key: value}, 2000000)
        for key, value in (("slot", 0), ("quantity", None), ("item_id", None), ("inventory_type", None)):
            item = {**valid["items"][0], key: value}
            with self.subTest(key=key), self.assertRaises(quest_supervisor.SupervisorError):
                quest_supervisor.QuestSupervisor._consumable_count({**valid, "items": [item]}, 2000000)
        for items in ([valid["items"][0], valid["items"][0]], [{**valid["items"][0], "slot": 25}], [{**valid["items"][0], "item_id": 0}]):
            with self.subTest(items=items), self.assertRaises(quest_supervisor.SupervisorError):
                quest_supervisor.QuestSupervisor._consumable_count({**valid, "items": items}, 2000000)
        self.assertEqual(quest_supervisor.QuestSupervisor._consumable_count({**valid, "items": []}, 2000000), 0)


class QuestSupervisorContract(unittest.TestCase):
    def write_bot_config(self, root: Path, skill_id: int = 2001004) -> None:
        config = root / "bot/config.conf"
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text(f"attack_mode=skill\nattack_skill_id={skill_id}\n", encoding="utf-8")

    def make_supervisor(self, root: Path, fake: FakeCli, *quests: QuestRecord) -> quest_supervisor.QuestSupervisor:
        self.write_bot_config(root, fake.skill_id)
        fake.root = root
        return quest_supervisor.QuestSupervisor(
            root,
            fake,
            root / "bot/quest",
            lambda _: None,
            quest_catalog=FakeQuestCatalog(*(quests or (QUEST_2132,))),
            catalog=FakeStaticCatalog(),
        )

    def test_consumable_fence_blocks_new_request_and_restart(self) -> None:
        quest = replace(QUEST_2132, objectives=(Objective("item", 2000000, 0),), consumable_item_id=2000000)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(progress=None)
            supervisor = self.make_supervisor(root, fake, quest)
            supervisor.fences.mkdir(parents=True)
            fence = supervisor.fences / "consumable-7-2132-2000000.json"
            fence.write_text(json.dumps({"status": "pending", "character_id": 7, "quest_id": 2132, "item_id": 2000000}))
            for request_id in ("first", "second"):
                with patch.object(supervisor, "_interaction") as interaction:
                    message = supervisor.process(quest_supervisor.QuestRequest(request_id, "玩家", "2132"))
                    self.assertIn("消费结果未知", message)
                    interaction.assert_not_called()
            supervisor.lock_file.close()
            restarted = self.make_supervisor(root, fake, quest)
            with patch.object(restarted, "_interaction") as interaction:
                self.assertIn("消费结果未知", restarted.process(quest_supervisor.QuestRequest("third", "玩家", "2132")))
                interaction.assert_not_called()
            restarted.lock_file.close()

    def test_consumable_confirmed_allows_delivery_without_replay(self) -> None:
        quest = replace(QUEST_2132, objectives=(Objective("item", 2000000, 0),), consumable_item_id=2000000)
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli(progress=None)
            supervisor = self.make_supervisor(Path(temporary), fake, quest)
            supervisor.fences.mkdir(parents=True)
            (supervisor.fences / "consumable-7-2132-2000000.json").write_text(json.dumps(
                {"status": "confirmed", "character_id": 7, "quest_id": 2132, "item_id": 2000000}))
            with patch.object(supervisor, "_interaction", return_value=quest_supervisor.QuestState("completed", None)) as interaction, patch.object(supervisor, "_run_script") as run:
                message = supervisor.process(quest_supervisor.QuestRequest("confirmed", "玩家", "2132"))
                self.assertIn("已完成", message)
                interaction.assert_called_once()
                run.assert_not_called()
            supervisor.lock_file.close()

    def test_consumable_with_other_objectives_or_unsupported_never_plans_use(self) -> None:
        base = replace(QUEST_2132, objectives=(Objective("item", 2000000, 0),), consumable_item_id=2000000)
        with tempfile.TemporaryDirectory() as temporary:
            supervisor = self.make_supervisor(Path(temporary), FakeCli(progress="000"), base)
            with patch.object(supervisor, "_consumable_count", return_value=1):
                for quest in (replace(base, objectives=base.objectives + (Objective("mob", 210100, 8),)),
                              replace(base, completion_unsupported=("script",)),
                              replace(base, completion_info_numbers=frozenset({1}))):
                    with self.subTest(quest=quest):
                        self.assertNotEqual(supervisor._plan(quest, quest_supervisor.QuestState("started", "000")).kind, "use")
            supervisor.lock_file.close()

    def test_consumable_quest_identity_must_match(self) -> None:
        request = quest_supervisor.QuestRequest("identity", "玩家", "2132")
        valid = {"instance_id": "instance", "scene_generation": 4,
                 "client": {"instance_id": "instance", "run_id": "test-run"}, "unavailable": [],
                 "quests": [{"quest_id": 2132, "state": "started", "progress": None}]}
        with tempfile.TemporaryDirectory() as temporary:
            supervisor = self.make_supervisor(Path(temporary), FakeCli(), QUEST_2132)
            for changed in ({"scene_generation": 5}, {"instance_id": "other"},
                            {"client": {"instance_id": "instance", "run_id": "other"}},
                            {"unavailable": ["quests"]}):
                with self.subTest(changed=changed), patch.object(supervisor, "_data", return_value={**valid, **changed}), self.assertRaises(quest_supervisor.SupervisorError):
                    supervisor._consumable_quest_state(QUEST_2132, request, "instance", 4)
            supervisor.lock_file.close()

    def test_consumable_dispatch_outcomes_keep_fence(self) -> None:
        quest = replace(QUEST_2132, objectives=(Objective("item", 2000000, 0),), consumable_item_id=2000000)
        for outcome in ("dispatched", "draft_rejected", "no_script", "wrong_reason", "no_id", "wrong_status", "not_released", "success_no_id", "success_wrong_status", "success_not_released", "timeout", "unreleased", "bad_checksum"):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as temporary:
                fake = FakeCli(progress=None)
                count = [1]
                identity = {"instance_id": "instance", "scene_generation": 4,
                            "client": {"instance_id": "instance", "run_id": "test-run"}}
                def runner(arguments, timeout):
                    if arguments == ["inspect", "character"]:
                        return response("inspect", {**identity, "map_id": 123, "character": {"id": 7, "hp": 100}, "native_values_valid": True, "map_checksum_valid": True, "character_checksum_valid": True, "unavailable": []})
                    if arguments == ["inspect", "quests", "2132"]:
                        return response("inspect", {**identity, "unavailable": [], "quests": [{"quest_id": 2132, "state": "started", "progress": None}]})
                    if arguments == ["inspect", "inventory"]:
                        items = ([{"inventory_type": 2, "slot": 1, "item_id": 2000000, "quantity": 1}]
                                 if count[0] else [])
                        return response("inspect", {**identity, "native_values_valid": True,
                            "checksums_valid": not (outcome == "bad_checksum" and count[0] == 0),
                            "unavailable": [], "capacities": {"2": 24}, "items": items, "equipped": []})
                    return fake(arguments, timeout)
                supervisor = self.make_supervisor(Path(temporary), fake, quest)
                supervisor.runner = runner
                def run(*args, **kwargs):
                    if outcome in {"timeout", "unreleased"}:
                        raise quest_supervisor.SupervisorError("unknown", uncertain=True, retain_lease=outcome == "unreleased")
                    if outcome in {"draft_rejected", "no_script", "wrong_reason", "no_id", "wrong_status", "not_released"}:
                        script = {"id": "" if outcome == "no_id" else "session-1",
                                  "status": "completed" if outcome == "wrong_status" else "failed",
                                  "control_released": outcome != "not_released",
                                  "return_reason": "draft_rejected" if outcome != "wrong_reason" else "other"}
                        return ({"script": None if outcome == "no_script" else script}, "draft_rejected")
                    count[0] = 0
                    return ({"script": {"id": "" if outcome == "success_no_id" else "session-1",
                                        "status": "failed" if outcome == "success_wrong_status" else "completed",
                                        "control_released": outcome != "success_not_released",
                                        "return_reason": "dispatched"}}, None)
                with patch.object(supervisor, "_run_script", side_effect=run) as dispatch, patch.object(
                    supervisor, "_interaction", return_value=quest_supervisor.QuestState("completed", None)) as interaction:
                    attempt = quest_supervisor.QuestRequest("attempt", "玩家", "2132")
                    supervisor.process(attempt)
                    record = json.loads((supervisor.fences / "consumable-7-2132-2000000.json").read_text())
                    self.assertEqual(record["status"], {"dispatched": "confirmed", "draft_rejected": "rejected"}.get(outcome, "pending"))
                    self.assertEqual(interaction.call_count, int(outcome == "dispatched"))
                    self.assertEqual(dispatch.call_count, 1)
                    if outcome == "draft_rejected":
                        self.assertIn("未派发", supervisor.process(attempt))
                        self.assertEqual(dispatch.call_count, 1)
                        dispatch.side_effect = lambda *args, **kwargs: (count.__setitem__(0, 0) or {"script": {"id": "session-2", "status": "completed", "control_released": True, "return_reason": "dispatched"}}, None)
                        supervisor.process(quest_supervisor.QuestRequest("retry", "玩家", "2132"))
                        self.assertEqual(dispatch.call_count, 2)
                        self.assertEqual(json.loads((supervisor.fences / "consumable-7-2132-2000000.json").read_text())["status"], "confirmed")
                supervisor.lock_file.close()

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

    def test_empty_selector_lists_covered_quest_without_stopping_script(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True, progress="003")
            fake.hp = 0
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("list-1", "玩家", ""))
        self.assertEqual("已接任务：2132 新手法师的第一次修炼（进行中；绿水灵 3/8）", message)
        self.assertEqual([["inspect", "quests"], ["inspect", "inventory"], ["inspect", "character"]], fake.calls)

    def test_disabled_quest_or_required_step_keeps_manager_and_read_only_queries(self) -> None:
        for module in ("quest", "hunt", "travel", "revive"):
            with self.subTest(module=module), tempfile.TemporaryDirectory() as temporary:
                fake = FakeCli(running_script=True)
                if module == "revive":
                    fake.hp = 0
                supervisor = self.make_supervisor(Path(temporary), fake)
                (supervisor.bot_root / "config.conf").write_text(f"manage_{module}=0\n", encoding="utf-8")
                self.assertEqual(supervisor.structured_list()["accepted"][0]["id"], 2132)
                self.assertIn("2132", supervisor.process(quest_supervisor.QuestRequest("list", "玩家", "")))
                result = supervisor.process(quest_supervisor.QuestRequest("run", "玩家", "2132"))
                self.assertEqual(result.status, "blocked")
                self.assertIn(f"manage_{module}", result)
                self.assertTrue(all(call[0] == "inspect" for call in fake.calls), fake.calls)
                self.assertFalse(supervisor.control_lease_path.exists())

    def test_disabling_quest_after_approach_blocks_npc_input(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli(progress="008")
            supervisor = self.make_supervisor(Path(temporary), fake)

            def run(args, timeout):
                response = fake(args, timeout)
                if args[:3] == ["script", "run", QUEST_APPROACH_SCRIPT]:
                    (supervisor.bot_root / "config.conf").write_text("manage_quest=0\n", encoding="utf-8")
                return response

            supervisor.runner = run
            result = supervisor.process(quest_supervisor.QuestRequest("run", "玩家", "2132"))
            self.assertEqual(result.status, "blocked")
            self.assertIn("manage_quest", result)
            self.assertNotIn(["talk", "1032001"], fake.calls)
            self.assertFalse(supervisor.control_lease_path.exists())

    def test_actionable_task_revives_before_workflow_or_reports_failure(self) -> None:
        for error in (None, "未识别复活确认窗口"):
            with self.subTest(error=error), tempfile.TemporaryDirectory() as temporary:
                fake = FakeCli(running_script=True, progress="003")
                fake.hp = 0
                fake.revive_error = error
                supervisor = self.make_supervisor(Path(temporary), fake)
                request = quest_supervisor.QuestRequest("dead-task", "玩家", "2132")
                message = supervisor.process(request)
                self.assertEqual(1, fake.calls.count(["revive"]))
                self.assertLess(fake.calls.index(["script", "cancel", "--session", "a" * 32]),
                                fake.calls.index(["revive"]))
                hunt_starts = [index for index, args in enumerate(fake.calls) if args[:3] == ["script", "start", QUEST_HUNT_SCRIPT]]
                if error is None:
                    self.assertEqual(50, fake.hp)
                    self.assertTrue(hunt_starts)
                    self.assertLess(fake.calls.index(["revive"]), hunt_starts[0])
                else:
                    self.assertIn(error, message)
                    self.assertFalse(hunt_starts)
                    self.assertEqual(message, supervisor.process(request))
                    self.assertEqual(1, fake.calls.count(["revive"]))

    def test_task_rejects_unknown_hp_without_reviving_or_running(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli(running_script=True)
            fake.hp = None
            supervisor = self.make_supervisor(Path(temporary), fake)
            message = supervisor.process(quest_supervisor.QuestRequest("unknown-hp", "玩家", "2132"))
            self.assertIn("角色 HP 无法确认", message)
            self.assertNotIn(["revive"], fake.calls)
            self.assertFalse(any(args[:1] == ["script"] for args in fake.calls))

    def test_empty_selector_lists_only_static_eligible_or_started_tasks(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            eligible = FakeCli(quest_state="not_in_client_records", progress=None)
            eligible_message = self.make_supervisor(root, eligible).process(
                quest_supervisor.QuestRequest("list-eligible", "玩家", "")
            )
        self.assertEqual("静态条件可接：2132 新手法师的第一次修炼", eligible_message)
        self.assertEqual([["inspect", "quests"], ["inspect", "inventory"], ["inspect", "character"]], eligible.calls)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            ineligible = FakeCli(quest_state="not_in_client_records", progress=None, job=100)
            ineligible_message = self.make_supervisor(root, ineligible).process(
                quest_supervisor.QuestRequest("list-ineligible", "玩家", "")
            )
        self.assertEqual("当前没有已接任务，也没有可完整核验为可接的任务。", ineligible_message)

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            unknown = FakeCli(quest_state="unknown", progress=None)
            unknown_message = self.make_supervisor(root, unknown).process(
                quest_supervisor.QuestRequest("list-unknown", "玩家", "")
            )
        self.assertEqual("状态未知、未列出：2132 新手法师的第一次修炼", unknown_message)

    def test_targeted_quest_rejects_a_different_returned_id_before_control(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli()
            supervisor = self.make_supervisor(root, fake)

            def mismatched_record(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments == ["inspect", "quests", "2132"]:
                    fake.calls.append(arguments)
                    return response(
                        "inspect",
                        {
                            "quests": [{"quest_id": 2137, "state": "started", "progress": "001"}],
                            "unavailable": [],
                        },
                    )
                return fake(arguments, timeout)

            supervisor.runner = mismatched_record
            message = supervisor.process(quest_supervisor.QuestRequest("mismatched-record", "玩家", "2132"))
        self.assertEqual("任务状态不可用，已停下。", message)
        self.assertEqual([["inspect", "quests", "2132"]], fake.calls)

    def test_incomplete_quest_observation_neither_claims_static_availability_nor_accepts(self) -> None:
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
            listed = supervisor.process(quest_supervisor.QuestRequest("incomplete-list", "玩家", ""))
            selected = supervisor.process(quest_supervisor.QuestRequest("incomplete-select", "玩家", "2132"))
        self.assertEqual(
            "状态未知、未列出：客户端任务记录不完整，静态可接任务未列出",
            listed,
        )
        self.assertEqual(
            "2132 新手法师的第一次修炼：接取条件无法核验（客户端任务记录不完整）。",
            selected,
        )
        self.assertFalse(any(call[0] in {"script", "talk", "dialog"} for call in fake.calls))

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

    def test_selector_accepts_only_id_or_exact_name(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="completed", progress=None)
            supervisor = self.make_supervisor(root, fake)
            by_id = supervisor.process(quest_supervisor.QuestRequest("id-1", "玩家", "2132"))
            by_name = supervisor.process(quest_supervisor.QuestRequest("id-2", "玩家", "新手法师的第一次修炼"))
            partial = supervisor.process(quest_supervisor.QuestRequest("id-3", "玩家", "第一次修炼"))
        self.assertIn("已完成", by_id)
        self.assertIn("已完成", by_name)
        self.assertIn("没有找到真实任务", partial)

    def test_unaccepted_and_ready_to_turn_in_do_not_click_without_locatable_npc(self) -> None:
        scenarios = (("not_in_client_records", None, "接取"), ("started", "008", "交付"))
        for state, progress, action in scenarios:
            with self.subTest(state=state), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                fake = FakeCli(quest_state=state, progress=progress, running_script=True)
                unsupported = replace(QUEST_2132, start_npc=9999999, end_npc=9999999)
                supervisor = self.make_supervisor(root, fake, unsupported)
                message = supervisor.process(quest_supervisor.QuestRequest("safe-" + state, "玩家", "2132"))
                self.assertIn(action + "步骤不支持", message)
                self.assertFalse(any(call[0] in {"talk", "dialog"} for call in fake.calls))

    def test_started_task_stops_bot_routes_hunts_approaches_and_turns_in(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True, progress="003", hunt_progress="008")
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("hunt-1", "玩家", "2132"))
            route = json.loads((root / "bot/route.json").read_text(encoding="utf-8"))
            quest_conf = (root / "bot/quest.conf").read_text(encoding="utf-8")
            quest_target = (root / "bot/quest_target.conf").read_text(encoding="utf-8")
        self.assertIn("已完成", message)
        cancel_index = next(index for index, call in enumerate(fake.calls) if call[:2] == ["script", "cancel"])
        route_index = next(index for index, call in enumerate(fake.calls) if call[:2] == ["world-map", "route"])
        travel_index = next(
            index for index, call in enumerate(fake.calls) if call[:3] == ["script", "run", TRAVEL_SCRIPT]
        )
        travel_call = fake.calls[travel_index]
        hunt_index = next(
            index for index, call in enumerate(fake.calls) if call[:3] == ["script", "start", QUEST_HUNT_SCRIPT]
        )
        self.assertLess(cancel_index, travel_index)
        self.assertIn(["world-map", "route", "101000003", "101010000"], fake.calls)
        self.assertIn(["world-map", "route", "101010000", "101000000"], fake.calls)
        self.assertLess(route_index, travel_index)
        self.assertLess(travel_index, hunt_index)
        self.assertIn(["--budget-ms", "500"], [travel_call[index : index + 2] for index in range(len(travel_call) - 1)])
        self.assertEqual(101000003, route["goal"])
        self.assertEqual([{"map": 101000000, "portal": "jobin00", "x": 334, "y": -3987}], route["legs"])
        self.assertEqual("quest_id=2132\nmob_ids=210100\ncount=1\nseconds=240\nexternal_state=1\n", quest_conf)
        self.assertEqual("map_id=101000003\nnpc_id=1032001\n", quest_target)
        approach_index = next(
            index for index, call in enumerate(fake.calls) if call[:3] == ["script", "run", QUEST_APPROACH_SCRIPT]
        )
        talk_index = fake.calls.index(["talk", "1032001"])
        self.assertLess(approach_index, talk_index)

    def test_navigation_closes_exact_quest_guide_and_replans_once(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(progress="000", hunt_progress="008", travel_guide_once=True)
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("guide-1", "玩家", "2132"))
        self.assertIn("已完成", message)
        self.assertEqual(4, fake.travel_calls)
        self.assertIn(["dialog", "advance", "--seconds", "5"], fake.calls)

    def test_task_map_hint_constrains_duplicate_life_candidates_before_route_scoring(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(map_id=101000003)
            supervisor = self.make_supervisor(root, fake)
            selected = supervisor._select_map((101010000, 101020000), (101020000,))
        self.assertEqual(101020000, selected)
        self.assertIn(["world-map", "route", "101000003", "101020000"], fake.calls)
        self.assertNotIn(["world-map", "route", "101000003", "101010000"], fake.calls)

    def test_route_and_quest_config_share_the_stable_mailbox_parent(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            client_root = root / "runtime/default/run-id"
            quest_root = root / "bot/quest"
            fake = FakeCli(progress="003", hunt_progress="008")
            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                client_root,
                fake,
                quest_root,
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            supervisor.process(quest_supervisor.QuestRequest("stable-config", "玩家", "2132"))
            self.assertTrue((root / "bot/route.json").is_file())
            self.assertTrue((root / "bot/quest.conf").is_file())
            self.assertTrue((root / "bot/quest_target.conf").is_file())
            self.assertFalse((client_root / "bot/route.json").exists())
            self.assertFalse((client_root / "bot/quest.conf").exists())
            self.assertFalse((client_root / "bot/quest_target.conf").exists())

    def test_unconfirmed_release_fences_request_and_never_navigates(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True, release_on_cancel=False)
            supervisor = self.make_supervisor(root, fake)
            request = quest_supervisor.QuestRequest("unknown-1", "玩家", "2132")
            first = supervisor.process(request)
            before_duplicate = len(fake.calls)
            duplicate = supervisor.process(request)
            fence = json.loads(next((root / "bot/quest/fences").glob("*.json")).read_text(encoding="utf-8"))
            lease_exists = supervisor.control_lease_path.exists()
        self.assertIn("未确认终止并释放输入", first)
        self.assertIn("未重放", duplicate)
        self.assertEqual(before_duplicate, len(fake.calls))
        self.assertEqual("unknown", fence["status"])
        self.assertTrue(lease_exists)
        self.assertFalse(any(call[:3] == ["script", "run", TRAVEL_SCRIPT] for call in fake.calls))

    def test_final_status_failure_recovers_only_original_released_sessions_without_replay(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True)
            supervisor = self.make_supervisor(root, fake)
            request = quest_supervisor.QuestRequest("lost", "web", "2132", character_id=7, instance_id="gui")
            reads = []
            snapshot = {}

            def runner(args, timeout):
                reads.append(args)
                if args == ["script", "status"] and reads.count(args) == 2:
                    return {"ok": False, "error": {"code": "state_stale", "message": "private diagnostic"}}
                if args == ["bridge", "status"]:
                    if not snapshot:
                        raise quest_supervisor.SupervisorError("timeout", uncertain=True)
                    return response("bridge", snapshot)
                return fake(args, timeout)

            supervisor.runner = runner
            result = supervisor.process(request)
            self.assertEqual(result.status, "unknown")
            self.assertIn("state_stale", result)
            self.assertNotIn("private diagnostic", result)
            self.assertFalse(any(args[:2] == ["script", "run"] for args in reads))
            fence = supervisor._read_fence(request)
            self.assertEqual(fence["status"], "unknown")
            self.assertTrue(fence["step"].endswith(":final-status"))
            lease = supervisor.control_lease_path
            original = lease.read_bytes()
            self.assertNotIn(json.loads(original)["token"], json.dumps(fence))
            supervisor.close()
            supervisor = self.make_supervisor(root, fake)
            supervisor.runner = runner
            self.assertEqual(lease.read_bytes(), original)
            with self.assertRaises(quest_supervisor.SupervisorError), supervisor._workflow_control(
                replace(request, request_id="other")
            ):
                self.fail("new workflow must not cancel sessions or bypass the pending check")
            reads.clear()
            supervisor.poll_once()
            self.assertEqual(reads, [["bridge", "status"]])
            self.assertEqual(lease.read_bytes(), original)
            released = dict(fake.script)
            good = {"ready": True, "run_id": request.run_id, "instance_id": "gui", "character": {"id": 7},
                    "command": {"status": "idle"}, "held_keys": [], "scripts": [released]}
            for change in (
                {"ready": False}, {"run_id": "different"}, {"instance_id": "different"}, {"character": {"id": 8}},
                {"held_keys": [39]}, {"command": {"status": "running"}}, {"scripts": []},
                {"scripts": [{**released, "id": "unrelated"}]}, {"scripts": [{**released, "control_released": False}]},
                {"scripts": [released, {"id": "other", "status": "running", "control_released": True}]},
            ):
                with self.subTest(change=change):
                    snapshot = {**good, **change}
                    supervisor._recover_release()
                    self.assertEqual(lease.read_bytes(), original)
            snapshot = good
            fence_path = supervisor._fence_path(request)
            fence_path.write_text(json.dumps({**fence, "status": "processing"}))
            supervisor._recover_release()
            self.assertTrue(lease.exists())
            fence_path.write_text(json.dumps(fence))
            with control_lease.hold_workflow_lock(supervisor.workflow_lock_path):
                supervisor._recover_release()
                self.assertTrue(lease.exists())
            lease.write_text(json.dumps({**json.loads(original), "token": "replacement"}))
            supervisor._recover_release()
            self.assertTrue(lease.exists())
            lease.write_bytes(original)
            supervisor.next_release_check = 0
            supervisor.poll_once()
            self.assertFalse(lease.exists())
            self.assertEqual(supervisor._read_fence(request), fence)
            self.assertIn("未重放", supervisor.process(request))
            self.assertTrue(all(args == ["bridge", "status"] for args in reads))
            supervisor.close()

    def test_interrupted_processing_becomes_unknown_reply_without_cli(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            quest_root = root / "bot/quest"
            quest_root.mkdir(parents=True)
            processing = quest_root / "slot2.processing"
            processing.write_text(request_text("stale-1", "玩家乙", "2132"), encoding="utf-8")
            fake = FakeCli()
            supervisor = self.make_supervisor(root, fake)
            self.assertEqual(1, supervisor.poll_once())
            reply = (quest_root / "slot2.reply").read_text(encoding="utf-8")
            self.assertEqual(0, supervisor.poll_once())
        self.assertIn("sender=玩家乙", reply)
        self.assertIn("结果未知", reply)
        self.assertFalse(processing.exists())
        self.assertEqual([], fake.calls)

    def test_unknown_selector_does_not_touch_client(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True)
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("missing-1", "玩家", "213"))
        self.assertIn("没有找到真实任务", message)
        self.assertEqual([], fake.calls)

    def test_invalid_progress_stops_before_control_actions(self) -> None:
        for index, progress in enumerate(("???", "", None)):
            with self.subTest(progress=progress), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                fake = FakeCli(progress=progress, running_script=True)
                supervisor = self.make_supervisor(root, fake)
                message = supervisor.process(quest_supervisor.QuestRequest(f"progress-{index}", "玩家", "2132"))
            self.assertIn("击杀进度原文无法解析", message)
            self.assertEqual([["inspect", "quests", "2132"]], fake.calls)

    def test_started_quest_uses_actual_combat_capability_without_task_profession_whitelist(self) -> None:
        cases = (
            (FakeCli(job=100), None),
            (FakeCli(skill_level=0), None),
            (FakeCli(), "attack_mode=basic\nattack_skill_id=2001004\n"),
            (FakeCli(), "attack_mode=skill\nattack_skill_id=1000\n"),
            (FakeCli(), "attack_mode=skill\nattack_skill_id=2001002\n"),
        )
        for index, (fake, config) in enumerate(cases):
            with self.subTest(index=index), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                supervisor = self.make_supervisor(root, fake)
                if config is not None:
                    (root / "bot/config.conf").write_text(config, encoding="utf-8")
                message = supervisor.process(quest_supervisor.QuestRequest(f"hunting-ready-{index}", "玩家", "2132"))
            self.assertIn("狩猎步骤不支持", message)
            self.assertFalse(any(call[:2] == ["script", "start"] for call in fake.calls))

    def test_equipped_item_satisfies_static_acceptance_condition(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None)
            quest = replace(QUEST_2132, accept_items=(ItemCondition(1042003, 1),))

            def equipped_inventory(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments == ["inspect", "inventory"]:
                    fake.calls.append(arguments)
                    return response(
                        "inspect",
                        {"native_values_valid": True, "items": [], "equipped": [{"item_id": 1042003, "quantity": 1}]},
                    )
                return fake(arguments, timeout)

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                equipped_inventory,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(quest),
                catalog=FakeStaticCatalog(),
            )
            message = supervisor.process(quest_supervisor.QuestRequest("equipped", "玩家", ""))
        self.assertEqual("静态条件可接：2132 新手法师的第一次修炼", message)

    def test_nonpositive_item_condition_requires_absence(self) -> None:
        quest = replace(QUEST_2132, accept_items=(ItemCondition(4000000, 0),))
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None)
            supervisor = self.make_supervisor(root, fake, quest)
            eligible, reason = supervisor._eligibility(
                quest,
                {"job": 200, "level": 8},
                {2136: quest_supervisor.QuestState("completed", None)},
                {4000000: 1},
            )
        self.assertIs(eligible, False)
        self.assertIn("不持有物品", reason)

    def test_issue_567_archer_started_task_lists_and_hunts_by_real_id(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                quest_id=2137,
                progress="001",
                hunt_progress="005",
                job=300,
                skill_id=3001004,
            )
            supervisor = self.make_supervisor(root, fake, QUEST_2137)
            listed = supervisor.process(quest_supervisor.QuestRequest("archer-list", "玩家", ""))
            message = supervisor.process(quest_supervisor.QuestRequest("archer-hunt", "玩家", "2137"))
            quest_conf = (root / "bot/quest.conf").read_text(encoding="utf-8")
        self.assertEqual("已接任务：2137 新手弓箭手的第二次修炼（进行中；绿水灵 1/40）", listed)
        self.assertIn("绿水灵 5/40", message)
        self.assertIn("quest_id=2137", quest_conf)
        self.assertTrue(any(call[:3] == ["script", "start", QUEST_HUNT_SCRIPT] for call in fake.calls))

    def test_started_task_is_authoritative_even_when_static_job_condition_differs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=2137, progress="001", hunt_progress="005", job=100)
            supervisor = self.make_supervisor(root, fake, QUEST_2137)
            (root / "bot/config.conf").write_text("attack_mode=melee\n", encoding="utf-8")
            message = supervisor.process(quest_supervisor.QuestRequest("started-other-job", "玩家", "2137"))
        self.assertIn("绿水灵 5/40", message)
        self.assertTrue(any(call[:3] == ["script", "start", QUEST_HUNT_SCRIPT] for call in fake.calls))

    def test_unstarted_task_applies_original_job_and_prerequisite_conditions(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=2137, quest_state="not_in_client_records", progress=None, job=200)
            supervisor = self.make_supervisor(root, fake, QUEST_2137)
            message = supervisor.process(quest_supervisor.QuestRequest("blocked-archer", "玩家", "2137"))
        self.assertIn("当前职业不满足任务原版条件", message)
        self.assertFalse(any(call[0] in {"talk", "dialog"} for call in fake.calls))

    def test_item_collection_uses_quest_referenced_monster_and_writes_item_target(self) -> None:
        item_quest = replace(
            QUEST_2132,
            quest_id=9001,
            name="收集树枝",
            objectives=(Objective("item", 4000003, 3),),
            referenced_mobs=(130100,),
            referenced_maps=(101020000,),
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=9001, progress="", hunt_progress="")
            supervisor = self.make_supervisor(root, fake, item_quest)
            message = supervisor.process(quest_supervisor.QuestRequest("collect-item", "玩家", "收集树枝"))
            quest_conf = (root / "bot/quest.conf").read_text(encoding="utf-8")
        self.assertIn("树枝 0/3", message)
        self.assertIn("mob_ids=130100", quest_conf)
        self.assertIn("item_targets=4000003:3", quest_conf)

    def test_item_collection_stops_on_actual_inventory_and_checks_release_before_delivery(self) -> None:
        quest = replace(
            QUEST_2132,
            objectives=(Objective("item", 4000003, 3),),
            referenced_mobs=(130100,),
            referenced_maps=(101020000,),
        )
        for valid in (True, False):
            with self.subTest(valid=valid), tempfile.TemporaryDirectory() as temporary:
                fake = FakeCli(progress="", hunt_progress="")
                supervisor = self.make_supervisor(Path(temporary), fake, quest)

                def runner(args, timeout):
                    reply = fake(args, timeout)
                    if args == ["inspect", "inventory"] and fake.script is not None:
                        reply["data"].update(native_values_valid=valid, items=[{"item_id": 4000003, "quantity": 3}])
                    return reply

                supervisor.runner = runner
                result = supervisor.process(quest_supervisor.QuestRequest("collect", "web", "2132"))
                self.assertEqual(result.status, "success" if valid else "unknown")
                self.assertEqual(1, sum(args[:3] == ["script", "start", QUEST_HUNT_SCRIPT] for args in fake.calls))
                self.assertTrue(fake.script["control_released"])
                self.assertEqual(any(args[0] == "talk" for args in fake.calls), valid)

    def test_item_collection_with_multiple_text_references_stops_before_control(self) -> None:
        item_quest = replace(
            QUEST_2132,
            quest_id=9003,
            name="来源不唯一",
            objectives=(Objective("item", 4000003, 3),),
            referenced_mobs=(130100, 210100),
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=9003, progress="")
            supervisor = self.make_supervisor(root, fake, item_quest)
            message = supervisor.process(quest_supervisor.QuestRequest("ambiguous-source", "玩家", "9003"))
        self.assertIn("无法从原版客户端资料唯一确认", message)
        self.assertFalse(any(call[:2] == ["script", "status"] for call in fake.calls))

    def test_nonpositive_completion_item_requires_absence_without_auto_discard(self) -> None:
        item_quest = replace(
            QUEST_2132,
            quest_id=9004,
            name="不得持有任务物品",
            objectives=(Objective("item", 4000003, 0),),
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=9004, progress="")

            def owned_item(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments == ["inspect", "inventory"]:
                    fake.calls.append(arguments)
                    return response("inspect", {"native_values_valid": True, "items": [{"item_id": 4000003, "quantity": 1}], "equipped": []})
                return fake(arguments, timeout)

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                owned_item,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(item_quest),
                catalog=FakeStaticCatalog(),
            )
            message = supervisor.process(quest_supervisor.QuestRequest("item-absent", "玩家", "9004"))
        self.assertIn("自动丢弃不支持", message)
        self.assertFalse(any(call[:2] == ["script", "status"] for call in fake.calls))

    def test_concrete_unsupported_completion_condition_stops_without_control(self) -> None:
        unsupported = replace(QUEST_2132, quest_id=9002, completion_unsupported=("petTameness",))
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_id=9002)
            supervisor = self.make_supervisor(root, fake, unsupported)
            message = supervisor.process(quest_supervisor.QuestRequest("unsupported-step", "玩家", "9002"))
        self.assertIn("完成条件暂不支持：petTameness", message)
        self.assertFalse(any(call[:2] == ["script", "cancel"] for call in fake.calls))

    def test_partial_hunt_reports_observed_progress_and_releases(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(map_id=101010000, progress="003", hunt_progress="006")
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("partial-1", "玩家", "2132"))
        self.assertEqual("2132 新手法师的第一次修炼：进行中；绿水灵 6/8，狩猎已停下。", message)
        hunt_call = next(call for call in fake.calls if call[:3] == ["script", "start", QUEST_HUNT_SCRIPT])
        self.assertNotIn("--package-root", hunt_call)
        self.assertFalse(any(call[:3] == ["script", "run", TRAVEL_SCRIPT] for call in fake.calls))

    def test_hunt_status_failure_targets_session_before_releasing_lease(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                map_id=101010000,
                progress="003",
                hunt_progress="003",
                status_failure_after_start=True,
            )
            supervisor = self.make_supervisor(root, fake)
            request = quest_supervisor.QuestRequest("status-failure-1", "玩家", "2132")
            message = supervisor.process(request)
            fence = json.loads(supervisor._fence_path(request).read_text(encoding="utf-8"))
            lease_exists = supervisor.control_lease_path.exists()
        self.assertIn("status timeout", message)
        self.assertIn(["script", "cancel", "--session", "c" * 32], fake.calls)
        self.assertEqual("unknown", fence["status"])
        self.assertFalse(lease_exists)

    def test_unconfirmed_hunt_cancel_retains_workflow_lease(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                map_id=101010000,
                progress="003",
                hunt_progress="003",
                status_failure_after_start=True,
                release_on_cancel=False,
            )
            supervisor = self.make_supervisor(root, fake)
            request = quest_supervisor.QuestRequest("status-failure-2", "玩家", "2132")
            try:
                message = supervisor.process(request)
                lease = json.loads(supervisor.control_lease_path.read_text(encoding="utf-8"))
            finally:
                supervisor.control_lease_path.unlink(missing_ok=True)
                supervisor.close()
        self.assertIn("保留控制租约", message)
        self.assertEqual(request.request_id, lease["request_id"])
        self.assertIn(["script", "cancel", "--session", "c" * 32], fake.calls)

    def test_hunt_start_timeout_cancels_dispatched_session(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(map_id=101010000, progress="003", hunt_start_timeout=True)
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("start-timeout-1", "玩家", "2132"))
            lease_exists = supervisor.control_lease_path.exists()
            stop_exists = (root / "bot/quest.stop").exists()
        self.assertIn("start timeout", message)
        self.assertIn(["script", "cancel", "--session", "c" * 32], fake.calls)
        self.assertFalse(lease_exists)
        self.assertFalse(stop_exists)

    def test_hunt_start_timeout_keeps_stop_marker_when_cancel_is_unknown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                map_id=101010000,
                progress="003",
                hunt_start_timeout=True,
                release_on_cancel=False,
            )
            supervisor = self.make_supervisor(root, fake)
            try:
                message = supervisor.process(quest_supervisor.QuestRequest("start-timeout-2", "玩家", "2132"))
                lease_exists = supervisor.control_lease_path.exists()
                stop_exists = (root / "bot/quest.stop").exists()
            finally:
                supervisor.control_lease_path.unlink(missing_ok=True)
                supervisor.close()
        self.assertIn("保留控制租约", message)
        self.assertTrue(lease_exists)
        self.assertTrue(stop_exists)

    def test_safe_spot_timeout_cancels_dispatched_session(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                map_id=101010000,
                progress="003",
                hunt_failure="low_supply_mp",
                safe_run_timeout=True,
            )
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("safe-timeout-1", "玩家", "2132"))
            lease_exists = supervisor.control_lease_path.exists()
        self.assertIn("safe spot timeout", message)
        self.assertIn(["script", "cancel", "--session", "d" * 32], fake.calls)
        self.assertFalse(lease_exists)

    def test_handoff_cancels_agent_manager_before_its_executors_and_checks_release(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            supervisor = self.make_supervisor(Path(temporary), FakeCli())
            manager = {"id": "manager", "status": "running", "control_released": False,
                       "module_root": r"Z:\opt\beidou-pilot\bot", "modules": [{"name": "lib.agent.manager"}]}
            worker = {**manager, "id": "worker", "modules": [{"name": "lib.movement.executor"}]}
            before = {"script": worker, "scripts": [worker, manager], "held_keys": ["left"]}
            ends = [{**script, "status": "cancelled", "control_released": True} for script in (manager, worker)]
            after = {"script": ends[-1], "scripts": ends, "held_keys": []}
            request = quest_supervisor.QuestRequest("agent-handoff", "玩家", "2132")
            with (
                patch.object(supervisor, "_script_status", side_effect=[before, after]),
                patch.object(supervisor, "_write_fence"),
                patch.object(supervisor, "_call", side_effect=[
                    {"ok": True, "data": {"script": script}} for script in ends
                ]) as call,
            ):
                supervisor._ensure_lua_released(request, "handoff")
            self.assertEqual(["manager", "worker"], [invocation.args[0][-1] for invocation in call.call_args_list])

    def test_handoff_refuses_unrelated_ambiguous_or_orphaned_occupants_before_any_cancel(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli(running_script=True)
            supervisor = self.make_supervisor(Path(temporary), fake)
            manager = fake.script
            worker = {**manager, "id": "worker", "modules": [{"name": "lib.movement.executor"}]}
            probe = {**manager, "id": "probe", "module_root": "/work/scripts/probe"}
            quest = {**manager, "id": "another", "modules": [{"name": "lib.quest.combat"}]}
            for scripts in ([probe], [manager, worker, probe], [manager, dict(manager, id="second")], [worker], [quest]):
                with self.subTest(scripts=scripts), patch.object(
                    supervisor, "_script_status", return_value={"scripts": scripts, "held_keys": []}
                ), self.assertRaises(quest_supervisor.SupervisorError):
                    supervisor._ensure_lua_released(quest_supervisor.QuestRequest("busy", "玩家", "2132"), "handoff")
            self.assertFalse(fake.calls)

    def test_released_rejects_terminal_session_without_release_confirmation(self) -> None:
        report = {
            "script": {"id": "x", "status": "completed", "control_released": True},
            "scripts": [
                {"id": "x", "status": "completed", "control_released": True},
                {"id": "y", "status": "failed", "control_released": False},
            ],
            "held_keys": [],
        }
        self.assertFalse(quest_supervisor.QuestSupervisor._released(report))
        report["scripts"][1] = {"id": "y", "status": "rejected", "control_released": True}
        self.assertTrue(quest_supervisor.QuestSupervisor._released(report))

    def test_foreign_cancellation_receipt_retains_control_and_blocks_dispatch(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            fake = FakeCli(running_script=True)
            supervisor = self.make_supervisor(Path(temporary), fake)

            def runner(args, timeout):
                reply = fake(args, timeout)
                if args[:2] == ["script", "cancel"]:
                    reply["data"]["script"]["id"] = "another-session"
                return reply

            supervisor.runner = runner
            result = supervisor.process(quest_supervisor.QuestRequest("late-receipt", "web", "2132"))
            self.assertEqual(result.status, "unknown")
            self.assertTrue(supervisor.control_lease_path.exists())
            self.assertFalse(any(args[:2] in (["script", "start"], ["script", "run"]) for args in fake.calls))

    def test_low_supply_runs_safe_spot_and_reports_confirmation(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(map_id=101010000, progress="003", hunt_failure="low_supply_mp")
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("supply-1", "玩家", "2132"))
        self.assertIn("low_supply_mp", message)
        self.assertIn("安全停点已确认", message)
        self.assertTrue(any(call[:3] == ["script", "run", SAFE_SPOT_SCRIPT] for call in fake.calls))

    def test_chat_slot_replies_without_taking_control_for_named_quests(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(progress="002")
            supervisor = self.make_supervisor(root, fake)
            for index, selector in enumerate(("2132", "新手法师的第一次修炼"), 1):
                slot = supervisor.root / f"slot{index}"
                slot.with_suffix(".request").write_text(request_text(f"chat-{index}", "玩家丙", selector), encoding="utf-8")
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
            self.assertEqual(0, supervisor.poll_once())
            self.assertFalse((quest_root / "slot1.request").exists())
            self.assertFalse((quest_root / "slot1.processing").exists())
            self.assertIn("sender=玩家丙", reply)
            self.assertIn("进行中；绿水灵 2/8", reply)
            self.assertEqual([["inspect", "quests"], ["inspect", "inventory"], ["inspect", "character"]], fake.calls)

    def test_verified_interaction_extension_is_bounded_and_state_confirmed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                quest_state="not_in_client_records",
                progress=None,
                map_id=101000003,
                dialog_open_after_advance=True,
            )
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("accept-1", "玩家", "2132"))
        self.assertIn("已完成", message)
        self.assertEqual(2, fake.calls.count(["talk", "1032001"]))
        self.assertIn(["dialog", "select", "新手法师的第一次修炼"], fake.calls)
        self.assertIn(["dialog", "select", "新手法师的第一次修炼 (可完成)"], fake.calls)
        self.assertIn(["dialog", "advance", "--accept", "--seconds", "10"], fake.calls)
        self.assertEqual(2, fake.calls.count(["dialog", "end"]))
        self.assertEqual(
            2,
            sum(call[:3] == ["script", "run", MOVEMENT_PROBE_SCRIPT] for call in fake.calls),
        )
        approach_calls = [call for call in fake.calls if call[:3] == ["script", "run", QUEST_APPROACH_SCRIPT]]
        self.assertEqual(2, len(approach_calls))
        for call in approach_calls:
            self.assertIn(["--budget-ms", "500"], [call[index : index + 2] for index in range(len(call) - 1)])

    def test_approach_opening_target_page_does_not_send_another_talk(self) -> None:
        for npc in (1032001, 999):
            with self.subTest(npc=npc), tempfile.TemporaryDirectory() as temporary:
                fake = FakeCli(progress="008")
                supervisor = self.make_supervisor(Path(temporary), fake)

                def runner(args, timeout):
                    reply = fake(args, timeout)
                    if args[:3] == ["script", "run", QUEST_APPROACH_SCRIPT]:
                        reply["data"]["script"]["return_reason"] = "target_dialog_opened"
                        fake.dialog_open = True
                        fake.dialog_choices = ["新手法师的第一次修炼 (可完成)"]
                    elif args == ["dialog", "read"] and fake.dialog_open:
                        reply["data"].update(npc_id=npc, focused_talk_dialog_open=True,
                                             registered_talk_dialog_open=True, registered_talk_count=1)
                    return reply

                supervisor.runner = runner
                result = supervisor.process(quest_supervisor.QuestRequest("approach-open", "web", "2132"))
                self.assertEqual(result.status, "success" if npc == 1032001 else "unknown")
                self.assertFalse(any(args[0] == "talk" for args in fake.calls))
                self.assertEqual(any(args[:2] == ["dialog", "select"] for args in fake.calls), npc == 1032001)

    def test_direct_accept_prompt_selects_verified_confirmation_before_hunt(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                quest_state="not_in_client_records",
                progress=None,
                map_id=101000003,
                direct_accept_prompt=True,
            )
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("accept-direct-1", "玩家", "2132"))
        selects = [call for call in fake.calls if call[:2] == ["dialog", "select"]]
        self.assertIn("已完成", message)
        self.assertEqual(["dialog", "select", "我们开始修炼吧。"], selects[0])

    def test_accept_dialog_advances_narration_before_exact_say_choice(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(
                quest_state="not_in_client_records",
                progress=None,
                map_id=101000003,
                accept_narration=True,
            )
            supervisor = self.make_supervisor(root, fake)
            message = supervisor.process(quest_supervisor.QuestRequest("accept-narration", "玩家", "2132"))
        self.assertIn("已完成", message)
        narration = ["dialog", "advance", "--seconds", "10"]
        confirmation = ["dialog", "select", "我们开始修炼吧。"]
        self.assertLess(fake.calls.index(narration), fake.calls.index(confirmation))

    def test_interaction_stops_when_closed_dialog_cannot_be_observed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(progress="008", map_id=101000003, dialog_closed_observable=False)
            supervisor = self.make_supervisor(root, fake)
            request = quest_supervisor.QuestRequest("close-unknown-1", "玩家", "2132")
            message = supervisor.process(request)
            fence = json.loads(supervisor._fence_path(request).read_text(encoding="utf-8"))
        self.assertIn("NPC 窗口关闭无法确认", message)
        self.assertEqual("unknown", fence["status"])
        self.assertFalse(any(call[:3] == ["script", "run", MOVEMENT_PROBE_SCRIPT] for call in fake.calls))

    def test_confirmed_accept_state_is_not_resampled_into_reaccept(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None, map_id=101000003)
            inspections = 0

            def fluctuating(arguments: list[str], timeout: float) -> dict[str, object]:
                nonlocal inspections
                result = fake(arguments, timeout)
                if arguments == ["inspect", "quests", "2132"]:
                    inspections += 1
                    if inspections == 1 or inspections == 4:
                        result["data"] = {
                            "quests": [{"quest_id": 2132, "state": "not_in_client_records", "progress": None}],
                            "unavailable": [],
                        }
                return result

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                fluctuating,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            message = supervisor.process(quest_supervisor.QuestRequest("accept-fluctuate", "玩家", "2132"))
        self.assertIn("狩猎前的任务状态无法确认", message)
        self.assertEqual(1, fake.calls.count(["talk", "1032001"]))

    def test_state_is_reobserved_after_acquiring_workflow_control(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="started", progress="003", map_id=101000003)
            inspections = 0

            def changed_before_lease(arguments: list[str], timeout: float) -> dict[str, object]:
                nonlocal inspections
                result = fake(arguments, timeout)
                if arguments == ["inspect", "quests", "2132"]:
                    inspections += 1
                    if inspections == 1:
                        result["data"] = {
                            "quests": [{"quest_id": 2132, "state": "not_in_client_records", "progress": None}],
                            "unavailable": [],
                        }
                return result

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                changed_before_lease,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            message = supervisor.process(quest_supervisor.QuestRequest("lease-reobserve", "玩家", "2132"))
        self.assertIn("已完成", message)
        self.assertNotIn(["dialog", "select", "新手法师的第一次修炼"], fake.calls)

    def test_initial_dialog_without_exact_task_evidence_does_not_advance(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None, map_id=101000003)

            def empty_initial_choices(arguments: list[str], timeout: float) -> dict[str, object]:
                result = fake(arguments, timeout)
                if arguments == ["dialog", "read"] and fake.dialog_open:
                    result["data"]["choices"] = []
                return result

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                empty_initial_choices,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            message = supervisor.process(quest_supervisor.QuestRequest("empty-initial", "玩家", "2132"))
        self.assertIn("没有任务特异性证据", message)
        self.assertFalse(any(call[:2] == ["dialog", "advance"] for call in fake.calls))

    def test_unconfirmed_interaction_is_fenced_and_not_replayed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(quest_state="not_in_client_records", progress=None, map_id=101000003)

            def fail_advance(arguments: list[str], timeout: float) -> dict[str, object]:
                if arguments[:2] == ["dialog", "advance"]:
                    fake.calls.append(arguments)
                    return {"ok": False, "error": {"code": "dialog_unchanged", "message": "unchanged"}}
                return fake(arguments, timeout)

            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                fail_advance,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            request = quest_supervisor.QuestRequest("interact-unknown", "玩家", "2132")
            first = supervisor.process(request)
            calls = len(fake.calls)
            second = supervisor.process(request)
            fence = json.loads(next((root / "bot/quest/fences").glob("*.json")).read_text(encoding="utf-8"))
        self.assertIn("结果未知", first)
        self.assertIn("未重放", second)
        self.assertEqual(calls, len(fake.calls))
        self.assertEqual("unknown", fence["status"])

    def test_stale_or_cross_run_request_never_touches_client(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli()
            supervisor = self.make_supervisor(root, fake)
            expired_request = quest_supervisor.QuestRequest(
                "expired-1",
                "玩家",
                "2132",
                int(time.time() * 1000) - quest_supervisor.MAX_REQUEST_AGE_MS - 1,
                "test-run",
            )
            cross_run_request = quest_supervisor.QuestRequest(
                "old-run-1", "玩家", "2132", int(time.time() * 1000), "old-run"
            )
            supervisor._write_fence(expired_request, "completed", step="reply", message="不得重放")
            supervisor._write_fence(cross_run_request, "completed", step="reply", message="不得重放")
            expired = supervisor.process(expired_request)
            cross_run = supervisor.process(cross_run_request)
        self.assertIn("已过期", expired)
        self.assertIn("旧客户端会话", cross_run)
        self.assertEqual([], fake.calls)

    def test_workflow_lease_blocks_other_controller_and_is_removed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            supervisor = self.make_supervisor(root, FakeCli())
            request = quest_supervisor.QuestRequest("lease-1", "玩家", "2132", character_id=7)
            previous_character = os.environ.get(control_lease.CHARACTER_ENV)
            with supervisor._workflow_control(request):
                lease = json.loads(supervisor.control_lease_path.read_text(encoding="utf-8"))
                self.assertEqual(os.environ[control_lease.TOKEN_ENV], lease["token"])
                self.assertEqual(os.environ[control_lease.CHARACTER_ENV], "7")
                with patch.dict(os.environ, {control_lease.TOKEN_ENV: "other-token"}):
                    with self.assertRaises(ClientError):
                        control_lease.require_control_lease_owner(supervisor.control_lease_path)
            self.assertFalse(supervisor.control_lease_path.exists())

            self.assertEqual(os.environ.get(control_lease.CHARACTER_ENV), previous_character)

    def test_next_workflow_recovers_retained_lease_with_original_token(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = FakeCli(running_script=True, release_on_cancel=False, map_id=101010000, hunt_progress="008")
            unlocked_cancels = 0

            def lock_checking_runner(arguments: list[str], timeout: float) -> dict[str, object]:
                nonlocal unlocked_cancels
                if arguments[:2] == ["script", "cancel"]:
                    with (
                        (root / "state/maple-input.lock").open("a+", encoding="utf-8") as input_lock,
                        (root / "runtime/bridge/control.lock").open("a+", encoding="utf-8") as bridge_lock,
                    ):
                        fcntl.flock(input_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                        fcntl.flock(bridge_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                        unlocked_cancels += 1
                return fake(arguments, timeout)

            self.write_bot_config(root)
            fake.root = root
            supervisor = quest_supervisor.QuestSupervisor(
                root,
                lock_checking_runner,
                root / "bot/quest",
                lambda _: None,
                quest_catalog=FakeQuestCatalog(QUEST_2132),
                catalog=FakeStaticCatalog(),
            )
            first = supervisor.process(quest_supervisor.QuestRequest("recover-1", "玩家", "2132"))
            self.assertTrue(supervisor.control_lease_path.exists())
            fake.release_on_cancel = True
            second = supervisor.process(quest_supervisor.QuestRequest("recover-2", "玩家", "2132"))
            lease_exists = supervisor.control_lease_path.exists()
        self.assertIn("保留控制租约", first)
        self.assertIn("已完成", second)
        self.assertGreaterEqual(fake.calls.count(["script", "cancel", "--session", "a" * 32]), 2)
        self.assertGreaterEqual(unlocked_cancels, 2)
        self.assertFalse(lease_exists)

    def test_second_supervisor_cannot_recover_active_processing(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            first = self.make_supervisor(root, FakeCli())
            first.control_lease_path.write_text('{"token":"active"}\n', encoding="utf-8")
            try:
                with self.assertRaises(quest_supervisor.SupervisorError):
                    self.make_supervisor(root, FakeCli())
                self.assertTrue(first.control_lease_path.exists())
            finally:
                first.control_lease_path.unlink(missing_ok=True)
                first.close()

    def test_unique_supervisor_clears_confirmed_released_workflow_lease(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lease = root / "state/maple-input.lease"
            lease.parent.mkdir(parents=True)
            lease.write_text(
                '{"token":"stale","owner":"quest","run_id":"test-run","request_id":"old",'
                '"pid":1,"created_ms":1}\n', encoding="utf-8"
            )
            supervisor = self.make_supervisor(root, FakeCli())
            try:
                self.assertFalse(lease.exists())
            finally:
                supervisor.close()

    def test_ownerless_lease_is_preserved_and_blocks_new_quest_workflow(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lease = root / "state/maple-input.lease"
            lease.parent.mkdir(parents=True)
            lease.write_text('{"token":"ownerless","run_id":"test-run"}\n', encoding="utf-8")
            supervisor = self.make_supervisor(root, FakeCli())
            try:
                self.assertTrue(lease.exists())
                with self.assertRaisesRegex(quest_supervisor.SupervisorError, "缺少完整 quest 身份"):
                    with supervisor._workflow_control(quest_supervisor.QuestRequest("ownerless", "玩家", "2132")):
                        self.fail("ownerless lease must remain uncertain")
                self.assertTrue(lease.exists())
            finally:
                lease.unlink(missing_ok=True)
                supervisor.close()

    def test_quest_supervisor_never_recovers_supply_owned_lease(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lease = root / "state/maple-input.lease"
            lease.parent.mkdir(parents=True)
            lease.write_text('{"token":"supply","owner":"supply","run_id":"test-run"}\n', encoding="utf-8")
            supervisor = self.make_supervisor(root, FakeCli())
            try:
                self.assertTrue(lease.exists())
                with self.assertRaisesRegex(quest_supervisor.SupervisorError, "其他编排器"):
                    with supervisor._workflow_control(quest_supervisor.QuestRequest("foreign-supply", "玩家", "2132")):
                        self.fail("quest must not recover or replace a supply-owned lease")
                self.assertTrue(lease.exists())
            finally:
                lease.unlink(missing_ok=True)
                supervisor.close()

    def test_unique_supervisor_keeps_crashed_lease_while_script_is_active(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lease = root / "state/maple-input.lease"
            lease.parent.mkdir(parents=True)
            lease.write_text('{"token":"stale","run_id":"test-run"}\n', encoding="utf-8")
            supervisor = self.make_supervisor(root, FakeCli(running_script=True))
            try:
                self.assertTrue(lease.exists())
            finally:
                lease.unlink(missing_ok=True)
                supervisor.close()

    def test_unique_supervisor_recovers_unconfirmed_terminal_session_before_new_workflow(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            lease = root / "state/maple-input.lease"
            lease.parent.mkdir(parents=True)
            lease.write_text(
                '{"token":"stale","owner":"quest","run_id":"test-run","request_id":"old",'
                '"pid":1,"created_ms":1}\n', encoding="utf-8"
            )
            fake = FakeCli()
            fake.script = {
                "id": "terminal", "status": "failed", "control_released": False,
                "module_root": r"Z:\opt\beidou-pilot\bot", "modules": [{"name": "lib.quest.combat"}],
            }
            supervisor = self.make_supervisor(root, fake)
            try:
                self.assertTrue(lease.exists())
                with supervisor._workflow_control(quest_supervisor.QuestRequest("terminal-recovery", "玩家", "2132")):
                    self.assertTrue(lease.exists())
                self.assertFalse(lease.exists())
            finally:
                lease.unlink(missing_ok=True)
                supervisor.close()
        self.assertIn(["script", "cancel", "--session", "terminal"], fake.calls)

    def test_interrupted_completed_fence_replays_completed_reply(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            supervisor = self.make_supervisor(root, FakeCli())
            request = quest_supervisor.QuestRequest("completed-1", "玩家", "2132")
            supervisor._write_fence(request, "completed", step="reply", message="已完成。")
            processing = supervisor.root / "slot1.processing"
            processing.write_text(
                request_text(
                    request.request_id,
                    request.sender,
                    request.selector,
                    created_ms=request.created_ms,
                    run_id=request.run_id,
                ),
                encoding="utf-8",
            )
            supervisor._recover_interrupted(1, processing)
            reply = (supervisor.root / "slot1.reply").read_text(encoding="utf-8")
            fence = json.loads(supervisor._fence_path(request).read_text(encoding="utf-8"))
        self.assertIn("已完成。", reply)
        self.assertEqual("completed", fence["status"])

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
