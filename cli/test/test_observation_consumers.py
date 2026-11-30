"""观察消费合同：原生有效性与客户端实例身份，不依赖 Linux 进程字段。"""

from pathlib import Path
import unittest
from unittest.mock import Mock, patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from beidou_pilot.items import read_inventory
from beidou_pilot.snapshot import collect, format_snapshot


class ObservationConsumerContract(unittest.TestCase):
    def test_native_values_are_usable_when_checksum_verification_is_unknown(self) -> None:
        backend = Mock(spec=Backend)
        inventory = {"items": [], "native_values_valid": True, "checksums_valid": None,
                     "unavailable": []}
        backend.read.return_value = inventory
        self.assertEqual(inventory, read_inventory(backend, 2))
        self.assertIsNone(inventory["checksums_valid"])

    def test_unavailable_native_values_stop_inventory_actions(self) -> None:
        backend = Mock(spec=Backend)
        backend.read.return_value = {"items": [], "native_values_valid": False,
                                     "checksums_valid": None, "unavailable": ["transition"]}
        with self.assertRaises(ClientError):
            read_inventory(backend, 2)


class SnapshotConsumerContract(unittest.TestCase):
    def setUp(self) -> None:
        self.backend = Mock(spec=Backend)
        self.backend.root = Path("/unused")
        character = {"id": 4, "name": "战士", "job": 100, "level": 12, "hp": 100, "max_hp": 100,
                     "mp": 20, "max_mp": 20, "ability_points": 0, "skill_points": 0, "experience": 50}
        self.domains = {
            "stage": {"stage": "IN_GAME", "running": True, "channel": 1},
            "observe": {"native_values_valid": True, "character": character, "map_id": 100,
                        "position": {"x": 0.5, "y": 0.0}, "instance_id": "native-1",
                        "client": {"container_id": "container", "run_id": "run"},
                        "observed_at": "2026-11-09T00:00:00+00:00"},
            "scene": {"map_id": 100, "player_facing": "Right", "npcs": [], "drops": [],
                      "monsters": [{"object_id": 10, "template_id": None, "name": None, "x": 200.5, "y": 0.0}]},
            "inventory": {"items": [{"inventory_type": 2, "slot": 1, "item_id": 2000000, "quantity": 2}],
                          "equipped": []},
            "quests": {"quests": {"1000": {"status": "started"}}},
            "character": {"mesos": 50, "skills": {"1001004": {"level": 1}}},
            "interaction": {"page": None},
        }
        self.backend.read.side_effect = lambda domain, *arguments: self.domains[domain]
        self.catalog = self.enterContext(patch("beidou_pilot.snapshot.Catalog")).return_value
        self.catalog.map_name.return_value = "训练场"
        self.catalog.item_name.return_value = "红色药水"

    def test_beidou_preserves_dialog_and_filters_only_known_invisible_entities(self) -> None:
        self.backend.name = "beidou"
        self.domains["dialog"] = {"camera_viewport": None, "dialog_open": True, "npc_id": 1000,
                                  "dialog_type": 1, "lines": ["欢迎"], "choices": [], "buttons": []}
        unknown = collect(self.backend)
        self.assertTrue(unknown["dialog"]["supported"])
        self.assertTrue(unknown["dialog"]["open"])
        self.assertIsNone(unknown["monsters"][0]["visible"])
        self.assertIn("欢迎", format_snapshot(unknown))
        self.domains["dialog"]["camera_viewport"] = {"left": 0, "right": 100, "top": -10, "bottom": 10}
        self.domains["scene"].update(monsters_complete=True, drops_complete=True)
        filtered = collect(self.backend)
        self.assertEqual([], filtered["monsters"])
        self.assertIs(filtered["monsters_complete"], False)
        self.assertIs(filtered["drops_complete"], True)
        full = collect(self.backend, all_entities=True)
        self.assertFalse(full["monsters"][0]["visible"])
        self.assertIs(full["monsters_complete"], True)
        self.assertIn("画外", format_snapshot(full))

    def test_snapshot_does_not_promote_unavailable_lists_to_known_empty(self) -> None:
        self.domains["dialog"] = None
        self.domains["scene"].update(monsters=None, monsters_complete=False, drops=None)
        report = collect(self.backend)
        self.assertIsNone(report["monsters"])
        self.assertIs(report["monsters_complete"], False)
        self.assertIsNone(report["drops"])
        self.assertIsNone(report["drops_complete"])
        self.domains["scene"].update(monsters=[], monsters_complete=True, drops=[], drops_complete=True)
        empty = collect(self.backend)
        for group in ("monsters", "drops"):
            self.assertEqual([], empty[group])
            self.assertIs(empty[f"{group}_complete"], True)

    def test_beidou_players_use_native_identity_completeness_and_viewport(self) -> None:
        self.backend.name = "beidou"
        self.domains["dialog"] = {"camera_viewport": {"left": 0, "right": 100, "top": -10, "bottom": 10},
                                  "dialog_open": False, "npc_id": None, "dialog_type": None,
                                  "lines": [], "choices": [], "buttons": []}
        self.domains["scene"]["players"] = [
            {"reference": "7", "character_id": 7, "name": "同伴", "level": 10,
             "x": 50.0, "y": 0.0, "facing": "Right"}]
        self.domains["scene"]["players_complete"] = True
        report = collect(self.backend)
        self.assertIs(report["players_complete"], True)
        player = report["players"][0]
        self.assertIs(player["visible"], True)
        self.assertEqual(49.5, player["dx"])
        self.assertIn(player["ref"], report["refs"])
        self.assertIn("玩家 同伴 Lv10", format_snapshot(report))
        self.domains["scene"]["players"] = None
        failed = collect(self.backend)
        self.assertNotIn("players", failed)

    def test_beginner_snapshot_lists_candidates_without_inventing_a_route(self) -> None:
        self.domains["dialog"] = {"camera_viewport": None, "dialog_open": False, "npc_id": None,
                                  "dialog_type": None, "lines": [], "choices": [], "buttons": []}
        for backend in ("beidou",):
            for level in (7, 8, 10):
                with self.subTest(backend=backend, level=level):
                    self.backend.name = backend
                    self.domains["observe"]["character"].update(job=0, level=level)
                    report = collect(self.backend)
                    milestone = report["advancement"]
                    self.assertIsNone(milestone["level"])
                    self.assertIsNone(milestone["due"])
                    self.assertEqual({"magician": 8, "warrior": 10, "bowman": 10, "thief": 10, "pirate": 10},
                                     {c["first_job"]: c["level"] for c in milestone["candidates"]})
                    text = format_snapshot(report)
                    self.assertIn("首转路线未知", text)
                    self.assertIn("魔法师8级", text)
                    self.assertIn("先完成转职", text)


if __name__ == "__main__":
    unittest.main()
