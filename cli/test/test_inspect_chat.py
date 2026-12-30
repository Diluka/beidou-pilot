"""从 CLI 到原生观察消费层；替身仅提供临时桥、领域响应和名称表。"""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import call, patch

from beidou_pilot.catalog import Catalog
from beidou_pilot.cli import main
from beidou_pilot.errors import ClientError
from beidou_pilot.observations import NativeObserver
from .test_bridge import BridgeFiles


class ChatInspection(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.files = BridgeFiles(self.root)
        self.enterContext(patch.dict(os.environ, self.files.environment))
        self.files.state["character"].update(name="测试弓手", hp=81, mp=None, physics={"debug": "private"})
        self.files.publish()
        self.reports = {
            "character": {
                "character_id": 4,
                "mesos": 1256,
                "mesos_checksum_valid": True,
                "skills_complete": True,
                "unavailable": ["movement"],
                "skills": {
                    "12": {"level": 0, "name": None},
                    "3001004": {
                        "level": 6,
                        "name": "断魂箭",
                        "master_level": 20,
                        "resource": {"mpCon": 7, "damage": 155, "lt": {"x": -150}, "path": "private"},
                    },
                    "1000": {"level": 1, "master_level": None},
                },
            },
            "inventory": {
                "capacities": {str(i): 24 for i in range(1, 6)},
                "checksums_valid": True,
                "unavailable": [],
                "equipped": [
                    {
                        "inventory_type": 1,
                        "item_id": 1452000,
                        "slot": -11,
                        "quantity": 1,
                        "equipment": {
                            "weapon_attack": 25,
                            "remaining_upgrade_slots": 0,
                            "strength": 0,
                            "object_ref": "private",
                            "instance_fingerprint": "private",
                        },
                    }
                ],
                "items": [
                    {
                        "inventory_type": 1,
                        "item_id": 1452000,
                        "slot": 1,
                        "quantity": 1,
                        "equipment": {"weapon_attack": 20, "upgrade_count": 0, "object_ref": "private"},
                    },
                    {"inventory_type": 2, "item_id": 2000003, "slot": 2, "quantity": 10, "drop_ref": "private"},
                    {"inventory_type": 2, "item_id": 2000000, "slot": 3, "quantity": 4},
                ],
            },
        }
        self.requests = []
        self.response = {}
        self.enterContext(patch.object(NativeObserver, "_read", side_effect=self.respond))
        self.names = self.enterContext(
            patch.object(
                Catalog, "item_name", side_effect={1452000: "战斗弓", 2000003: "蓝色药水", 2000000: "红色药水"}.get
            )
        )
        self.control = self.enterContext(patch("beidou_pilot.cli.control"))

    def respond(self, domain, timeout):
        self.requests.append(domain)
        report = self.reports[domain]
        if isinstance(report, ClientError):
            raise report
        return {**self.files.state, **self.response, "data": report}, time.monotonic()

    def inspect(self, *arguments, code=0):
        with redirect_stdout(io.StringIO()) as output:
            status = main(["--json", "--root", str(self.root), "inspect", *arguments])
        self.assertEqual(status, code, output.getvalue())
        self.control.assert_not_called()
        self.assertFalse((self.files.directory / "command.txt").exists())
        self.assertNotIn("private", output.getvalue())
        return json.loads(output.getvalue())["data" if code == 0 else "error"]

    def test_combined_projection_keeps_instances_separate_and_reads_each_domain_once(self):
        data = self.inspect("chat", "--sections", "stats", "skills", "equipment", "inventory", "--debug")
        self.assertEqual(self.requests, ["character", "inventory"])
        self.assertEqual((data["character_id"], data["name"]), (4, "测试弓手"))
        self.assertEqual(
            data["stats"],
            {
                "level": 10,
                "job": 100,
                "hp": 81,
                "max_hp": 100,
                "mp": None,
                "max_mp": 20,
                "strength": 20,
                "dexterity": 10,
                "intelligence": 4,
                "luck": 4,
                "ability_points": 0,
                "skill_points": 0,
                "experience": 123,
                "mesos": 1256,
            },
        )
        self.assertEqual(
            data["skills"],
            {
                "complete": True,
                "items": [
                    {
                        "id": 3001004,
                        "level": 6,
                        "name": "断魂箭",
                        "master_level": 20,
                        "resource": {"mpCon": 7, "damage": 155},
                    },
                    {"id": 1000, "level": 1, "name": None, "master_level": None},
                ],
            },
        )
        self.assertEqual(
            data["equipment"],
            {
                "complete": True,
                "items": [
                    {
                        "id": 1452000,
                        "slot": -11,
                        "name": "战斗弓",
                        "part": "武器",
                        "attributes": {"weapon_attack": 25, "remaining_upgrade_slots": 0},
                    }
                ],
            },
        )
        bag = data["inventory"]
        self.assertTrue(bag["complete"])
        self.assertEqual(bag["capacities"]["2"], 24)
        self.assertEqual(bag["items"][0]["attributes"], {"weapon_attack": 20, "upgrade_count": 0})
        self.assertEqual(
            bag["items"][1], {"id": 2000003, "slot": 2, "inventory_type": 2, "name": "蓝色药水", "quantity": 10}
        )
        self.assertEqual(bag["items"][2]["name"], "红色药水")
        self.assertEqual(self.names.call_args_list, [call(1452000), call(2000003), call(2000000)])

    def test_equipment_only_ignores_bag_and_preserves_unknown_names(self):
        self.names.side_effect = ClientError("metadata_unreadable", "private")
        data = self.inspect("chat", "--sections", "equipment")
        self.assertEqual(set(data), {"character_id", "name", "equipment"})
        self.assertEqual(self.requests, ["inventory"])
        self.names.assert_called_once_with(1452000)
        self.assertIsNone(data["equipment"]["items"][0]["name"])

    def test_incomplete_and_unavailable_are_not_confirmed_empty(self):
        self.reports["character"].update(mesos_checksum_valid=False, skills={}, skills_complete=False)
        self.reports["inventory"] = ClientError("native_observation_timeout", "private")
        data = self.inspect("chat", "--sections", "skills", "stats", "inventory")
        self.assertEqual(data["skills"], {"complete": False, "items": []})
        self.assertIsNone(data["stats"]["mesos"])
        self.assertIsNone(data["inventory"])
        self.names.assert_not_called()

    def test_empty_inventory_differs_from_native_reset_with_stale_capacities(self):
        self.reports["inventory"].update(items=[], equipped=[])
        empty = self.inspect("chat", "--sections", "inventory", "equipment")
        self.assertEqual(empty["equipment"], {"complete": True, "items": []})
        self.assertEqual(empty["inventory"]["items"], [])
        self.assertTrue(empty["inventory"]["complete"])
        self.reports["inventory"]["unavailable"] = ["The current character changed during inventory observation."]
        reset = self.inspect("chat", "--sections", "inventory", "equipment")
        self.assertIsNone(reset["equipment"])
        self.assertIsNone(reset["inventory"])
        self.names.assert_not_called()

    def test_partial_inventory_survives_character_read_failure(self):
        self.reports["character"] = ClientError("observation_unavailable", "private")
        self.reports["inventory"].update(unavailable=["private"])
        data = self.inspect("chat", "--sections", "skills", "stats", "inventory")
        self.assertEqual(data["stats"]["hp"], 81)
        self.assertIsNone(data["stats"]["mesos"])
        self.assertIsNone(data["skills"])
        self.assertFalse(data["inventory"]["complete"])
        self.assertEqual(len(data["inventory"]["items"]), 3)

    def test_rejects_changed_workbench_character_or_sample(self):
        self.reports["character"]["character_id"] = 9
        self.assertEqual(self.inspect("chat", "--sections", "stats", code=2)["code"], "chat_character_changed")
        self.assertEqual(self.requests, ["character"])
        for change in ({"instance_id": "replacement"}, {"scene_generation": 2}):
            self.response = change
            self.assertEqual(self.inspect("chat", "--sections", "inventory", code=2)["code"], "chat_character_changed")
        self.files.state["character"]["id"] = 5
        self.files.publish()
        self.assertEqual(self.inspect("chat", "--sections", "stats", code=2)["code"], "character_changed")
        self.names.assert_not_called()

    def test_catches_name_change_during_inventory_request(self):
        def replace_name(domain, timeout):
            self.files.state["character"]["name"] = "另一个人"
            self.files.publish()
            return self.respond(domain, timeout)

        with patch.object(NativeObserver, "_read", side_effect=replace_name):
            self.assertEqual(self.inspect("chat", "--sections", "equipment", code=2)["code"], "chat_character_changed")
        self.names.assert_not_called()

    def test_only_named_sections_no_model_text_or_target_id(self):
        for args in (
            ("chat",),
            ("chat", "--sections"),
            ("chat", "--sections", "蓝药"),
            ("chat", "4", "--sections", "skills"),
            ("inventory", "--sections", "stats"),
        ):
            self.assertEqual(self.inspect(*args, code=2)["code"], "usage")
        self.assertEqual(self.requests, [])
