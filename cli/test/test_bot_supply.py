"""bot_supply 补给/卖垃圾/装备建议的离线合同。"""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from tools import bot_supply


class BotSupplyContract(unittest.TestCase):
    def test_supply_plan_uses_four_stacks_and_current_items(self) -> None:
        character = {
            "level": 30,
            "job": 300,
            "hp": 397,
            "max_hp": 501,
            "mp": 219,
            "max_mp": 399,
            "mesos": 1000,
            "map_id": 100000000,
        }
        inventory = {
            "items": [
                {"item_id": 2000002, "quantity": 25, "inventory_type": 2},
                {"item_id": 2000006, "quantity": 100, "inventory_type": 2},
                {"item_id": 2060000, "quantity": 40, "inventory_type": 2},
            ],
            "equipped": [{"slot": -11, "item_id": 1452000}],
            "capacities": {"2": 24},
        }
        selected = {
            "hp": {"item_id": 2000002, "name": "白色药水", "stack_max": 100, "recovery_value": 300},
            "mp": {"item_id": 2000006, "name": "活力神水", "stack_max": 100, "recovery_value": 300},
            "ammo": {"item_id": 2060000, "name": "弓矢", "stack_max": 2000},
        }
        with (
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(
                bot_supply, "nearest_potion_shop", return_value=(100000102, {"npc": "卢娜", "selected": selected})
            ),
        ):
            plan = bot_supply.supply_plan("live/hero")
        self.assertEqual(375, plan["gaps"]["2000002"])
        self.assertEqual(300, plan["gaps"]["2000006"])
        self.assertEqual(7960, plan["gaps"]["2060000"])
        self.assertFalse(plan["safe_to_resume"])

    def test_supply_plan_aggregates_shared_hp_mp_item_targets(self) -> None:
        character = {
            "level": 30,
            "job": 100,
            "hp": 500,
            "max_hp": 500,
            "mp": 300,
            "max_mp": 300,
            "mesos": 1000,
            "map_id": 1,
        }
        inventory = {
            "items": [{"item_id": 2000004, "quantity": 100, "inventory_type": 2}],
            "equipped": [{"slot": -11, "item_id": 1302000}],
            "capacities": {"2": 24},
        }
        shared = {"item_id": 2000004, "name": "特殊药水", "stack_max": 100, "recovery_value": 250}
        with (
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(
                bot_supply,
                "nearest_potion_shop",
                return_value=(1, {"npc": "shop", "selected": {"hp": shared, "mp": shared}}),
            ),
        ):
            plan = bot_supply.supply_plan("dev/test")
        self.assertEqual(800, plan["items"][2000004]["target"])
        self.assertEqual(200, plan["items"][2000004]["low"])
        self.assertEqual(700, plan["gaps"]["2000004"])

    def test_item_facts_uses_consume_default_and_explicit_stack_max(self) -> None:
        potion = {"id": 2000002, "name": "白色药水", "info": {}, "spec": {"hp": 300}}
        arrow = {"id": 2060000, "name": "弓矢", "info": {"slotMax": 2000}, "spec": {}}
        with patch.object(bot_supply, "cli_json", side_effect=[potion, arrow]):
            potion_facts = bot_supply.item_facts("dev/test", 2000002)
            arrow_facts = bot_supply.item_facts("dev/test", 2060000)
        self.assertEqual(100, potion_facts["stack_max"])
        self.assertFalse(potion_facts["stack_max_explicit"])
        self.assertEqual(2000, arrow_facts["stack_max"])
        self.assertTrue(arrow_facts["stack_max_explicit"])

    def test_ammo_requirement_uses_weapon_and_fails_closed(self) -> None:
        self.assertEqual("bow", bot_supply.ammo_requirement({"job": 312}, [{"slot": -11, "item_id": 1452000}]))
        self.assertEqual("crossbow", bot_supply.ammo_requirement({"job": 322}, [{"slot": -11, "item_id": 1462000}]))
        with self.assertRaisesRegex(SystemExit, "未装备弓或弩"):
            bot_supply.ammo_requirement({"job": 312}, [])
        with self.assertRaisesRegex(SystemExit, "未装备弓或弩"):
            bot_supply.ammo_requirement({"job": 312}, [{"slot": -11, "item_id": 1322005}])
        with self.assertRaisesRegex(SystemExit, "补充式"):
            bot_supply.ammo_requirement({"job": 412}, [{"slot": -11, "item_id": 1472000}])

    def test_junk_protects_quest_and_equipment(self) -> None:
        items = [
            {"item_id": 4000003, "quantity": 2, "inventory_type": 4},  # 任务树枝：保护
            {"item_id": 4000016, "quantity": 1, "inventory_type": 4},
            {"item_id": 4030000, "quantity": 1, "inventory_type": 4},  # 任务前缀：保护
            {"item_id": 4000999, "quantity": 5, "inventory_type": 4},  # 普通 etc：可卖
            {"item_id": 1452051, "quantity": 1, "inventory_type": 1},  # 装备默认不卖
        ]
        with (
            patch.object(bot_supply, "read_items", return_value=items),
            patch.object(bot_supply, "read_equipped", return_value={1452051}),
        ):
            plain = bot_supply.junk_list("live/hero", False)
            equipment = bot_supply.junk_list("live/hero", True)
        self.assertEqual([4000999], sorted(entry["item_id"] for entry in plain))
        self.assertEqual([4000999], sorted(entry["item_id"] for entry in equipment))
        self.assertNotIn(1452051, [entry["item_id"] for entry in equipment])

    def test_equipment_preview_is_unknown_and_apply_fails_closed(self) -> None:
        items = [{"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1}]
        with patch.object(bot_supply, "read_items", return_value=items), patch.object(bot_supply, "sell") as sell:
            preview = bot_supply.do_junk("dev/test", True, True)
            self.assertEqual([], preview["candidates"])
            self.assertEqual("instance_attributes_unavailable", preview["equipment_unknown"][0]["reason"])
            with self.assertRaises(SystemExit):
                bot_supply.do_junk("dev/test", False, True)
            sell.assert_not_called()

    def test_junk_apply_requires_explicit_confirmations(self) -> None:
        items = [
            {"item_id": 4000999, "slot": 3, "quantity": 5, "inventory_type": 4},
            {"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1},
        ]
        with patch.object(bot_supply, "read_items", return_value=items), patch.object(bot_supply, "sell") as sell:
            preview = bot_supply.do_junk("dev/test", True, True, equipment_slots=(1,))
            self.assertEqual("instance_attributes_unavailable", preview["equipment_unknown"][0]["reason"])
            with self.assertRaisesRegex(SystemExit, "未指定人工确认"):
                bot_supply.do_junk("dev/test", False, False)
            sell.assert_not_called()

    def test_confirmed_slots_are_sold_in_current_shop(self) -> None:
        items = [
            {"item_id": 4000999, "slot": 3, "quantity": 5, "inventory_type": 4},
            {"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1},
        ]
        with (
            patch.object(bot_supply, "read_items", return_value=items),
            patch.object(
                bot_supply, "read_shop", return_value={"open": True, "window": {"address": "x"}, "unavailable": []}
            ),
            patch.object(bot_supply, "sell", return_value={"completed": True, "trade_result": True}) as sell,
            patch.object(bot_supply, "travel") as travel,
        ):
            report = bot_supply.do_junk("dev/test", False, True, (1,), (4000999,), 6)
        self.assertEqual(2, len(report["results"]))
        self.assertEqual(
            [("dev/test", 4000999, 5, 3), ("dev/test", 1060013, 1, 1)], [call.args for call in sell.call_args_list]
        )
        travel.assert_not_called()

    def test_junk_rejects_protected_changed_and_unknown_receipt(self) -> None:
        protected = [{"item_id": 4000003, "slot": 3, "quantity": 1, "inventory_type": 4}]
        with patch.object(bot_supply, "read_items", return_value=protected), patch.object(bot_supply, "sell") as sell:
            with self.assertRaises(SystemExit):
                bot_supply.do_junk("dev/test", False, False, sell_etc=(4000003,))
            sell.assert_not_called()
        item = {"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1}
        shop = {"open": True, "window": {"address": "x"}, "unavailable": []}
        with (
            patch.object(bot_supply, "read_items", side_effect=[[item], []]),
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "sell") as sell,
        ):
            with self.assertRaisesRegex(SystemExit, "已变化"):
                bot_supply.do_junk("dev/test", False, False, equipment_slots=(1,))
            sell.assert_not_called()
        with (
            patch.object(bot_supply, "read_items", return_value=[item]),
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "sell", return_value={"trade_result": "unknown"}) as sell,
        ):
            with self.assertRaisesRegex(SystemExit, "不重试"):
                bot_supply.do_junk("dev/test", False, False, equipment_slots=(1,))
            self.assertEqual(1, sell.call_count)

    def test_junk_preserves_completed_receipts_when_next_read_fails(self) -> None:
        items = [
            {"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1},
            {"item_id": 1060014, "slot": 2, "quantity": 1, "inventory_type": 1},
        ]
        shop = {"open": True, "window": {"address": "x"}, "unavailable": []}
        with (
            patch.object(bot_supply, "read_items", side_effect=[items, items, SystemExit("失联")]),
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "sell", return_value={"completed": True, "trade_result": True}) as sell,
        ):
            with self.assertRaises(SystemExit) as error:
                bot_supply.do_junk("dev/test", False, False, equipment_slots=(1, 2))
            self.assertIn('"item_id": 1060013', str(error.exception))
            self.assertIn("不重试", str(error.exception))
            self.assertEqual(1, sell.call_count)

    def test_junk_rejects_excess_and_invalid_slots_before_sale(self) -> None:
        items = [
            {"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1},
            {"item_id": 4000999, "slot": 2, "quantity": 5, "inventory_type": 4},
        ]
        with patch.object(bot_supply, "read_items", return_value=items), patch.object(bot_supply, "sell") as sell:
            for slots, ids, limit in (((1, 1), (), 10), ((0,), (), 10), ((1,), (4000999,), 5), ((9,), (), 10)):
                with self.subTest(slots=slots, ids=ids), self.assertRaises(SystemExit):
                    bot_supply.do_junk("dev/test", False, False, slots, ids, limit)
            sell.assert_not_called()

    def test_nearest_shop_skips_incomplete_nearer_shop(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 300}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1452000}], "capacities": {"2": 24}}
        shops = {
            2: {"npc": "near", "items": {2000002, 2060000}},
            3: {"npc": "complete", "items": {2000002, 2000006, 2060000}},
        }
        facts = {
            2000002: {
                "item_id": 2000002,
                "name": "hp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 300, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2000006: {
                "item_id": 2000006,
                "name": "mp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 300, "hpR": 0, "mpR": 0},
            },
            2060000: {
                "item_id": 2060000,
                "name": "arrow",
                "stack_max": 2000,
                "stack_max_explicit": True,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
        }
        with (
            patch.object(bot_supply, "POTION_SHOPS", shops),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [1] if goal == 2 else [1, 2]),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("live/hero", character, inventory)
        self.assertEqual(3, shop_map)
        self.assertEqual("complete", shop["npc"])
        self.assertEqual(2000002, shop["selected"]["hp"]["item_id"])

    def test_crossbow_shop_prefers_stronger_compatible_bolts(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 322}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1462000}], "capacities": {"2": 24}}
        shops = {1: {"npc": "shop", "items": {2000002, 2000006, 2060000, 2061000, 2061001}}}
        facts = {
            2000002: {
                "item_id": 2000002,
                "name": "hp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 300, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2000006: {
                "item_id": 2000006,
                "name": "mp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 300, "hpR": 0, "mpR": 0},
            },
            2060000: {
                "item_id": 2060000,
                "name": "arrow",
                "stack_max": 2000,
                "stack_max_explicit": True,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2061000: {
                "item_id": 2061000,
                "name": "bolt",
                "stack_max": 2000,
                "stack_max_explicit": True,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2061001: {
                "item_id": 2061001,
                "name": "strong bolt",
                "stack_max": 1800,
                "stack_max_explicit": True,
                "info": {"incPAD": 1},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
        }
        with (
            patch.object(bot_supply, "POTION_SHOPS", shops),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            _, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(2061001, shop["selected"]["ammo"]["item_id"])

    def test_ammo_selection_rejects_implicit_stack_fallback(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 312}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1452000}], "capacities": {"2": 24}}
        shops = {1: {"npc": "shop", "items": {2000002, 2000006, 2060000}}}
        facts = {
            2000002: {
                "item_id": 2000002,
                "name": "hp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 300, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2000006: {
                "item_id": 2000006,
                "name": "mp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 300, "hpR": 0, "mpR": 0},
            },
            2060000: {
                "item_id": 2060000,
                "name": "arrow",
                "stack_max": 100,
                "stack_max_explicit": False,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
        }
        with (
            patch.object(bot_supply, "POTION_SHOPS", shops),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            with self.assertRaisesRegex(SystemExit, "显式提供"):
                bot_supply.nearest_potion_shop("dev/test", character, inventory)

    def test_potion_selection_accepts_exact_half_and_rejects_less(self) -> None:
        character = {"map_id": 1, "max_hp": 501, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        shops = {1: {"npc": "shop", "items": {1, 2, 3}}}
        facts = {
            1: {
                "item_id": 1,
                "name": "low",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 250, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2: {
                "item_id": 2,
                "name": "exact",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 50, "mpR": 0},
            },
            3: {
                "item_id": 3,
                "name": "mp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 150, "hpR": 0, "mpR": 0},
            },
        }
        with (
            patch.object(bot_supply, "POTION_SHOPS", shops),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            _, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(2, shop["selected"]["hp"]["item_id"])
        self.assertEqual(250.5, shop["selected"]["hp"]["recovery_value"])

    def test_restock_dry_run_does_not_touch_client(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 2,
            "shop": "shop",
            "gaps": {"2000002": 10, "2000006": 5},
            "roles": {},
            "items": {},
        }
        with (
            patch.object(bot_supply, "supply_plan", return_value=plan),
            patch.object(bot_supply, "junk_list", return_value=[]),
            patch.object(bot_supply, "open_shop") as opened,
        ):
            report = bot_supply.restock("live/hero", dry_run=True)
        self.assertTrue(report["dry_run"])
        self.assertEqual(2, report["shop_map"])
        self.assertEqual({2000002: 10, 2000006: 5}, report["buy"])
        opened.assert_not_called()

    def test_proportional_counts_reduce_all_categories_equally(self) -> None:
        inventory = {"items": [], "capacities": {"2": 24}}
        counts, scale = bot_supply.proportional_counts(
            {2000002: 400, 2000006: 400, 2060000: 8000},
            {2000002: 320, 2000006: 620, 2060000: 1},
            {2000002: 100, 2000006: 100, 2060000: 2000},
            inventory,
            budget=192000,
            max_count=20000,
        )
        self.assertAlmostEqual(0.5, scale, places=6)
        self.assertEqual({2000002: 200, 2000006: 200, 2060000: 4000}, counts)

    def test_proportional_counts_respect_consume_slots(self) -> None:
        inventory = {
            "items": [{"inventory_type": 2, "item_id": 999, "quantity": 1}],
            "capacities": {"2": 3},
        }
        counts, scale = bot_supply.proportional_counts(
            {2000002: 400, 2000006: 400},
            {2000002: 1, 2000006: 1},
            {2000002: 100, 2000006: 100},
            inventory,
            budget=800,
            max_count=800,
        )
        self.assertLessEqual(counts[2000002], 100)
        self.assertLessEqual(counts[2000006], 100)
        self.assertGreater(scale, 0)

    def test_restock_zero_allocation_still_syncs_selected_items(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2000002": 10, "2000006": 10},
            "roles": {"hp": {"item_id": 2000002}, "mp": {"item_id": 2000006}},
            "items": {2000002: {"stack_max": 100}, 2000006: {"stack_max": 100}},
            "complete": False,
            "safe_to_resume": True,
        }
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        shop = {
            "buy_items": [
                {"item_id": 2000002, "unit_price": 10, "bundle_quantity": 1},
                {"item_id": 2000006, "unit_price": 10, "bundle_quantity": 1},
            ]
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(bot_supply, "read_shop", return_value=shop),
                patch.object(bot_supply, "read_character", return_value={"mesos": 0}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(bot_supply, "sync_supply_configs") as sync,
                patch.object(bot_supply, "buy") as buy,
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("insufficient_for_proportional_batch", report["status"])
        sync.assert_called_once_with("dev/test", plan)
        buy.assert_not_called()

    def test_restock_applies_proportional_partial_purchase(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2000002": 100, "2000006": 100, "2060000": 2000},
            "roles": {
                "hp": {"item_id": 2000002},
                "mp": {"item_id": 2000006},
                "ammo": {"item_id": 2060000},
            },
            "items": {
                2000002: {"stack_max": 100},
                2000006: {"stack_max": 100},
                2060000: {"stack_max": 2000},
            },
        }
        after = {
            **before,
            "complete": False,
            "safe_to_resume": True,
            "gaps": {"2000002": 50, "2000006": 50, "2060000": 1000},
        }
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        shop = {
            "buy_items": [
                {"item_id": 2000002, "unit_price": 1, "bundle_quantity": 1},
                {"item_id": 2000006, "unit_price": 1, "bundle_quantity": 1},
                {"item_id": 2060000, "unit_price": 1, "bundle_quantity": 1},
            ]
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(bot_supply, "read_shop", return_value=shop),
                patch.object(bot_supply, "read_character", return_value={"mesos": 5000}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(bot_supply, "sync_supply_configs") as sync,
                patch.object(
                    bot_supply,
                    "buy",
                    side_effect=lambda _, item_id, count: {
                        "completed": True,
                        "quantity_before": 0,
                        "quantity_after": count,
                        "mesos_before": 5000,
                        "mesos_after": 5000 - count,
                    },
                ) as buy,
            ):
                report = bot_supply.restock("dev/test", False, max_cost=1100, max_count=1100)
        self.assertEqual([50, 50, 1000], [call.args[2] for call in buy.call_args_list])
        self.assertEqual("partial_safe", report["status"])
        sync.assert_called_once_with("dev/test", after)

    def test_restock_splits_large_confirmed_purchase(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2060000": 2500},
            "roles": {"ammo": {"item_id": 2060000}},
            "items": {2060000: {"stack_max": 2000}},
        }
        after = {**before, "complete": True, "safe_to_resume": True, "gaps": {"2060000": 0}}
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2060000, "unit_price": 1, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "read_character", return_value={"mesos": 5000}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(bot_supply, "sync_supply_configs"),
                patch.object(
                    bot_supply,
                    "buy",
                    side_effect=lambda _, item_id, count: {
                        "completed": True,
                        "quantity_before": 0,
                        "quantity_after": count,
                        "mesos_before": 5000,
                        "mesos_after": 5000 - count,
                    },
                ) as buy,
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual([1000, 1000, 500], [call.args[2] for call in buy.call_args_list])
        self.assertEqual("complete", report["status"])

    def test_restock_error_reports_prior_confirmed_chunks(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2060000": 1500},
            "roles": {"ammo": {"item_id": 2060000}},
            "items": {2060000: {"stack_max": 2000}},
        }
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        confirmed = {
            "completed": True,
            "count": 1000,
            "quantity_before": 0,
            "quantity_after": 1000,
            "mesos_before": 5000,
            "mesos_after": 4000,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop", side_effect=SystemExit("close failed")) as close,
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2060000, "unit_price": 1, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "read_character", return_value={"mesos": 5000}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(bot_supply, "buy", side_effect=[confirmed, {"completed": False}]),
            ):
                with self.assertRaisesRegex(SystemExit, "已确认部分交易回执") as raised:
                    bot_supply.restock("dev/test", False)
        self.assertIn("购买结果未确认", str(raised.exception))
        self.assertIn("另有关闭商店失败：close failed", str(raised.exception))
        self.assertIn('"count":1000', str(raised.exception))
        self.assertEqual(1000, raised.exception.report["results"]["buy"][0]["count"])
        close.assert_called_once()

    def test_restock_already_complete_syncs_without_opening_shop(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"low": 100}},
            "complete": True,
            "safe_to_resume": True,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "sync_supply_configs") as sync,
                patch.object(bot_supply, "open_shop") as opened,
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("complete", report["status"])
        sync.assert_called_once_with("dev/test", plan)
        opened.assert_not_called()

    def test_restock_rejects_unknown_mesos_before_buying(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2000002": 2},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"stack_max": 100}},
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2000002, "unit_price": 10, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "read_character", return_value={"mesos": None}),
                patch.object(bot_supply, "buy") as buy,
            ):
                with self.assertRaisesRegex(SystemExit, "金币观察未知"):
                    bot_supply.restock("dev/test", False)
        buy.assert_not_called()

    def test_sync_supply_configs_preserves_other_bot_settings(self) -> None:
        plan = {
            "roles": {
                "hp": {"item_id": 2000002},
                "mp": {"item_id": 2000006},
                "ammo": {"item_id": 2061000},
            },
            "items": {2000002: {"low": 100}, 2000006: {"low": 100}, 2061000: {"low": 2000}},
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "config.conf").write_text("attack_mode=ranged\nhp_item=1\nhp_item=2\n")
            with patch.object(bot_supply, "REPO_ROOT", root):
                bot_supply.sync_supply_configs("dev/test", plan)
            config = (bot_dir / "config.conf").read_text()
            supply = (bot_dir / "supply.conf").read_text()
        self.assertIn("attack_mode=ranged", config)
        self.assertEqual(1, config.count("hp_item=2000002"))
        self.assertIn("mp_item=2000006", config)
        self.assertIn("ammo_item_id=2061000", config)
        self.assertIn("red_low=100", supply)
        self.assertIn("arrow_low=2000", supply)

    def test_travel_diagnostic_preserves_response_and_does_not_buy(self) -> None:
        import subprocess

        output = '{"error":"start","padding":"' + ("x" * 500) + '","end":true}'
        with (
            patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
            patch.object(bot_supply, "write_route") as route,
            patch.object(
                bot_supply, "workbench", return_value=subprocess.CompletedProcess([], 1, output, "reason")
            ) as workbench,
        ):
            with self.assertRaises(SystemExit) as error:
                bot_supply.travel("dev/test", 2, 240)
        self.assertIn(output, str(error.exception))
        self.assertIn("尚未购买", str(error.exception))
        route.assert_called_once_with("dev/test", 1, 2)
        self.assertEqual("bot/supply_travel.lua", workbench.call_args.args[3])

    def test_travel_refuses_unconfirmed_destination(self) -> None:
        import subprocess

        with (
            patch.object(bot_supply, "read_character", side_effect=[{"map_id": 1}, {"map_id": 1}]),
            patch.object(bot_supply, "write_route"),
            patch.object(bot_supply, "workbench", return_value=subprocess.CompletedProcess([], 0, "{}", "")),
        ):
            with self.assertRaisesRegex(SystemExit, "未确认到达目标"):
                bot_supply.travel("dev/test", 2, 240)

    def test_supervisor_detects_current_session_low_event(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text("{}")
            (bot_dir / "state.json").write_text(json.dumps({"session_id": "active"}))
            (bot_dir / "events.jsonl").write_text(
                json.dumps({"type": "supply/low", "data": {"session_id": "active"}}) + "\n"
            )
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_cycle", return_value={"status": "resume_requested"}) as cycle,
                patch.object(bot_supply.time, "sleep", side_effect=KeyboardInterrupt),
                patch("builtins.print"),
            ):
                with self.assertRaises(KeyboardInterrupt):
                    bot_supply.supervise("dev/test", True)
            cycle.assert_called_once_with("dev/test", "active", True, 3600)

    def test_authorized_route_enforces_every_portal(self) -> None:
        route = {"from": 1, "goal": 3, "legs": [{"map": 1, "portal": "a"}, {"map": 2, "portal": "b"}]}
        allowed = [{"from": 1, "to": 2, "portal": "a"}, {"from": 2, "to": 3, "portal": "b"}]
        result = subprocess.CompletedProcess([], 0, json.dumps(route), "")
        with patch.object(bot_supply.subprocess, "run", return_value=result):
            self.assertEqual(route, bot_supply.authorized_route("dev/test", 1, 3, allowed))
            with self.assertRaisesRegex(SystemExit, "未授权"):
                bot_supply.authorized_route("dev/test", 1, 3, allowed[:1])

    def test_cycle_requires_whitelist_and_confirmed_stop(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            with patch.object(bot_supply, "REPO_ROOT", root):
                with self.assertRaisesRegex(SystemExit, "未配置安全城镇"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
                (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1], "allowed_legs": []}))
                (bot_dir / "events.jsonl").write_text(
                    json.dumps(
                        {
                            "type": "supply/low",
                            "data": {
                                "session_id": "session1",
                                "reason": "low",
                                "map_id": 1,
                                "items": [{"item_id": 2060000, "threshold": 50}],
                            },
                        }
                    )
                    + "\n"
                )
                with self.assertRaisesRegex(SystemExit, "撤退到达事件"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
                with (bot_dir / "events.jsonl").open("a") as file:
                    file.write(
                        json.dumps(
                            {
                                "type": "supply/retreat",
                                "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                            }
                        )
                        + "\n"
                    )
                with patch.object(
                    bot_supply,
                    "cli_json",
                    return_value={
                        "script": {"id": "session1", "status": "completed", "control_released": False},
                        "scripts": [],
                    },
                ):
                    with self.assertRaisesRegex(SystemExit, "确认放键"):
                        bot_supply.supply_cycle("dev/test", "session1", True, 0)
                self.assertFalse((bot_dir / "supply-cycle-session1.json").exists())

    def test_cycle_rejects_unapproved_route_before_start(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1], "allowed_legs": []}))
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text(
                json.dumps(
                    {
                        "type": "supply/low",
                        "data": {
                            "session_id": "session1",
                            "reason": "low",
                            "map_id": 1,
                            "items": [{"item_id": 2060000, "threshold": 50}],
                        },
                    }
                )
                + "\n"
            )
            with (bot_dir / "events.jsonl").open("a") as file:
                file.write(
                    json.dumps(
                        {
                            "type": "supply/retreat",
                            "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                        }
                    )
                    + "\n"
                )
            (bot_dir / "route.json").write_text(
                json.dumps({"from": 1, "goal": 2, "legs": [{"map": 1, "portal": "east", "x": 0, "y": 0}]})
            )
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}),
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}),
                patch.object(bot_supply, "authorized_route", side_effect=SystemExit("未授权")),
                patch.object(
                    bot_supply.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")
                ) as call,
            ):
                with self.assertRaisesRegex(SystemExit, "未授权"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
                self.assertEqual(0, call.call_count)  # rejected before transaction and movement
                self.assertFalse((bot_dir / "supply-cycle-session1.json").exists())

    def test_cycle_resumes_only_with_authorized_route(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            allowed = [{"from": 1, "to": 2, "portal": "east"}]
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1], "allowed_legs": allowed}))
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text(
                json.dumps(
                    {
                        "type": "supply/low",
                        "data": {
                            "session_id": "session1",
                            "reason": "low",
                            "map_id": 1,
                            "items": [{"item_id": 2060000, "threshold": 50}],
                        },
                    }
                )
                + "\n"
            )
            with (bot_dir / "events.jsonl").open("a") as file:
                file.write(
                    json.dumps(
                        {
                            "type": "supply/retreat",
                            "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                        }
                    )
                    + "\n"
                )
            (bot_dir / "route.json").write_text(
                json.dumps({"from": 1, "goal": 2, "legs": [{"map": 1, "portal": "east", "x": 0, "y": 0}]})
            )
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}),
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}) as restock,
                patch.object(bot_supply, "authorized_route", return_value={}),
                patch.object(
                    bot_supply.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")
                ) as call,
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertEqual("resume_requested", report["status"])
            self.assertEqual(1, restock.call_args.kwargs["town_only"])
            self.assertEqual(["plan", "start", "send"], [c.args[0][2] for c in call.call_args_list])
            self.assertEqual(
                "resume_requested", json.loads((bot_dir / "supply-cycle-session1.json").read_text())["status"]
            )

    def test_cycle_stays_stopped_below_new_safe_low_water(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1], "allowed_legs": []}))
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            events = [
                {
                    "type": "supply/low",
                    "data": {
                        "session_id": "session1",
                        "reason": "low",
                        "map_id": 1,
                        "items": [{"item_id": 2000000, "threshold": 5}],
                    },
                },
                {
                    "type": "supply/retreat",
                    "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            restock_report = {"status": "partial_unsafe", "after": {"safe_to_resume": False, "gaps": {"2000002": 90}}}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}),
                patch.object(bot_supply, "restock", return_value=restock_report),
                patch.object(bot_supply, "authorized_route") as route,
                patch.object(bot_supply.subprocess, "run") as call,
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertEqual("partial_stopped", report["status"])
            self.assertEqual({"2000002": 90}, report["deficits"])
            route.assert_called_once_with("dev/test", 1, 2, [])
            call.assert_not_called()
            receipt = json.loads((bot_dir / "supply-cycle-session1.json").read_text())
            self.assertEqual("partial_stopped", receipt["status"])

    def test_cycle_outbound_failure_persists_failure_without_buying(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1, 2], "allowed_legs": []}))
            (bot_dir / "plan.conf").write_text("hunt_map=3\nsafe_map=1\n")
            events = [
                {
                    "type": "supply/low",
                    "data": {
                        "session_id": "session1",
                        "reason": "low",
                        "items": [{"item_id": 2060000, "threshold": 50}],
                    },
                },
                {
                    "type": "supply/retreat",
                    "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 2}),
                patch.object(bot_supply, "authorized_route", return_value={"from": 1, "goal": 2, "legs": [{"map": 1}]}),
                patch.object(bot_supply, "travel", side_effect=SystemExit("跨图失败，尚未购买")),
                patch.object(bot_supply, "restock") as restock,
            ):
                with self.assertRaisesRegex(SystemExit, "尚未购买"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
            restock.assert_not_called()
            receipt = json.loads((bot_dir / "supply-cycle-session1.json").read_text())
            self.assertEqual("failed", receipt["status"])
            self.assertIn("尚未购买", receipt["error"])

    def test_open_shop_approaches_on_same_platform_then_talks(self) -> None:
        responses = [{"status": "completed", "script": {"control_released": True}}, {}, {"open": True}]
        with (
            patch.object(bot_supply, "read_character", return_value={"map_id": 100000102}),
            patch.object(bot_supply, "cli_json", side_effect=responses) as cli,
        ):
            bot_supply.open_shop("dev/test", "卢娜")
        self.assertEqual(
            [("script", "run", "bot/shop_approach.lua", "--seconds", "40"), ("talk", "卢娜"), ("shop", "read")],
            [call.args[1:] for call in cli.call_args_list],
        )

    def test_unconfirmed_purchase_stops_and_closes_shop(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2060000": 3},
            "roles": {"ammo": {"item_id": 2060000}},
            "items": {2060000: {"stack_max": 2000}},
        }
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop") as close,
                patch.object(bot_supply, "read_character", return_value={"mesos": 10}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2060000, "unit_price": 1, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "buy", return_value={"completed": False}),
            ):
                with self.assertRaisesRegex(SystemExit, "购买结果未确认"):
                    bot_supply.restock("dev/test", False)
        close.assert_called_once()

    def test_restock_keeps_confirmed_partial_inventory(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "gaps": {"2060000": 3},
            "roles": {"ammo": {"item_id": 2060000}},
            "items": {2060000: {"stack_max": 2000}},
        }
        after = {**before, "complete": False, "safe_to_resume": False, "gaps": {"2060000": 2}}
        inventory = {"items": [], "equipped": [], "capacities": {"2": 24}}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(bot_supply, "read_character", return_value={"mesos": 1}),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2060000, "unit_price": 1, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "sync_supply_configs") as sync,
                patch.object(
                    bot_supply,
                    "buy",
                    return_value={
                        "completed": True,
                        "quantity_before": 0,
                        "quantity_after": 1,
                        "mesos_before": 1,
                        "mesos_after": 0,
                    },
                ),
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("partial_unsafe", report["status"])
        sync.assert_called_once_with("dev/test", after)

    def test_close_shop_requires_closed_confirmation(self) -> None:
        with patch.object(
            bot_supply, "workbench", return_value=subprocess.CompletedProcess([], 0, '{"data":{"closed":false}}', "")
        ):
            with self.assertRaisesRegex(SystemExit, "关闭未确认"):
                bot_supply.close_shop("dev/test")
        with patch.object(
            bot_supply, "workbench", return_value=subprocess.CompletedProcess([], 1, "shop_close_not_confirmed", "")
        ):
            with self.assertRaisesRegex(SystemExit, "shop_close_not_confirmed"):
                bot_supply.close_shop("dev/test")

    def test_gear_advice_filters_by_level(self) -> None:
        with patch.object(bot_supply, "read_character", return_value={"level": 15, "job": 300}):
            advice = bot_supply.gear_advice("live/hero")
        self.assertEqual(1, len(advice["suggestions"]))
        self.assertEqual(15, advice["suggestions"][0]["level"])

    def test_main_prints_json(self) -> None:
        with patch.object(bot_supply, "supply_plan", return_value={"level": 15}), patch("builtins.print") as printed:
            code = bot_supply.main(["status", "live/hero"])
        self.assertEqual(0, code)
        self.assertIn("level", "".join(str(call.args[0]) for call in printed.call_args_list))


if __name__ == "__main__":
    unittest.main()
