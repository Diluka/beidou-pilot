"""只读场景查询使用原生桥已有数据，不暴露操作身份。"""

import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from beidou_pilot.errors import ClientError
from beidou_pilot.scene_facts import monster_target, scene_facts


class SceneFactsTests(unittest.TestCase):
    def setUp(self):
        self.backend = SimpleNamespace(root=Path("unused"))
        self.actor = {"id": 7, "name": "自己", "level": 29}
        self.party = {"generation": 4, "status": "joined", "id": 81, "leader_id": 8, "member_ids": [7, 8, 9]}
        self.player = {"character_id": 8, "reference": "令牌", "name": "队友", "level": None, "x": 12}
        self.mob = {"object_id": 51, "template_id": 100100, "name": "蜗牛", "active": True, "hp_percent": 10}
        self.state = {
            "character": self.actor,
            "instance_id": "实例",
            "run_id": "会话",
            "players_complete": True,
            "monsters_complete": True,
        }
        self.catalog = self.enterContext(patch("beidou_pilot.scene_facts.Catalog"))

    def facts(self, *sections):
        return scene_facts(self.backend, self.state, self.actor, set(sections))

    def test_roster_includes_unseen_members_and_scene_includes_teammates(self):
        self.actor["party"] = self.party
        self.state["players"] = [self.player, {"character_id": 11, "name": None, "level": 13}]
        self.assertEqual(
            self.facts("party", "players"),
            {
                "party": {
                    "role": "member",
                    "members": [
                        {"name": "自己", "level": 29, "self": True, "leader": False},
                        {"name": "队友", "level": None, "self": False, "leader": True},
                        {"name": None, "level": None, "self": False, "leader": False},
                    ],
                },
                "players": {"complete": True, "items": [{"name": "队友", "level": None}, {"name": None, "level": 13}]},
            },
        )
        self.party["leader_id"] = 7
        self.state["players"] = None
        result = self.facts("party", "players")
        self.assertNotIn("players", result)
        self.assertEqual(result["party"]["role"], "leader")
        self.assertEqual(len(result["party"]["members"]), 3)

    def test_missing_or_invalid_party_is_not_solo(self):
        self.state["players"] = [self.player]
        for party in (None, {"status": "none"}, dict(self.party, leader_id=12), dict(self.party, member_ids=[8, 8])):
            self.actor["party"] = party
            self.assertEqual(
                self.facts("party", "players"),
                {"players": {"complete": True, "items": [{"name": "队友", "level": None}]}},
            )
        self.actor["party"] = {"status": "none", "generation": 1}
        self.assertEqual(self.facts("party"), {"party": {"role": "none", "members": []}})

    def test_unknown_incomplete_and_empty_are_distinct(self):
        for section in ("players", "monsters"):
            self.assertEqual(self.facts(section), {})
            self.state[section] = None
            self.assertEqual(self.facts(section), {})
            self.state[section] = []
            self.assertEqual(self.facts(section), {section: {"complete": True, "items": []}})
            for flag in (False, None):
                self.state[section + "_complete"] = flag
                self.assertEqual(self.facts(section), {section: {"complete": False, "items": []}})
        self.catalog.assert_not_called()

    def test_invalid_and_ambiguous_players_do_not_identify_teammates(self):
        self.actor["party"] = self.party
        self.state["players"] = [
            self.actor,
            dict(self.player, character_id=7),
            None,
            self.player,
            dict(self.player, name="冒名"),
            dict(self.player, character_id=True),
            dict(self.player, character_id=9, name={"reference": "令牌"}, level=True),
        ]
        result = self.facts("party", "players")
        self.assertEqual(result["players"], {"complete": False, "items": [{"name": None, "level": None}] * 2})
        self.assertIsNone(result["party"]["members"][1]["name"])

    def test_monsters_group_by_template_and_only_fill_missing_names(self):
        self.state["monsters"] = [
            dict(self.mob, name=None),
            dict(self.mob, object_id=52, hp_percent=None),
            dict(self.mob, object_id=53, active=False),
            dict(self.mob, object_id=54, hp_percent=0),
            dict(self.mob, object_id=55, template_id=100101, name=" ", template_error={"code": "error"}),
        ]
        self.catalog.return_value.monster_name.return_value = "蓝蜗牛"
        self.assertEqual(self.facts("stats", "party"), {})
        self.catalog.assert_not_called()
        self.assertEqual(
            self.facts("monsters"),
            {
                "monsters": {
                    "complete": True,
                    "items": [{"id": 100100, "name": "蜗牛", "count": 2}, {"id": 100101, "name": "蓝蜗牛", "count": 1}],
                }
            },
        )
        self.catalog.return_value.monster_name.assert_called_once_with(100101)

    def test_unknown_templates_and_repeated_instances(self):
        self.state["monsters"] = [
            self.mob,
            self.mob,
            dict(self.mob, object_id=52, template_id=None),
            dict(self.mob, object_id=53, template_id=False),
            None,
            {},
            dict(self.mob, object_id=True),
            dict(self.mob, object_id=54, active=None),
        ]
        self.assertEqual(
            self.facts("monsters"),
            {
                "monsters": {
                    "complete": False,
                    "items": [
                        {"id": 100100, "name": "蜗牛", "count": 1},
                        {"id": None, "name": "蜗牛", "count": 1},
                        {"id": None, "name": "蜗牛", "count": 1},
                    ],
                }
            },
        )
        self.catalog.assert_not_called()

    def test_target_only_reports_live_unambiguous_identity(self):
        self.state["monsters"] = [
            self.mob,
            dict(self.mob, object_id=52, active=False),
            dict(self.mob, object_id=53, hp_percent=0),
            dict(self.mob, object_id=54, name=None),
            dict(self.mob, object_id=55, template_id=None),
            dict(self.mob, object_id=56),
            dict(self.mob, object_id=56, template_id=100101),
        ]
        for oid in (0, 52, 53, 56, 99):
            self.assertIsNone(monster_target(self.backend, self.state, oid))
        self.assertEqual(monster_target(self.backend, self.state, 51), {"id": 100100, "name": "蜗牛"})
        self.assertEqual(monster_target(self.backend, self.state, 55), {"id": None, "name": "蜗牛"})
        self.catalog.assert_not_called()
        self.catalog.side_effect = ClientError("missing_file", "本地资料不可用")
        self.assertEqual(monster_target(self.backend, self.state, 54), {"id": 100100, "name": None})
