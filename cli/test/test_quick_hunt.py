"""全图狩猎的命令、身份和受理回执。"""

import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.backend import ClientError
from beidou_pilot.client_actions import execute
from beidou_pilot.bridge import BridgeClient


class QuickHuntTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.queue = Path(tmp.name) / "queue"
        (self.queue / "done").mkdir(parents=True)
        (self.queue / "rejected").mkdir()
        self.manager = {
            "id": "session",
            "status": "running",
            "module_root": "Z:\\opt\\beidou-pilot\\bot",
            "modules": [{"name": "lib.agent.manager"}],
        }
        self.state = {
            "scripts": [self.manager],
            "instance_id": "instance",
            "run_id": "run",
            "ready": True,
            "character": {"id": 7},
            "map_id": 100,
            "scene_generation": 4,
        }
        self.observed = dict(self.state, native_values_valid=True, map_checksum_valid=True)
        self.backend = SimpleNamespace(
            root=Path(tmp.name), name="beidou", instance="default", read=lambda _: self.observed,
            runtime=SimpleNamespace(character_id=7, run_id="run"),
        )
        self.events = []

    def submit(self, *, final=None, refusal=None, timeout=False, **options):
        def reply(_):
            self.fields = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
            path = self.queue / ("rejected" if refusal else "done") / self.fields["id"]
            path.write_text(f"rejected={refusal}\n" if refusal else "ok\n")

        with (
            patch("beidou_pilot.control.control", side_effect=AssertionError("不能争抢动作锁")),
            patch.object(BridgeClient, "snapshot", side_effect=[self.state, final or self.state]),
            patch("beidou_pilot.quick_hunt.bot_mailbox", return_value=self.queue),
            patch("beidou_pilot.quick_hunt.time") as clock,
        ):
            clock.time_ns.return_value = 123000000
            clock.monotonic.side_effect = [0, 18] if timeout else [0, 0, 0.1, 18]
            clock.sleep.side_effect = reply
            return execute(self.backend, {"action": "hunt", **options}, self.events.append)

    def test_default_command_returns_on_acceptance(self):
        self.manager["modules"].append({"name": "lib.agent.scheduler"})
        result = self.submit()
        self.assertEqual("accepted", result["status"])
        self.assertEqual(self.events, [{"requestId": result["request_id"]}])
        self.assertEqual("已受理全图狩猎，请查看实时状态。", result["message"])
        self.assertEqual(
            {
                "kind": "hunt",
                "id": result["request_id"],
                "source": "web",
                "created_ms": "123",
                "ttl": "300",
                "scene_generation": "4",
                "session_id": "session",
                "character_id": "7",
                "map_id": "100",
                "avoid_damage": "1",
            },
            self.fields,
        )

    def test_explicit_skill_without_defense(self):
        self.submit(skillId=4001344, avoidDamage=False)
        self.assertEqual("4001344", self.fields["skill_id"])
        self.assertNotIn("area_skill_id", self.fields)
        self.assertEqual("0", self.fields["avoid_damage"])

    def test_area_only_does_not_request_a_single_skill(self):
        self.submit(areaSkillId=1001005)
        self.assertEqual("1001005", self.fields["area_skill_id"])
        self.assertNotIn("skill_id", self.fields)

    def test_dual_skills_use_one_request(self):
        result = self.submit(skillId=1001004, areaSkillId=1001005)
        self.assertEqual(result["request_id"], self.fields["id"])
        self.assertEqual("1001004", self.fields["skill_id"])
        self.assertEqual("1001005", self.fields["area_skill_id"])
        self.assertEqual("1", self.fields["avoid_damage"])
        self.assertEqual([self.queue / "slot1.cmd"], list(self.queue.glob("*.cmd")))

    def test_selected_types_and_dual_skills_use_the_observed_map(self):
        ids = ",".join(str(2_147_483_647 - number) for number in range(32))
        self.submit(mobIds=ids, mapId=100, skillId=1001004, areaSkillId=1001005)
        self.assertEqual(ids, self.fields["mob_ids"])
        self.assertEqual("100", self.fields["map_id"])
        self.assertEqual("1001005", self.fields["area_skill_id"])

    def test_map_alone_binds_the_scene_without_filtering_monsters(self):
        self.submit(mapId=100)
        self.assertEqual((self.fields["map_id"], self.fields["scene_generation"]), ("100", "4"))
        self.assertNotIn("mob_ids", self.fields)

    def test_selection_map_must_match_before_and_during_submission(self):
        with self.assertRaises(ClientError) as error:
            self.submit(mapId=99)
        self.assertEqual("map_changed", error.exception.code)
        with self.assertRaises(ClientError) as error:
            self.submit(mobIds="100100,100101", mapId=99)
        self.assertEqual("map_changed", error.exception.code)
        with self.assertRaises(ClientError):
            self.submit(mobIds="100100", mapId=100, final={**self.state, "map_id": 101})
        self.assertFalse((self.queue / "slot1.cmd").exists())
        self.observed["map_id"] = self.state["map_id"] = 0
        self.submit(mobIds="100100,100101", mapId=0)
        self.assertEqual("0", self.fields["map_id"])
        self.assertEqual("100100,100101", self.fields["mob_ids"])

    def test_invalid_types_never_become_an_unrestricted_hunt(self):
        for ids in (
            "",
            ",",
            ",1",
            "1,",
            "1,,2",
            "1,1",
            "0",
            "01",
            "+1",
            "-1",
            "１",
            "1，2",
            "1.0",
            "1e2",
            "1, 2",
            "1\n",
            "1\nmap_id=2",
            "2147483648",
            "9" * 5000,
            ",".join(map(str, range(1, 34))),
        ):
            with self.subTest(ids=ids), self.assertRaises(ClientError) as error:
                self.submit(mobIds=ids, mapId=100)
            self.assertEqual("invalid_mob_ids", error.exception.code)
        self.assertFalse((self.queue / "slot1.cmd").exists())

    def test_area_option_is_exclusive_to_hunt(self):
        for command in (
            {"action": "combat", "mode": "area_single", "halfWidth": 200, "halfHeight": 120},
            {"action": "move", "kind": "platform", "target": "1", "avoidDamage": True},
        ):
            with self.subTest(command=command), self.assertRaises(ClientError):
                execute(self.backend, {**command, "areaSkillId": 1001005}, self.events.append)

    def test_invalid_options_do_not_publish(self):
        for option, values in [
            ("skillId", [0, 2147483648, 1.5, True, "1001004"]),
            ("areaSkillId", [0, -1, 2147483648, 1.5]),
            ("mapId", [-1, 2147483648, "abc"]),
            ("proximityRange", [100]),
        ]:
            for value in values:
                with self.subTest(option=option, value=value), self.assertRaises(ClientError):
                    self.submit(**{option: value}, **({"mobIds": "1"} if option == "mapId" else {}))
        self.assertFalse((self.queue / "slot1.cmd").exists())
        self.assertEqual(self.events, [])

    def test_identity_changes_do_not_publish(self):
        for change in [
            {"instance_id": "other"},
            {"run_id": "other"},
            {"character": {"id": 8}},
            {"map_id": 101},
            {"scene_generation": 5},
            {"ready": False},
            {"scripts": [dict(self.manager, id="other")]},
            {"scripts": [self.manager, self.manager]},
        ]:
            with self.subTest(change=change), self.assertRaises(ClientError):
                self.submit(final={**self.state, **change})
        self.observed["map_checksum_valid"] = False
        with self.assertRaisesRegex(ClientError, "地图"):
            self.submit()
        self.assertFalse((self.queue / "slot1.cmd").exists())

    def test_unidentified_script_is_ineligible(self):
        self.manager["modules"] = [{"name": "lib.world"}]
        with self.assertRaisesRegex(ClientError, "Agent 主控"):
            self.submit()
        self.assertFalse((self.queue / "slot1.cmd").exists())

    def test_rejection_preserves_reason(self):
        with self.assertRaisesRegex(ClientError, "尚未学习") as error:
            self.submit(skillId=4001344, refusal="skill_not_learned")
        self.assertEqual("skill_not_learned", error.exception.code)

    def test_wrong_skill_slot_rejected_by_manager(self):
        with self.assertRaisesRegex(ClientError, "技能类型") as error:
            self.submit(areaSkillId=2001005, refusal="skill_kind_mismatch")
        self.assertEqual("skill_kind_mismatch", error.exception.code)

    def test_handoff_between_samples_keeps_original_receiver_and_scene(self):
        previous = dict(self.manager, status="completed", control_released=True, reason="script_returned",
                        return_reason="agent_handoff", return_value={"done": True, "command_handoff": True,
                                                                     "character_id": 7})
        new = dict(self.manager, id="replacement")
        intervening = dict(previous, id="intervening")
        with self.assertRaises(ClientError) as error:
            self.submit(final=dict(self.state, scripts=[previous, intervening, new]))
        self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse((self.queue / "slot1.cmd").exists())
        result = self.submit(final=dict(self.state, scripts=[previous, new]))
        self.assertEqual(result["status"], "queued")
        fields = dict(line.split("=", 1) for line in (self.queue / "slot1.cmd").read_text().splitlines())
        self.assertEqual((fields["id"], fields["session_id"], fields["scene_generation"]),
                         (result["request_id"], "session", "4"))

    def test_completed_predecessor_needs_a_live_handoff_before_queueing(self):
        self.manager.update(status="completed", control_released=True, reason="script_returned",
                            return_reason="agent_handoff", return_value={"done": True, "command_handoff": True,
                                                                         "character_id": 7})
        with self.assertRaises(ClientError) as error:
            self.submit()
        self.assertEqual(error.exception.code, "input_busy")
        self.assertFalse(list(self.queue.glob("*.cmd")) or self.events)
        (self.backend.root / "bot").mkdir()
        (self.backend.root / "bot/agent-operation.request").write_text("session\n")
        self.assertEqual(self.submit()["status"], "queued")

    def test_timeout_is_not_acceptance(self):
        with self.assertRaisesRegex(ClientError, "不要重复提交") as error:
            self.submit(timeout=True)
        self.assertEqual("hunt_not_confirmed", error.exception.code)
