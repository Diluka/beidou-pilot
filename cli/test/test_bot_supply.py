"""bot_supply 补给/卖垃圾/装备建议的离线合同。"""

from contextlib import nullcontext
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from tools import bot_supply
from tools.shop_index import build_index


WORKFLOW_TOKEN = "a" * 32
WORKFLOW_CONTROLLER = "c" * 32
WORKFLOW_SURVIVAL = "d" * 32


def workflow_status(*, token=WORKFLOW_TOKEN, controller=WORKFLOW_CONTROLLER, character_id=7):
    return {
        "instance_id": "instance-1",
        "run_id": "run-1",
        "scene_generation": 17,
        "held_keys": [],
        "script": {"id": controller, "status": "running", "control_released": True},
        "scripts": [
            {"id": controller, "status": "running", "control_released": True},
            {"id": WORKFLOW_SURVIVAL, "status": "running", "control_released": True},
        ],
        "observers": [
            {
                "id": "resident-primary-goal",
                "status": "running",
                "return_value": {
                    "kind": "supply",
                    "request_id": token,
                    "workflow_token": token,
                    "status": "ready",
                    "executor_session_id": controller,
                    "controller_session_id": controller,
                    "scene_generation": 17,
                    "character_id": character_id,
                    "workflow_members": {"controller": controller, "survival": WORKFLOW_SURVIVAL},
                },
            }
        ],
    }


STATS = {
    "strength": 0,
    "dexterity": 0,
    "intelligence": 0,
    "luck": 0,
    "max_hp": 0,
    "max_mp": 0,
    "weapon_attack": 0,
    "magic_attack": 0,
    "weapon_defense": 0,
    "magic_defense": 0,
    "accuracy": 0,
    "avoidability": 0,
    "hands": 0,
    "speed": 0,
    "jump": 0,
}


def equipment_item(slot, item_id, fingerprint, object_ref, *, attack=10, speed=6):
    return {
        "inventory_type": 1,
        "slot": slot,
        "item_id": item_id,
        "quantity": 1,
        "equipment": {
            "object_ref": object_ref,
            "instance_fingerprint": fingerprint,
            "ordinary": True,
            "body_slots": [-11],
            "remaining_upgrade_slots": 7,
            "upgrade_count": 0,
            "attack_speed": speed,
            "expiration": "150842304000000000",
            "requirements_known": True,
            "requirements": {
                "level": 0,
                "job": 4,
                "strength": 0,
                "dexterity": 0,
                "intelligence": 0,
                "luck": 0,
                "pop": 0,
            },
            **{**STATS, "weapon_attack": attack},
        },
    }


def equipment_ref(slot, fingerprint, pointer="abc"):
    return f"eq1|instance-1|run-1|123|7|1|{slot}|{fingerprint}|{pointer}"


def shop_fixture(
    map_id,
    *,
    shop_id=None,
    npc_id=None,
    name="shop",
    point=(0, 0),
    items=(2000002, 2000006),
    entry="ordinary",
    buy_status="yes",
    buy_types=(1, 2, 3, 4, 5),
):
    return bot_supply.Shop(
        map_id if shop_id is None else shop_id,
        map_id if npc_id is None else npc_id,
        name,
        map_id,
        point,
        None if items is None else frozenset(items),
        entry,
        {
            "status": buy_status,
            "inventory_types": None if buy_types is None else frozenset(buy_types),
        },
    )


def indexed_shops(*shops):
    return patch.object(bot_supply, "indexed_shops", return_value=list(shops))


def observed_scene(map_id, x=0, y=0):
    return {"scene_generation": 7, "map_id": map_id, "player": {"x": x, "y": y}, "unavailable": []}


def potion_facts(_workbench, item_id):
    recovery = {
        2000002: {"hp": 300, "mp": 0, "hpR": 0, "mpR": 0},
        2000006: {"hp": 0, "mp": 300, "hpR": 0, "mpR": 0},
    }
    return {"item_id": item_id, "name": str(item_id), "stack_max": 100, "info": {}, "recovery": recovery[item_id]}


def catalog_weapon(item_id=1452001, *, attack=12, speed=6):
    return {
        "id": item_id,
        "name": "升级弓",
        "metadata_sources": [{"path": "weapon.img", "sha256": "a" * 64}],
        "equipment": {
            "facts_complete": True,
            "ordinary": True,
            "body_slots": [-11],
            "destination_slot": -11,
            "weapon_category": item_id // 10000,
            "remaining_upgrade_slots": 7,
            "upgrade_count": 0,
            "attack_speed": speed,
            "expiration": "150842304000000000",
            "requirements_known": True,
            "requirements": {
                "level": 20,
                "job": 4,
                "strength": 0,
                "dexterity": 0,
                "intelligence": 0,
                "luck": 0,
                "pop": 0,
            },
            "stats": {**STATS, "weapon_attack": attack},
        },
    }


class SharedShopIndexTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(bot_supply, "REPO_ROOT", root))
        self.enterContext(patch.object(bot_supply, "CLIENT_ROOT", None))
        self.enterContext(patch.dict(os.environ, BEIDOU_SHOP_INDEX="", BEIDOU_SHOP_SERVER_VERSION=""))
        self.plan = self.enterContext(patch.object(bot_supply, "cli_json"))
        self.plan.return_value = {"shop_server_version": "beidou-server-1.12"}
        self.path = root / "private/bot-data/shops/beidou-server-1.12.json"
        self.path.parent.mkdir(parents=True)
        shop = {
            "shop_id": 20,
            "npc_id": 10,
            "entry": "ordinary",
            "item_ids": [2000001],
            "buys": {"status": "unknown", "inventory_types": None, "limits": []},
        }
        index = build_index(
            {"version": "beidou-server-1.12", "shops": [shop]},
            {
                "version": "client",
                "coverage": {"maps_without_static_mobs": [1]},
                "placements": [{"map_id": mid, "npc_id": 10, "x": 0, "y": 0} for mid in (1, 2)],
            },
        )
        self.path.write_text(json.dumps(index))

    def test_same_version_shares_safe_candidates_across_roles_and_environments(self):
        for role in ("live/a", "dev/b"):
            shops = bot_supply.indexed_shops(role)
            self.plan.assert_called_with(role, "plan")
            self.assertEqual([(shop.map_id, shop.npc_id) for shop in shops], [(1, 10)])

    def test_unknown_or_invalid_version_never_selects_a_file(self):
        os.environ["BEIDOU_SHOP_INDEX"] = str(self.path)
        for version in (None, "", "../beidou-server-1.12"):
            self.plan.return_value = {"shop_server_version": version}
            with self.subTest(version=version), self.assertRaisesRegex(SystemExit, "服务器版本未知"):
                bot_supply.indexed_shops("dev/a")

    def test_missing_version_and_mislabeled_file_cannot_use_other_catalogue(self):
        os.environ["BEIDOU_SHOP_SERVER_VERSION"] = "beidou-server-1.13.2"
        with self.assertRaisesRegex(SystemExit, "beidou-server-1.13.2.json"):
            bot_supply.indexed_shops("live/a")
        os.environ["BEIDOU_SHOP_INDEX"] = str(self.path)
        with self.assertRaisesRegex(SystemExit, "来源版本.*不符"):
            bot_supply.indexed_shops("live/a")
        self.plan.assert_not_called()

    def test_container_uses_mounted_index_without_host_plan(self):
        with patch.object(bot_supply, "CLIENT_ROOT", Path("/work")):
            os.environ["BEIDOU_SHOP_SERVER_VERSION"] = "beidou-server-1.12"
            os.environ["BEIDOU_SHOP_INDEX"] = str(self.path)
            self.assertEqual([shop.map_id for shop in bot_supply.indexed_shops("container")], [1])
            self.plan.assert_not_called()


class BotSupplyContract(unittest.TestCase):
    def setUp(self) -> None:
        directory = [
            shop_fixture(1, npc_id=1, items=(1302007, 1322007, 2000002, 2000006)),
            shop_fixture(2, npc_id=2),
            shop_fixture(10, npc_id=100, items=(1302007, 2000002, 2000006)),
            shop_fixture(11, npc_id=101, items=(1302007, 2000002, 2000006)),
            shop_fixture(100000101, npc_id=1011000, items=(1302007, 1322007, 2000002, 2000006)),
            shop_fixture(100000102, npc_id=1011100),
        ]
        patcher = patch.object(bot_supply, "indexed_shops", return_value=directory)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_bound_workflow_rejects_a_different_wallet_character(self) -> None:
        with (
            patch.dict(os.environ, {bot_supply.WORKFLOW_CHARACTER_ENV: "7"}),
            patch.object(
                bot_supply,
                "cli_json",
                side_effect=[
                    {"character": {"id": 7}, "map_id": 1},
                    {"character_id": 8, "mesos_checksum_valid": True, "mesos": 1000},
                ],
            ),
        ):
            with self.assertRaisesRegex(SystemExit, "当前角色已变化"):
                bot_supply.read_character("container")

    def test_supply_plan_uses_four_stacks_and_current_items(self) -> None:
        character = {
            "id": 7,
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
        self.assertEqual(145, plan["weapon_category"])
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
        self.assertEqual(40, plan["items"][2000004]["low"])
        self.assertTrue(plan["items"][2000004]["safe"])
        self.assertEqual(700, plan["gaps"]["2000004"])

    def test_supply_plan_uses_independent_five_percent_role_safety(self) -> None:
        character = {
            "id": 7,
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
            "items": [{"item_id": 2000004, "quantity": 20, "inventory_type": 2}],
            "equipped": [],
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
        self.assertEqual(0, plan["weapon_category"])
        self.assertEqual(20, plan["roles"]["hp"]["low"])
        self.assertEqual(20, plan["roles"]["mp"]["low"])
        self.assertEqual(40, plan["items"][2000004]["low"])
        self.assertTrue(plan["items"][2000004]["safe"])
        self.assertTrue(plan["safe_to_resume"])

    def test_supply_plan_tracks_ten_return_scrolls_without_changing_core_safety(self) -> None:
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
            "items": [
                {"item_id": 2000002, "quantity": 400, "inventory_type": 2},
                {"item_id": 2000006, "quantity": 400, "inventory_type": 2},
                {"item_id": 2030000, "quantity": 7, "inventory_type": 2},
            ],
            "equipped": [{"slot": -11, "item_id": 1302000}],
            "capacities": {"2": 24},
        }
        selected = {
            "hp": {"item_id": 2000002, "name": "hp", "stack_max": 100},
            "mp": {"item_id": 2000006, "name": "mp", "stack_max": 100},
        }
        scroll = {"item_id": 2030000, "name": "回城卷轴", "stack_max": 100}
        with (
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(
                bot_supply,
                "nearest_potion_shop",
                return_value=(1, {"npc": "shop", "selected": selected, "return_scroll": scroll}),
            ),
        ):
            plan = bot_supply.supply_plan("dev/test")
        self.assertTrue(plan["complete"])
        self.assertTrue(plan["safe_to_resume"])
        self.assertEqual(10, plan["return_scroll"]["target"])
        self.assertEqual(7, plan["return_scroll"]["have"])
        self.assertEqual(3, plan["return_scroll"]["gap"])
        self.assertTrue(plan["return_scroll"]["shop_available"])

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

    def test_ammo_requirement_uses_equipped_weapon_not_carried_weapons(self) -> None:
        for weapon_id, expected in (
            (1452000, "bow"),
            (1462000, "crossbow"),
            (1472000, "throwing_star"),
            (1492000, "bullet"),
            (1322005, None),
        ):
            with self.subTest(weapon_id=weapon_id):
                self.assertEqual(
                    expected,
                    bot_supply.ammo_requirement([{"slot": -11, "item_id": weapon_id}, {"slot": 1, "item_id": 1452000}]),
                )
        self.assertIsNone(bot_supply.ammo_requirement([]))
        with self.assertRaisesRegex(SystemExit, "观察不唯一"):
            bot_supply.ammo_requirement([{"slot": -11, "item_id": 1452000}] * 2)
        with self.assertRaisesRegex(SystemExit, "武器未知"):
            bot_supply.ammo_requirement([{"slot": -11, "item_id": None}])

    def test_supply_can_plan_potions_for_rechargeable_equipment_without_clearing_resume_gate(self) -> None:
        character = {
            "id": 7,
            "job": None,
            "level": 12,
            "hp": 300,
            "max_hp": 400,
            "mp": 100,
            "max_mp": 200,
            "mesos": 1000,
            "map_id": 1,
        }
        inventory = {
            "equipped": [{"slot": -11, "item_id": 1472061, "equipment": {"ordinary": True}}],
            "items": [],
            "capacities": {"2": 24},
        }
        shops = [shop_fixture(1, npc_id=11, items=(2000002, 2000006, 2070000))]

        def facts(_workbench: str, item_id: int) -> dict[str, object]:
            return {
                "item_id": item_id,
                "stack_max": 100,
                "stack_max_explicit": True,
                "info": {},
                "recovery": {
                    "hp": 250 if item_id == 2000002 else 0,
                    "mp": 150 if item_id == 2000006 else 0,
                    "hpR": 0,
                    "mpR": 0,
                },
            }

        with (
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "item_facts", side_effect=facts),
        ):
            plan = bot_supply.supply_plan("dev/test")
            self.assertEqual({"2000002": 400, "2000006": 400}, plan["gaps"])
            inventory["items"] = [{"item_id": item_id, "quantity": 400} for item_id in (2000002, 2000006)]
            after = bot_supply.supply_plan("dev/test")
            self.assertEqual({"2000002": 0, "2000006": 0}, after["gaps"])
            self.assertEqual("飞镖", after["unfulfilled_ammo"])
            self.assertFalse(after["complete"])
            self.assertFalse(after["safe_to_resume"])
            with (
                tempfile.TemporaryDirectory() as directory,
                patch.object(bot_supply, "sell_ready_equipment", return_value={"ready": []}),
                patch.object(bot_supply, "bot_directory", return_value=Path(directory)),
                patch.object(bot_supply, "open_shop") as shop,
            ):
                supply_config = Path(directory) / "supply.conf"
                supply_config.write_text("arrow_item=2070000\narrow_low=100\n")
                (Path(directory) / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
                report = bot_supply.restock("dev/test")
                self.assertEqual("partial_unsafe", report["status"])
                rendered = supply_config.read_text()
                self.assertIn("version=2\n", rendered)
                self.assertIn("weapon_category=147\n", rendered)
                self.assertIn("red_item=2000002\n", rendered)
                self.assertNotIn("arrow_item=", rendered)
                self.assertNotIn("arrow_target=", rendered)
                shop.assert_not_called()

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

    def test_equipment_preview_is_unknown_and_apply_uses_automatic_policy(self) -> None:
        items = [{"item_id": 1060013, "slot": 1, "quantity": 1, "inventory_type": 1}]
        with (
            patch.object(bot_supply, "read_items", return_value=items),
            patch.object(bot_supply, "sell") as sell,
            patch.object(bot_supply, "cleanup_inventory", return_value={"status": "policy"}) as cleanup,
        ):
            preview = bot_supply.do_junk("dev/test", True, True)
            self.assertEqual([], preview["candidates"])
            self.assertEqual("instance_attributes_unavailable", preview["equipment_unknown"][0]["reason"])
            self.assertEqual({"status": "policy"}, bot_supply.do_junk("dev/test", False, True))
            self.assertEqual(frozenset(), cleanup.call_args.args[1].item_ids)
            self.assertFalse(cleanup.call_args.args[2])
            sell.assert_not_called()

    def test_junk_without_explicit_targets_runs_the_protection_policy(self) -> None:
        with patch.object(bot_supply, "cleanup_inventory", return_value={"status": "policy"}) as cleanup:
            self.assertEqual({"status": "policy"}, bot_supply.do_junk("dev/test", False, False))
            policy = cleanup.call_args.args[1]
            self.assertEqual(frozenset(), policy.item_ids)
            self.assertEqual(bot_supply.CLEANUP_MAX_COUNT, policy.max_count)
            self.assertEqual(bot_supply.CLEANUP_MAX_PROCEEDS, policy.max_proceeds)

    def test_junk_find_shop_dry_run_previews_policy_and_index_without_client_actions(self) -> None:
        preview = {"candidates": [{"item_id": 4000999, "slot": 1}], "kept": []}
        buyer = shop_fixture(2, shop_id=20, npc_id=200, items=(2000002,), buy_types=(4,))
        with (
            tempfile.TemporaryDirectory() as directory,
            indexed_shops(buyer),
            patch.object(bot_supply, "bot_directory", return_value=Path(directory)),
            patch.object(bot_supply, "cleanup_inventory", return_value=preview) as cleanup,
            patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
            patch.object(bot_supply, "route_legs", return_value=[{}]),
            patch.object(bot_supply, "cli_json") as status,
            patch.object(bot_supply, "read_shop") as window,
            patch.object(bot_supply, "travel") as travel,
            patch.object(bot_supply, "open_shop") as opened,
            patch.object(bot_supply, "close_shop") as closed,
        ):
            report = bot_supply.do_junk("dev/test", True, False, find_shop=True)
        policy = cleanup.call_args.args[1]
        self.assertEqual(frozenset(), policy.item_ids)
        self.assertEqual(bot_supply.CLEANUP_MAX_COUNT, policy.max_count)
        self.assertEqual(
            {"shop_id": 20, "map_id": 2, "npc_id": 200, "legs": [{}]},
            report["destination"],
        )
        status.assert_called_once_with("dev/test", "inspect", "scene")
        window.assert_not_called()
        travel.assert_not_called()
        opened.assert_not_called()
        closed.assert_not_called()

    def test_junk_find_shop_apply_checks_idle_window_and_keeps_unknown_sale_open(self) -> None:
        preview = {
            "candidates": [{"item_id": 1302007, "slot": 1}, {"item_id": 4000999, "slot": 2}],
            "kept": [],
        }
        categories = {1, 4}
        for destination in (1, 2):
            with self.subTest(destination=destination), tempfile.TemporaryDirectory() as directory:
                buyer = shop_fixture(
                    destination,
                    shop_id=20,
                    npc_id=200,
                    items=(2000002,),
                    buy_types=(1, 4),
                )
                steps = []

                def cleanup(_workbench, _policy, dry_run, **kwargs):
                    if dry_run:
                        return preview
                    self.assertEqual(200, kwargs["expected_npc"])
                    self.assertEqual(categories, kwargs["accepted_types"])
                    steps.append("cleanup")
                    return {"candidates": preview["candidates"], "results": [{"completed": True}]}

                with (
                    indexed_shops(buyer),
                    patch.object(bot_supply, "bot_directory", return_value=Path(directory)),
                    patch.object(bot_supply, "cleanup_inventory", side_effect=cleanup),
                    patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                    patch.object(bot_supply, "route_legs", return_value=[{}] if destination != 1 else []) as route,
                    patch.object(bot_supply, "cli_json", return_value={"scripts": [], "held_keys": []}) as status,
                    patch.object(bot_supply, "read_shop", return_value={"open": False}) as window,
                    patch.object(bot_supply, "travel", side_effect=lambda *_: steps.append("travel")) as travel,
                    patch.object(bot_supply, "open_shop", side_effect=lambda *_: steps.append("open")) as opened,
                    patch.object(bot_supply, "close_shop", side_effect=lambda *_: steps.append("close")) as closed,
                ):
                    report = bot_supply.do_junk("dev/test", False, False, find_shop=True)
                self.assertEqual(
                    {1: ["open", "cleanup", "close"], 2: ["travel", "open", "cleanup", "close"]}[destination], steps
                )
                self.assertEqual(
                    [("dev/test", "inspect", "scene"), ("dev/test", "script", "status")],
                    [call.args for call in status.call_args_list],
                )
                window.assert_called_once_with("dev/test")
                opened.assert_called_once_with("dev/test", 200, destination)
                closed.assert_called_once_with("dev/test")
                if destination == 1:
                    route.assert_not_called()
                    travel.assert_not_called()
                else:
                    route.assert_called_once_with("dev/test", 1, 2)
                    travel.assert_called_once_with("dev/test", 2, 240)

        with tempfile.TemporaryDirectory() as directory:
            selected = shop_fixture(2, shop_id=20, npc_id=200, buy_types=(1, 4))
            fallback = shop_fixture(3, shop_id=30, npc_id=300, buy_types=(1, 4))
            steps = []

            def unknown_cleanup(_workbench, _policy, dry_run, **kwargs):
                if dry_run:
                    return preview
                self.assertEqual(200, kwargs["expected_npc"])
                self.assertEqual(categories, kwargs["accepted_types"])
                steps.append("cleanup_unknown")
                raise bot_supply.CleanupUnconfirmed("待核对")

            with (
                indexed_shops(selected, fallback),
                patch.object(bot_supply, "bot_directory", return_value=Path(directory)),
                patch.object(bot_supply, "cleanup_inventory", side_effect=unknown_cleanup),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] if goal == 2 else [{}, {}]),
                patch.object(bot_supply, "cli_json", return_value={"scripts": [], "held_keys": []}),
                patch.object(bot_supply, "read_shop", return_value={"open": False}),
                patch.object(bot_supply, "travel", side_effect=lambda *_: steps.append("travel")) as travel,
                patch.object(bot_supply, "open_shop", side_effect=lambda *_: steps.append("open")) as opened,
                patch.object(bot_supply, "close_shop") as closed,
            ):
                with self.assertRaisesRegex(bot_supply.CleanupUnconfirmed, "待核对"):
                    bot_supply.do_junk("dev/test", False, False, find_shop=True)
            self.assertEqual(["travel", "open", "cleanup_unknown"], steps)
            travel.assert_called_once_with("dev/test", 2, 240)
            opened.assert_called_once_with("dev/test", 200, 2)
            closed.assert_not_called()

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
        shops = [
            shop_fixture(2, name="near", items=(2000002, 2060000)),
            shop_fixture(3, name="complete", items=(2000002, 2000006, 2060000, 2030000)),
        ]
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
            2030000: {
                "item_id": 2030000,
                "name": "return scroll",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 0, "mpR": 0},
            },
        }
        with (
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] if goal == 2 else [{}, {}]),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("live/hero", character, inventory)
        self.assertEqual(3, shop_map)
        self.assertEqual("complete", shop["npc"])
        self.assertEqual(2000002, shop["selected"]["hp"]["item_id"])
        self.assertEqual(2030000, shop["return_scroll"]["item_id"])

    def test_nearest_shop_selects_only_configured_safe_destinations(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        shops = [
            shop_fixture(2, name="near-unsafe"),
            shop_fixture(3, name="far-safe"),
        ]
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
        }
        with (
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] if goal == 2 else [{}, {}]),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory, {3})
        self.assertEqual(3, shop_map)
        self.assertEqual("far-safe", shop["npc"])

    def test_crossbow_shop_prefers_stronger_compatible_bolts(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 322}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1462000}], "capacities": {"2": 24}}
        shops = [shop_fixture(1, items=(2000002, 2000006, 2060000, 2061000, 2061001))]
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
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            _, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(2061001, shop["selected"]["ammo"]["item_id"])

    def test_ammo_selection_rejects_implicit_stack_fallback(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 312}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1452000}], "capacities": {"2": 24}}
        shops = [shop_fixture(1, items=(2000002, 2000006, 2060000))]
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
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            with self.assertRaisesRegex(SystemExit, "显式提供"):
                bot_supply.nearest_potion_shop("dev/test", character, inventory)

    def test_potion_selection_accepts_exact_half_and_rejects_less(self) -> None:
        character = {"map_id": 1, "max_hp": 501, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        shops = [shop_fixture(1, items=(2000001, 2000002, 2000003))]
        facts = {
            2000001: {
                "item_id": 2000001,
                "name": "low",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 250, "mp": 0, "hpR": 0, "mpR": 0},
            },
            2000002: {
                "item_id": 2000002,
                "name": "exact",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 0, "hpR": 50, "mpR": 0},
            },
            2000003: {
                "item_id": 2000003,
                "name": "mp",
                "stack_max": 100,
                "info": {},
                "recovery": {"hp": 0, "mp": 150, "hpR": 0, "mpR": 0},
            },
        }
        with (
            indexed_shops(*shops),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=lambda _, item_id: facts[item_id]),
        ):
            _, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(2000002, shop["selected"]["hp"]["item_id"])
        self.assertEqual(250.5, shop["selected"]["hp"]["recovery_value"])

    def test_nearest_shop_prefers_one_portal_kerning_in02_over_twelve_portals(self) -> None:
        current = 103000000
        character = {"map_id": current, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        kerning_in02 = shop_fixture(
            103000002,
            shop_id=42,
            npc_id=1051002,
            name="废弃都市 in02",
            point=(-297, -79),
        )
        long_route = shop_fixture(100000102, shop_id=43, npc_id=1011100, name="长路线")

        def route(_workbench, source, goal):
            self.assertEqual(current, source)
            return [
                {"portal_at": [[index * 10, 0]], "receiver_at": [[index * 10, 0]]}
                for index in range(1 if goal == kerning_in02.map_id else 12)
            ]

        with (
            indexed_shops(long_route, kerning_in02),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(current, -500, -79)),
            patch.object(bot_supply, "item_facts", side_effect=potion_facts),
            patch.object(bot_supply, "route_legs", side_effect=route),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(kerning_in02.map_id, shop_map)
        self.assertEqual(1, shop["route_evidence"]["outbound_portals"])

    def test_near_shop_need_only_sell_actual_gaps(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        mana = {"inventory_type": 2, "item_id": 2000006, "quantity": 400}
        inventory = {"items": [mana], "equipped": [], "capacities": {"2": 24}}
        health_only = shop_fixture(2, items=(2000002,))
        full = shop_fixture(3, items=(2000002, 2000006))
        with (
            indexed_shops(health_only, full),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=potion_facts),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] * (goal - 1)),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
            self.assertEqual(2, shop_map)
            self.assertEqual(2000006, shop["selected"]["mp"]["item_id"])
            mana["quantity"] = 399
            self.assertEqual(3, bot_supply.nearest_potion_shop("dev/test", character, inventory)[0])

    def test_nearest_shop_uses_scene_geometry_as_same_portal_count_lower_bound(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        farther = shop_fixture(2, name="farther", point=(100, 0))
        nearer = shop_fixture(3, name="nearer", point=(10, 0))
        routes = {
            2: [{"portal_at": [[100, 0]], "receiver_at": [[0, 0]]}],
            3: [{"portal_at": [[10, 0]], "receiver_at": [[0, 0]]}],
        }
        with (
            indexed_shops(farther, nearer),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1, 0, 0)) as scene,
            patch.object(bot_supply, "item_facts", side_effect=potion_facts),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: routes[goal]),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory)
        self.assertEqual(3, shop_map)
        self.assertEqual(20.0, shop["route_evidence"]["outbound_straight_line_lower_bound"])
        scene.assert_called_once_with("dev/test", "inspect", "scene")

    def test_nearest_shop_counts_distinct_outbound_and_return_routes(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        outbound_near = shop_fixture(2, name="outbound-near")
        round_trip_near = shop_fixture(3, name="round-trip-near")
        routes = {
            (1, 2): [{}],
            (2, 9): [{}, {}, {}, {}, {}],
            (1, 3): [{}, {}],
            (3, 9): [{}],
        }
        with (
            indexed_shops(outbound_near, round_trip_near),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=potion_facts),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, source, goal: routes[source, goal]),
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory, resume_map=9)
        self.assertEqual(3, shop_map)
        self.assertEqual(
            {"outbound_portals": 2, "onward_portals": 1, "outbound_straight_line_lower_bound": None},
            shop["route_evidence"],
        )

    def test_nearby_unknown_shop_blocks_the_only_alternative_beyond_one_portal(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        unknown = shop_fixture(2, shop_id=20, name="unknown", items=None)
        known = shop_fixture(3, shop_id=30, name="known")
        with (
            indexed_shops(unknown, known),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=potion_facts),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] if goal == 2 else [{}, {}]),
        ):
            with self.assertRaisesRegex(SystemExit, r"附近店铺资料不完整.*20"):
                bot_supply.nearest_potion_shop("dev/test", character, inventory)

    def test_indexed_shop_can_mix_equipment_goods_and_etc_purchase_category(self) -> None:
        character = {"map_id": 1, "max_hp": 500, "max_mp": 300, "job": 100}
        inventory = {"items": [], "equipped": [{"slot": -11, "item_id": 1302000}], "capacities": {"2": 24}}
        consumables_only = shop_fixture(1, shop_id=10, npc_id=10, name="consumables", buy_types=(1, 2))
        general = shop_fixture(
            1,
            shop_id=11,
            npc_id=11,
            name="general",
            items=(1302007, 2000002, 2000006),
            buy_types=(4,),
        )
        with (
            indexed_shops(consumables_only, general),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "item_facts", side_effect=potion_facts) as facts,
        ):
            shop_map, shop = bot_supply.nearest_potion_shop("dev/test", character, inventory, prefer_general=True)
        self.assertEqual(1, shop_map)
        self.assertEqual(11, shop["shop_id"])
        self.assertEqual([2000002, 2000006], [call.args[1] for call in facts.call_args_list])

    def test_sale_shop_uses_purchase_categories_not_the_goods_list(self) -> None:
        buyer = shop_fixture(2, shop_id=20, items=(2000002,), buy_types=(1, 4))
        with (
            indexed_shops(buyer),
            patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "route_legs", return_value=[{}]),
        ):
            selected, legs = bot_supply.sale_shop("dev/test", {4})
        self.assertEqual(buyer, selected)
        self.assertEqual([{}], legs)
        self.assertNotIn(4000999, buyer.items)

    def test_sale_shop_stops_for_nearby_unknown_when_only_known_buyer_is_over_one_portal(self) -> None:
        unknown = shop_fixture(2, shop_id=20, buy_status="unknown", buy_types=None)
        known = shop_fixture(3, shop_id=30, buy_types=(4,))
        with (
            indexed_shops(unknown, known),
            patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
            patch.object(bot_supply, "cli_json", return_value=observed_scene(1)),
            patch.object(bot_supply, "route_legs", side_effect=lambda _, __, goal: [{}] if goal == 2 else [{}, {}]),
        ):
            with self.assertRaisesRegex(SystemExit, r"附近店铺收购条件未知.*20"):
                bot_supply.sale_shop("dev/test", {4})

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
            "shop_map": 2,
            "shop": "shop",
            "gaps": {},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"low": 100}},
            "return_scroll": {
                "item_id": 2030000,
                "stack_max": 100,
                "target": 10,
                "have": 7,
                "gap": 3,
                "shop_available": True,
            },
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
                patch.object(bot_supply, "travel") as travel,
                patch.object(bot_supply, "open_shop") as opened,
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("complete", report["status"])
        self.assertEqual(0, report["return_scroll_buy"])
        sync.assert_called_once_with("dev/test", plan)
        travel.assert_not_called()
        opened.assert_not_called()

    def test_restock_uses_remaining_limits_to_fill_return_scroll_reserve(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "shop_npc_id": 101,
            "gaps": {"2000002": 2},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"stack_max": 100}},
            "return_scroll": {
                "item_id": 2030000,
                "name": "回城卷轴",
                "stack_max": 100,
                "target": 10,
                "have": 7,
                "gap": 3,
                "shop_available": True,
            },
            "complete": False,
            "safe_to_resume": True,
        }
        after = {
            **before,
            "gaps": {"2000002": 0},
            "complete": True,
            "return_scroll": {**before["return_scroll"], "have": 10, "gap": 0},
        }
        inventory_before = {"items": [], "equipped": [], "capacities": {"2": 24}}
        inventory_after_core = {
            "items": [
                {"item_id": 2000002, "quantity": 2, "inventory_type": 2},
                {"item_id": 2030000, "quantity": 7, "inventory_type": 2},
            ],
            "equipped": [],
            "capacities": {"2": 24},
        }
        preview = {"ready": [], "dry_run": True, "results": []}
        applied = {"ready": [], "dry_run": False, "results": []}
        core_receipt = {
            "completed": True,
            "item_id": 2000002,
            "count": 2,
            "quantity_before": 0,
            "quantity_after": 2,
            "mesos_before": 1500,
            "mesos_after": 1300,
        }
        scroll_receipt = {
            "completed": True,
            "item_id": 2030000,
            "count": 3,
            "quantity_before": 7,
            "quantity_after": 10,
            "mesos_before": 1300,
            "mesos_after": 100,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "sell_ready_equipment", side_effect=[preview, applied]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={
                        "buy_items": [
                            {"item_id": 2000002, "unit_price": 100, "bundle_quantity": 1},
                            {"item_id": 2030000, "unit_price": 400, "bundle_quantity": 1},
                        ]
                    },
                ),
                patch.object(bot_supply, "read_character", side_effect=[{"mesos": 1500}, {"mesos": 1300}]),
                patch.object(bot_supply, "read_inventory", side_effect=[inventory_before, inventory_after_core]),
                patch.object(bot_supply, "buy", side_effect=[core_receipt, scroll_receipt]) as buy,
                patch.object(bot_supply, "sync_supply_configs"),
            ):
                report = bot_supply.restock("dev/test", False, max_cost=1400, max_count=100)
        self.assertEqual({2000002: 2}, report["planned_buy"])
        self.assertEqual(3, report["planned_return_scroll"])
        self.assertEqual("complete", report["return_scroll_status"])
        self.assertEqual("complete", report["status"])
        self.assertEqual([2000002, 2030000], [call.args[1] for call in buy.call_args_list])

    def test_restock_does_not_use_core_exhausted_limits_for_return_scroll(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "shop_npc_id": 101,
            "gaps": {"2000002": 2},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"stack_max": 100}},
            "return_scroll": {
                "item_id": 2030000,
                "name": "回城卷轴",
                "stack_max": 100,
                "target": 10,
                "have": 7,
                "gap": 3,
                "shop_available": True,
            },
            "complete": False,
            "safe_to_resume": True,
        }
        after = {**before, "gaps": {"2000002": 0}, "complete": True}
        preview = {"ready": [], "dry_run": True, "results": []}
        applied = {"ready": [], "dry_run": False, "results": []}
        receipt = {
            "completed": True,
            "item_id": 2000002,
            "count": 2,
            "quantity_before": 0,
            "quantity_after": 2,
            "mesos_before": 1000,
            "mesos_after": 800,
        }
        offers = {
            "buy_items": [
                {"item_id": 2000002, "unit_price": 100, "bundle_quantity": 1},
                {"item_id": 2030000, "unit_price": 400, "bundle_quantity": 1},
            ]
        }
        for label, max_cost, max_count, capacity in (
            ("budget", 200, 100, 24),
            ("count", 5000, 2, 24),
            ("slots", 5000, 100, 1),
        ):
            with self.subTest(limit=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
                inventory_before = {"items": [], "equipped": [], "capacities": {"2": capacity}}
                inventory_after_core = {
                    "items": [{"item_id": 2000002, "quantity": 2, "inventory_type": 2}],
                    "equipped": [],
                    "capacities": {"2": capacity},
                }
                with (
                    patch.object(bot_supply, "REPO_ROOT", root),
                    patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                    patch.object(bot_supply, "junk_list", return_value=[]),
                    patch.object(bot_supply, "sell_ready_equipment", side_effect=[preview, applied]),
                    patch.object(bot_supply, "open_shop"),
                    patch.object(bot_supply, "close_shop"),
                    patch.object(bot_supply, "read_shop", return_value=offers),
                    patch.object(bot_supply, "read_character", side_effect=[{"mesos": 1000}, {"mesos": 800}]),
                    patch.object(bot_supply, "read_inventory", side_effect=[inventory_before, inventory_after_core]),
                    patch.object(bot_supply, "buy", return_value=receipt) as buy,
                    patch.object(bot_supply, "sync_supply_configs"),
                ):
                    report = bot_supply.restock("dev/test", False, max_cost=max_cost, max_count=max_count)
            self.assertEqual("insufficient_remaining_limits", report["return_scroll_status"])
            self.assertEqual(0, report["planned_return_scroll"])
            buy.assert_called_once_with("dev/test", 2000002, 2)

    def test_restock_buys_core_when_runtime_shop_does_not_offer_return_scroll(self) -> None:
        before = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "shop_npc_id": 101,
            "gaps": {"2000002": 2},
            "roles": {"hp": {"item_id": 2000002}},
            "items": {2000002: {"stack_max": 100}},
            "return_scroll": {
                "item_id": 2030000,
                "name": "回城卷轴",
                "stack_max": 100,
                "target": 10,
                "have": 7,
                "gap": 3,
                "shop_available": True,
            },
            "complete": False,
            "safe_to_resume": True,
        }
        after = {**before, "gaps": {"2000002": 0}, "complete": True}
        preview = {"ready": [], "dry_run": True, "results": []}
        applied = {"ready": [], "dry_run": False, "results": []}
        receipt = {
            "completed": True,
            "item_id": 2000002,
            "count": 2,
            "quantity_before": 0,
            "quantity_after": 2,
            "mesos_before": 1000,
            "mesos_after": 800,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", side_effect=[before, after]),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "sell_ready_equipment", side_effect=[preview, applied]),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(
                    bot_supply,
                    "read_shop",
                    return_value={"buy_items": [{"item_id": 2000002, "unit_price": 100, "bundle_quantity": 1}]},
                ),
                patch.object(bot_supply, "read_character", return_value={"mesos": 1000}),
                patch.object(
                    bot_supply,
                    "read_inventory",
                    return_value={"items": [], "equipped": [], "capacities": {"2": 24}},
                ),
                patch.object(bot_supply, "buy", return_value=receipt) as buy,
                patch.object(bot_supply, "sync_supply_configs"),
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("unavailable_at_runtime", report["return_scroll_status"])
        self.assertEqual("complete", report["status"])
        buy.assert_called_once_with("dev/test", 2000002, 2)

    def test_restock_consumes_ready_equipment_proofs_in_open_shop_window(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "shop",
            "shop_npc_id": 101,
            "gaps": {},
            "roles": {},
            "items": {},
            "complete": True,
            "safe_to_resume": True,
        }
        preview = {"ready": ["equipment-00000001"], "dry_run": True, "results": []}
        applied = {
            "ready": ["equipment-00000001"],
            "dry_run": False,
            "results": [{"proof_id": "equipment-00000001", "receipt": {"completed": True}}],
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "sell_ready_equipment", side_effect=[preview, applied]) as sales,
                patch.object(bot_supply, "open_shop") as opened,
                patch.object(bot_supply, "close_shop") as closed,
                patch.object(bot_supply, "read_shop", return_value={"buy_items": []}),
                patch.object(bot_supply, "read_character", return_value={"mesos": 100}),
                patch.object(bot_supply, "sync_supply_configs"),
            ):
                report = bot_supply.restock("dev/test", False)
        self.assertEqual("complete", report["status"])
        self.assertEqual(applied, report["equipment_sales"])
        self.assertEqual([False, True], [call.args[1] for call in sales.call_args_list])
        opened.assert_called_once_with("dev/test", 101, 1)
        closed.assert_called_once_with("dev/test")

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
            "character_id": 7,
            "max_hp": 501,
            "max_mp": 399,
            "weapon_category": 0,
            "roles": {
                "hp": {"item_id": 2000002, "target": 400},
                "mp": {"item_id": 2000006, "target": 400},
                "ammo": {"item_id": 2061000, "target": 8000},
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "config.conf").write_text("attack_mode=ranged\nhp_item=1\nhp_item=2\n")
            (bot_dir / "plan.conf").write_text("hunt_map=200\nsafe_map=100\n")
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(
                    bot_supply,
                    "read_character",
                    return_value={"id": 7, "max_hp": 501, "max_mp": 399},
                ),
                patch.object(
                    bot_supply,
                    "read_inventory",
                    return_value={"items": [], "equipped": [], "capacities": {"2": 24}},
                ),
            ):
                bot_supply.sync_supply_configs("dev/test", plan)
            config = (bot_dir / "config.conf").read_text()
            supply = (bot_dir / "supply.conf").read_text()
        self.assertIn("attack_mode=ranged", config)
        self.assertEqual(1, config.count("hp_item=2000002"))
        self.assertIn("mp_item=2000006", config)
        self.assertIn("ammo_item_id=2061000", config)
        self.assertEqual(
            supply,
            "version=2\n"
            "character_id=7\n"
            "max_hp=501\n"
            "max_mp=399\n"
            "hunt_map=200\n"
            "safe_map=100\n"
            "plan_revision=0\n"
            "weapon_category=0\n"
            "red_item=2000002\n"
            "red_target=400\n"
            "blue_item=2000006\n"
            "blue_target=400\n",
        )

    def test_supply_config_v2_keeps_revision_literal_and_only_serializes_real_arrows(self) -> None:
        base = {
            "character_id": 7,
            "max_hp": 501,
            "max_mp": 399,
            "roles": {
                "hp": {"item_id": 2000002, "target": 400},
                "mp": {"item_id": 2000006, "target": 400},
                "ammo": {"item_id": 2060000, "target": 8000},
            },
        }
        revision = "123456789012345678901234567890"
        bow = bot_supply.supply_config_text(
            {**base, "weapon_category": 145},
            hunt_map=200,
            safe_map=100,
            plan_revision=revision,
        )
        self.assertIn(f"plan_revision={revision}\n", bow)
        self.assertIn("weapon_category=145\n", bow)
        self.assertTrue(bow.endswith("arrow_item=2060000\narrow_target=8000\n"))
        crossbow = bot_supply.supply_config_text(
            {**base, "weapon_category": 146}, hunt_map=200, safe_map=100, plan_revision=revision
        )
        self.assertTrue(crossbow.endswith("arrow_item=2060000\narrow_target=8000\n"))
        for category in (147, 149, 0):
            with self.subTest(category=category):
                rendered = bot_supply.supply_config_text(
                    {**base, "weapon_category": category},
                    hunt_map=200,
                    safe_map=100,
                    plan_revision=revision,
                )
                self.assertNotIn("arrow_item=", rendered)
                self.assertNotIn("arrow_target=", rendered)

    def test_sync_supply_configs_rejects_changed_character_or_weapon_identity(self) -> None:
        plan = {
            "character_id": 7,
            "max_hp": 501,
            "max_mp": 399,
            "weapon_category": 145,
            "roles": {
                "hp": {"item_id": 2000002, "target": 400},
                "mp": {"item_id": 2000006, "target": 400},
                "ammo": {"item_id": 2060000, "target": 8000},
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("hunt_map=200\nsafe_map=100\nplan_revision=9\n")
            (bot_dir / "config.conf").write_text("hp_item=old\n")
            (bot_dir / "supply.conf").write_text("old supply\n")
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(
                    bot_supply,
                    "read_character",
                    return_value={"id": 8, "max_hp": 501, "max_mp": 399},
                ),
                patch.object(
                    bot_supply,
                    "read_inventory",
                    return_value={
                        "items": [],
                        "equipped": [
                            {
                                "slot": -11,
                                "item_id": 1452000,
                                "equipment": {"ordinary": True},
                            }
                        ],
                        "capacities": {"2": 24},
                    },
                ),
            ):
                with self.assertRaisesRegex(SystemExit, "身份已变化"):
                    bot_supply.sync_supply_configs("dev/test", plan)
            self.assertEqual("hp_item=old\n", (bot_dir / "config.conf").read_text())
            self.assertEqual("old supply\n", (bot_dir / "supply.conf").read_text())

    def test_standalone_restock_without_map_bindings_updates_active_items_only(self) -> None:
        plan = {
            "character_id": 7,
            "max_hp": 501,
            "max_mp": 399,
            "weapon_category": 0,
            "shop_map": 1,
            "shop": "shop",
            "map_id": 1,
            "gaps": {"2000002": 0, "2000006": 0},
            "return_scroll": {"gap": 0, "shop_available": False},
            "unfulfilled_ammo": None,
            "roles": {
                "hp": {"item_id": 2000002, "target": 400},
                "mp": {"item_id": 2000006, "target": 400},
            },
        }
        with tempfile.TemporaryDirectory() as directory:
            bot_dir = Path(directory)
            (bot_dir / "config.conf").write_text("hp_item=old\nmp_item=old\n")
            (bot_dir / "supply.conf").write_text("old supply\n")
            with (
                patch.object(bot_supply, "bot_directory", return_value=bot_dir),
                patch.object(bot_supply, "supply_plan", return_value=plan),
                patch.object(bot_supply, "junk_list", return_value=[]),
                patch.object(bot_supply, "sell_ready_equipment", return_value={"ready": []}),
                patch.object(
                    bot_supply,
                    "read_character",
                    return_value={"id": 7, "max_hp": 501, "max_mp": 399},
                ),
                patch.object(
                    bot_supply,
                    "read_inventory",
                    return_value={"items": [], "equipped": [], "capacities": {"2": 24}},
                ),
            ):
                report = bot_supply.restock("dev/test")
                self.assertEqual("complete", report["status"])
                self.assertEqual("hp_item=2000002\nmp_item=2000006\n", (bot_dir / "config.conf").read_text())
                self.assertEqual("old supply\n", (bot_dir / "supply.conf").read_text())
                (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=invalid\n")
                with self.assertRaisesRegex(SystemExit, "safe_map 非法或不唯一；补给未配置"):
                    bot_supply.publish_supply_plan("dev/test", plan)
                self.assertEqual("old supply\n", (bot_dir / "supply.conf").read_text())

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
        self.assertEqual(str(bot_supply.IMAGE_BOT_ROOT / "legacy" / "supply_travel.lua"), workbench.call_args.args[3])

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

    def test_supervisor_observes_v2_scoped_handoff_without_redispatch(self) -> None:
        handoff_id = "c" * 32 + "-9"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "state.json").write_text(json.dumps({"session_id": "active"}))
            events = [
                {
                    "type": "supply/low",
                    "data": {"version": 2, "session_id": "active", "handoff_id": handoff_id},
                },
                {
                    "type": "supply/retreat",
                    "data": {
                        "version": 2,
                        "session_id": "active",
                        "handoff_id": handoff_id,
                        "automatic": True,
                        "reason": "low",
                        "result": "arrived",
                        "handoff_mode": "scoped",
                    },
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            (bot_dir / f"supply-cycle-{handoff_id}.json").write_text(
                json.dumps({"status": "resume_requested", "handoff_id": handoff_id})
            )
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "supply_cycle") as cycle,
                patch.object(bot_supply.time, "sleep", side_effect=KeyboardInterrupt),
                patch("builtins.print") as printed,
            ):
                with self.assertRaises(KeyboardInterrupt):
                    bot_supply.supervise("dev/test", True)
            cycle.assert_not_called()
            self.assertEqual(2, printed.call_count)
            arrived = json.loads(printed.call_args_list[0].args[0])
            final = json.loads(printed.call_args_list[1].args[0])
            self.assertEqual("scoped_arrived", arrived["status"])
            self.assertEqual("resume_requested", final["status"])

    def test_planned_route_accepts_world_map_route_without_manual_legs(self) -> None:
        route = {"from": 1, "goal": 3, "legs": [{"map": 1, "portal": "a"}, {"map": 2, "portal": "b"}]}
        result = subprocess.CompletedProcess([], 0, json.dumps(route), "")
        with patch.object(bot_supply.subprocess, "run", return_value=result):
            self.assertEqual(route, bot_supply.planned_route("dev/test", 1, 3))

    def test_cycle_rejects_unregistered_equipment_shop_before_movement(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "supply_host.json").write_text(
                json.dumps(
                    {
                        "equipment_enabled": True,
                        "equipment_shops": [{"map_id": 1, "npc_id": 999, "items": [1302007]}],
                    }
                )
            )
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                indexed_shops(shop_fixture(1, npc_id=100, items=(1302007,))),
            ):
                with self.assertRaisesRegex(SystemExit, "缺少唯一有效索引"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertFalse((bot_dir / "supply-cycle-session1.json").exists())

    def test_cycle_derives_destinations_and_confirms_stop(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            with patch.object(bot_supply, "REPO_ROOT", root):
                with self.assertRaisesRegex(SystemExit, "角色计划缺少唯一 hunt_map"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
                (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
                with self.assertRaisesRegex(SystemExit, "未确认同一会话的补给交接或撤退到达事件"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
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

    def test_cycle_manual_handoff_without_low_watermark_still_proves_identity_and_release(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            command = {"session_id": "session1", "request_id": "req", "result": "retreat"}
            arrival = {
                "session_id": "session1",
                "request_id": "req",
                "reason": "manual",
                "result": "arrived",
                "character_id": 42,
                "survival_session_id": "guard",
                "map_id": 1,
                "goal": 1,
            }
            status = {
                "script": {
                    "id": "session1",
                    "status": "completed",
                    "return_reason": "supply_handoff",
                    "control_released": True,
                },
                "scripts": [],
                "held_keys": [],
            }
            character = {"map_id": 1, "id": 42, "hp": 99}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value=character),
                patch.object(bot_supply, "planned_route") as route,
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}) as plan,
            ):
                for modifications, keys, current_id, map_id, expected in (
                    ({"request_id": "other"}, [], 42, 1, "补给交接或撤退到达"),
                    ({}, ["left"], 42, 1, "确认放键"),
                    ({}, [], 43, 1, "同一存活角色"),
                    ({"map_id": 100000102, "goal": 100000102}, [], 42, 100000102, "交接安全地图"),
                    ({}, [], 42, 1, None),
                ):
                    with self.subTest(expected=expected):
                        events = (("supply/command", command), ("supply/retreat", {**arrival, **modifications}))
                        (bot_dir / "events.jsonl").write_text(
                            "".join(json.dumps({"type": kind, "data": data}) + "\n" for kind, data in events)
                        )
                        status["held_keys"] = keys
                        character.update(id=current_id, map_id=map_id)
                        if expected:
                            with self.assertRaisesRegex(SystemExit, expected):
                                bot_supply.supply_cycle("dev/test", "session1", False, 0)
                            plan.assert_not_called()
                            route.assert_not_called()
                        else:
                            self.assertEqual(1, bot_supply.supply_cycle("dev/test", "session1", False, 0)["town"])
                            plan.assert_called_once()
                            route.assert_called_once_with("dev/test", 1, 2)
                plan.reset_mock()
                for unrelated in (False, True):
                    active = {
                        **status,
                        "scripts": [{"id": "other" if unrelated else "guard", "status": "running"}],
                        "held_keys": ["use_item"],
                    }
                    with (
                        self.subTest(unrelated=unrelated),
                        patch.object(bot_supply, "cli_json", side_effect=[active, status]) as check,
                        patch.object(bot_supply.time, "sleep"),
                    ):
                        if unrelated:
                            with self.assertRaisesRegex(SystemExit, "其他活动脚本"):
                                bot_supply.supply_cycle("dev/test", "session1", False, 1)
                            check.assert_called_once()
                        else:
                            self.assertEqual(1, bot_supply.supply_cycle("dev/test", "session1", False, 1)["town"])
                            self.assertEqual(2, check.call_count)
                plan.assert_called_once()

    def test_cycle_rejects_unreachable_world_map_route_before_start(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1]}))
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
                patch.object(bot_supply, "planned_route", side_effect=SystemExit("world-map 无路线")),
                patch.object(
                    bot_supply.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")
                ) as call,
            ):
                with self.assertRaisesRegex(SystemExit, "world-map 无路线"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
                self.assertEqual(0, call.call_count)  # rejected before transaction and movement
                self.assertFalse((bot_dir / "supply-cycle-session1.json").exists())

    def test_cycle_resumes_with_world_map_route_without_manual_legs(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("hunt_map=3\nsafe_map=1\n")
            events = [
                {
                    "type": "supply/low",
                    "data": {
                        "session_id": "session1",
                        "reason": "low",
                        "map_id": 1,
                        "items": [{"item_id": 2060000, "threshold": 50}],
                    },
                },
                {
                    "type": "supply/retreat",
                    "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            routes = {
                (1, 2): {"from": 1, "goal": 2, "legs": [{"map": 1, "portal": "shop", "x": 10, "y": 20}]},
                (2, 3): {"from": 2, "goal": 3, "legs": [{"map": 2, "portal": "hunt", "x": 30, "y": 40}]},
            }

            def run(command, **_kwargs):
                if str(command[1]).endswith("bot_route.py"):
                    route = routes[(int(command[3]), int(command[4]))]
                    return subprocess.CompletedProcess(command, 0, json.dumps(route), "")
                if str(command[1]).endswith("botctl") and command[2] == "plan":
                    (bot_dir / "route.json").write_text(json.dumps(routes[(2, 3)]))
                return subprocess.CompletedProcess(command, 0, "", "")

            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(
                    bot_supply,
                    "read_character",
                    side_effect=[{"map_id": 1}, {"map_id": 2}, {"map_id": 2}],
                ),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 2}) as supply,
                patch.object(bot_supply, "travel") as traveled,
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}) as restock,
                patch.object(bot_supply.subprocess, "run", side_effect=run) as call,
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertEqual("resume_requested", report["status"])
            supply.assert_called_once()
            self.assertEqual("dev/test", supply.call_args.args[0])
            self.assertIn(1, supply.call_args.args[1])
            traveled.assert_called_once_with("dev/test", 2, 240, route_prepared=True)
            self.assertEqual(2, restock.call_args.kwargs["town_only"])
            botctl = [c.args[0][2] for c in call.call_args_list if str(c.args[0][1]).endswith("botctl")]
            self.assertEqual(["plan", "start", "send"], botctl)
            self.assertEqual(routes[(1, 2)], json.loads((bot_dir / "route.supply.json").read_text()))
            self.assertEqual(
                "resume_requested", json.loads((bot_dir / "supply-cycle-session1.json").read_text())["status"]
            )

    def test_cycle_skips_unreachable_equipment_shop_and_selects_reachable_one(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            config = {
                "safe_towns": [1, 10, 11],
                "equipment_enabled": True,
                "equipment_shops": [
                    {"map_id": 10, "npc_id": 100, "items": [1302007]},
                    {"map_id": 11, "npc_id": 101, "items": [1302007]},
                ],
            }
            (bot_dir / "supply_host.json").write_text(json.dumps(config))
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            events = [
                {
                    "type": "supply/low",
                    "data": {
                        "session_id": "session1",
                        "reason": "low",
                        "items": [{"item_id": 2000002, "threshold": 5}],
                    },
                },
                {
                    "type": "supply/retreat",
                    "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}

            def route(_workbench, start, goal):
                if (start, goal) == (1, 10):
                    raise bot_supply.RoutePlanningError("world-map 无路线")
                return {"from": start, "goal": goal, "legs": [{"map": start, "portal": f"to-{goal}"}]}

            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                indexed_shops(
                    shop_fixture(1),
                    shop_fixture(10, npc_id=100, items=(1302007,)),
                    shop_fixture(11, npc_id=101, items=(1302007,)),
                ),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", return_value={"map_id": 1}),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}),
                patch.object(bot_supply, "planned_route", side_effect=route),
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", False, 0)
            self.assertEqual(11, report["equipment_stop"]["shop"]["map_id"])
            self.assertEqual(
                {"from": 1, "goal": 11, "legs": [{"map": 1, "portal": "to-11"}]}, report["equipment_stop"]["route"]
            )

    def test_cycle_buys_at_most_one_equipment_and_waits_for_exact_resident_equip(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            config = {
                "safe_towns": [1, 100000101],
                "equipment_enabled": True,
                "equipment_max_cost": 2000,
                "equipment_mesos_reserve": 3000,
                "equipment_shops": [{"map_id": 100000101, "npc_id": 1011000, "items": [1302007, 1322007]}],
            }
            (bot_dir / "supply_host.json").write_text(json.dumps(config))
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            events = [
                {
                    "type": "supply/low",
                    "data": {
                        "session_id": "session1",
                        "reason": "low",
                        "map_id": 1,
                        "items": [{"item_id": 2000002, "threshold": 5}],
                    },
                },
                {
                    "type": "supply/retreat",
                    "data": {"session_id": "session1", "result": "arrived", "map_id": 1, "goal": 1},
                },
            ]
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            (bot_dir / "route.json").write_text(
                json.dumps(
                    {
                        "from": 100000101,
                        "goal": 2,
                        "legs": [{"map": 100000101, "portal": "return"}],
                    }
                )
            )
            status = {"script": {"id": "session1", "status": "completed", "control_released": True}, "scripts": []}
            current = {"map": 1}
            fingerprint = "d" * 32
            purchased_instance = {
                "fingerprint": fingerprint,
                "slot": 2,
                "object_ref": equipment_ref(2, fingerprint),
            }
            purchase = {
                "status": "confirmed",
                "item_id": 1302007,
                "destination_slot": -11,
                "purchased_instance": purchased_instance,
            }
            done = bot_dir / "equipment-purchases/done"
            done.mkdir(parents=True)
            (done / "session1.json").write_text(json.dumps(purchase))

            def route(_workbench, start, goal):
                portal = {(1, 2): "hunt", (1, 100000101): "gear", (100000101, 2): "return"}[(start, goal)]
                return {"from": start, "goal": goal, "legs": [{"map": start, "portal": portal}]}

            def travel(_workbench, goal, _timeout, route_prepared=False):
                self.assertTrue(route_prepared)
                current["map"] = goal

            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", return_value=status),
                patch.object(bot_supply, "read_character", side_effect=lambda _workbench: {"map_id": current["map"]}),
                patch.object(
                    bot_supply,
                    "supply_plan",
                    side_effect=[{"shop_map": 1}, {"safe_to_resume": True, "gaps": {}}],
                ) as planned,
                patch.object(bot_supply, "publish_supply_plan") as published,
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}),
                patch.object(bot_supply, "planned_route", side_effect=route),
                patch.object(bot_supply, "travel", side_effect=travel) as traveled,
                patch.object(bot_supply, "open_shop") as opened,
                patch.object(bot_supply, "close_shop") as closed,
                patch.object(
                    bot_supply,
                    "purchase_equipment_at_open_shop",
                    return_value={
                        "purchase": purchase,
                    },
                ) as purchased,
                patch.object(
                    bot_supply,
                    "read_inventory",
                    side_effect=[
                        {
                            "items": [],
                            "equipped": [
                                equipment_item(
                                    -11, 1302007, fingerprint, equipment_ref(-11, fingerprint, "def"), attack=12
                                )
                            ],
                            "capacities": {"1": 24},
                        },
                        {
                            "items": [],
                            "equipped": [
                                equipment_item(-11, 1302007, fingerprint, equipment_ref(-11, fingerprint), attack=12)
                            ],
                            "capacities": {"1": 24},
                        },
                    ],
                ) as inventories,
                patch.object(bot_supply.time, "sleep"),
                patch.object(
                    bot_supply.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")
                ) as call,
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertEqual("resume_requested", report["status"])
            self.assertTrue(report["equipment_equip"]["confirmed"])
            self.assertEqual(
                2, inventories.call_count, "same fingerprint with a different object pointer must not confirm"
            )
            opened.assert_called_once_with("dev/test", 1011000, 100000101)
            closed.assert_called_once_with("dev/test")
            purchased.assert_called_once_with("dev/test", "session1", 1011000, [1302007, 1322007], 2000, 3000, True)
            self.assertEqual(2, planned.call_count)
            self.assertEqual(planned.call_args_list[0].args, planned.call_args_list[1].args)
            self.assertEqual("dev/test", planned.call_args_list[0].args[0])
            self.assertIn(100000101, planned.call_args_list[0].args[1])
            published.assert_called_once_with("dev/test", {"safe_to_resume": True, "gaps": {}})
            traveled.assert_called_once()
            self.assertEqual(["plan", "start", "send"], [c.args[0][2] for c in call.call_args_list])

    def test_cycle_stays_stopped_below_new_safe_low_water(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [1]}))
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
                patch.object(bot_supply, "planned_route") as route,
                patch.object(bot_supply.subprocess, "run") as call,
            ):
                report = bot_supply.supply_cycle("dev/test", "session1", True, 0)
            self.assertEqual("partial_stopped", report["status"])
            self.assertEqual({"2000002": 90}, report["deficits"])
            route.assert_called_once_with("dev/test", 1, 2)
            call.assert_not_called()
            receipt = json.loads((bot_dir / "supply-cycle-session1.json").read_text())
            self.assertEqual("partial_stopped", receipt["status"])

    def test_cycle_outbound_failure_persists_failure_without_buying(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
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
                patch.object(bot_supply, "planned_route", return_value={"from": 1, "goal": 2, "legs": [{"map": 1}]}),
                patch.object(bot_supply, "travel", side_effect=SystemExit("跨图失败，尚未购买")),
                patch.object(bot_supply, "restock") as restock,
            ):
                with self.assertRaisesRegex(SystemExit, "尚未购买"):
                    bot_supply.supply_cycle("dev/test", "session1", True, 0)
            restock.assert_not_called()
            receipt = json.loads((bot_dir / "supply-cycle-session1.json").read_text())
            self.assertEqual("failed", receipt["status"])
            self.assertIn("尚未购买", receipt["error"])

    def test_open_shop_approaches_exact_npc_then_uses_native_lifecycle(self) -> None:
        self.assertIn("-- @tick.budget_ms 250", (bot_supply.WORKTREE / "bot/legacy/shop_approach.lua").read_text())
        responses = [
            {"status": "completed", "script": {"control_released": True}},
            {
                "map_id": 100000102,
                "instance_id": "scene-1",
                "scene_generation": 3,
                "unavailable": [],
                "player": {"x": -280, "y": 84},
                "npcs": [{"object_id": 1002, "template_id": 1011100, "x": -258, "y": 84}],
            },
            {"opened": True, "changed": True, "already_open": False},
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", side_effect=responses) as cli,
                patch.object(bot_supply, "read_shop", return_value={"open": True, "npc_id": 1011100}),
                patch.object(bot_supply, "_shop_interaction", return_value=nullcontext()) as interaction,
            ):
                bot_supply.open_shop("dev/test", 1011100, 100000102)
            interaction.assert_called_once_with("dev/test")
            self.assertEqual("map_id=100000102\nnpc_id=1011100\n", (bot_dir / "shop_target.conf").read_text())
        self.assertEqual(
            [
                ("script", "run", str(bot_supply.IMAGE_BOT_ROOT / "legacy" / "shop_approach.lua"), "--seconds", "40"),
                ("inspect", "scene"),
                ("shop", "open", "--npc-object-id", "1002", "--npc-template-id", "1011100"),
            ],
            [call.args[1:] for call in cli.call_args_list],
        )

    def test_open_shop_rejects_ambiguous_or_distant_npc_before_native_request(self) -> None:
        script = {"status": "completed", "script": {"control_released": True}}
        scene = {
            "map_id": 100000101,
            "instance_id": "scene-1",
            "scene_generation": 3,
            "unavailable": [],
            "player": {"x": 0, "y": 0},
            "npcs": [
                {"object_id": 1, "template_id": 1011000, "x": 5, "y": 0},
                {"object_id": 2, "template_id": 1011000, "x": 6, "y": 0},
            ],
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "cli_json", side_effect=[script, scene]) as cli,
            ):
                with self.assertRaisesRegex(SystemExit, "无法唯一确认"):
                    bot_supply.open_shop("dev/test", 1011000, 100000101)
        self.assertEqual(2, cli.call_count)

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

    def test_supply_config_derives_destinations_without_role_whitelist(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                indexed_shops(shop_fixture(3), shop_fixture(4)),
            ):
                config = bot_supply.supply_config("dev/test")
            self.assertEqual((2, 1), (config["hunt_map"], config["safe_map"]))
            self.assertEqual([1, 3, 4], config["towns"])
            self.assertIsNone(config["cleanup"])
            self.assertFalse(config["equipment_enabled"])
            self.assertEqual(("max_cost", 5_000_000), ("max_cost", config["max_cost"]))
            self.assertEqual(("max_count", 20_000), ("max_count", config["max_count"]))

    def test_supply_config_ignores_retired_safe_towns_whitelist(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("safe_map=1\nhunt_map=2\n")
            (bot_dir / "supply_host.json").write_text(json.dumps({"safe_towns": [123], "max_cost": 42}))
            with patch.object(bot_supply, "REPO_ROOT", root), indexed_shops(shop_fixture(3)):
                config = bot_supply.supply_config("dev/test")
            self.assertEqual(42, config["max_cost"])
            self.assertEqual([1, 3], config["towns"])
            self.assertNotIn(123, config["towns"])

    def test_supply_config_authorizes_equipment_subset_from_unique_ordinary_index_shop(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("safe_map=1\nhunt_map=2\n")
            authorized = {"map_id": 3, "npc_id": 30, "items": [1302007]}
            (bot_dir / "supply_host.json").write_text(
                json.dumps({"equipment_enabled": True, "equipment_shops": [authorized]})
            )
            directory_shop = shop_fixture(
                3,
                shop_id=300,
                npc_id=30,
                items=(1302007, 1322007, 2000002, 2000006),
            )
            with patch.object(bot_supply, "REPO_ROOT", root), indexed_shops(directory_shop):
                config = bot_supply.supply_config("dev/test")
        self.assertEqual([authorized], config["equipment_shops"])
        self.assertTrue(config["equipment_enabled"])

    def test_supply_config_rejects_nonunique_nonordinary_or_missing_equipment_index_match(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            (bot_dir / "plan.conf").write_text("safe_map=1\nhunt_map=2\n")
            (bot_dir / "supply_host.json").write_text(
                json.dumps(
                    {
                        "equipment_enabled": True,
                        "equipment_shops": [{"map_id": 3, "npc_id": 30, "items": [1302007]}],
                    }
                )
            )
            invalid_directories = (
                [
                    shop_fixture(3, shop_id=300, npc_id=30, items=(1302007,)),
                    shop_fixture(3, shop_id=301, npc_id=30, items=(1302007,)),
                ],
                [shop_fixture(3, shop_id=300, npc_id=30, items=(1302007,), entry="script")],
                [shop_fixture(3, shop_id=300, npc_id=30, items=(1322007,))],
            )
            for shops in invalid_directories:
                with self.subTest(shops=shops), patch.object(bot_supply, "REPO_ROOT", root), indexed_shops(*shops):
                    with self.assertRaisesRegex(SystemExit, "缺少唯一有效索引"):
                        bot_supply.supply_config("dev/test")

    def test_supply_config_requires_plan_maps(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "private/workbenches/dev/test/bot"
            bot_dir.mkdir(parents=True)
            with patch.object(bot_supply, "REPO_ROOT", root):
                with self.assertRaisesRegex(SystemExit, "角色计划缺少唯一 hunt_map"):
                    bot_supply.supply_config("dev/test")
                (bot_dir / "plan.conf").write_text("hunt_map=2\n")
                with self.assertRaisesRegex(SystemExit, "角色计划缺少唯一 safe_map"):
                    bot_supply.supply_config("dev/test")

    def test_cleanup_policy_item_ids_are_an_optional_filter(self) -> None:
        policy = bot_supply.CleanupPolicy.parse({})
        self.assertEqual(frozenset(), policy.item_ids)
        self.assertEqual(bot_supply.CLEANUP_MAX_COUNT, policy.max_count)
        self.assertEqual(bot_supply.CLEANUP_MAX_PROCEEDS, policy.max_proceeds)
        self.assertEqual(frozenset(), bot_supply.CleanupPolicy.parse({"item_ids": []}).item_ids)
        self.assertEqual(frozenset({4000999}), bot_supply.CleanupPolicy.parse({"item_ids": [4000999]}).item_ids)

    def test_supply_commands_execute_by_default_and_dry_run_previews(self) -> None:
        with (
            patch.object(bot_supply, "do_junk", return_value={}) as junk,
            patch.object(bot_supply, "restock", return_value={}) as restock,
            patch.object(bot_supply, "supervise") as supervise,
            patch("builtins.print"),
        ):
            self.assertEqual(0, bot_supply.main(["junk", "dev/test"]))
            self.assertEqual(False, junk.call_args.args[1])
            self.assertEqual(0, bot_supply.main(["junk", "dev/test", "--dry-run"]))
            self.assertEqual(True, junk.call_args.args[1])
            self.assertEqual(0, bot_supply.main(["restock", "dev/test"]))
            self.assertEqual(False, restock.call_args.args[1])
            self.assertEqual(0, bot_supply.main(["restock", "dev/test", "--dry-run"]))
            self.assertEqual(True, restock.call_args.args[1])
            self.assertEqual(0, bot_supply.main(["supervise", "dev/test"]))
            self.assertEqual(True, supervise.call_args.args[1])
            self.assertEqual(0, bot_supply.main(["supervise", "dev/test", "--dry-run"]))
            self.assertEqual(False, supervise.call_args.args[1])
            with self.assertRaises(SystemExit):
                bot_supply.main(["junk", "dev/test", "--apply"])

    def test_main_prints_json(self) -> None:
        with patch.object(bot_supply, "supply_plan", return_value={"level": 15}), patch("builtins.print") as printed:
            code = bot_supply.main(["status", "live/hero"])
        self.assertEqual(0, code)
        self.assertIn("level", "".join(str(call.args[0]) for call in printed.call_args_list))

    def test_render_plan_uses_configured_safe_map_as_route_origin(self) -> None:
        with (
            patch.object(bot_supply, "supply_plan", return_value={"plan": True}) as planned,
            patch.object(bot_supply, "supply_config_text", return_value="version=2\n") as rendered,
            patch("builtins.print"),
        ):
            code = bot_supply.main(
                [
                    "render-plan",
                    "dev/test",
                    "--hunt-map",
                    "200",
                    "--safe-map",
                    "100",
                    "--plan-revision",
                    "12345678901234567890",
                ]
            )
        self.assertEqual(0, code)
        planned.assert_called_once_with("dev/test", planning_map=100)
        rendered.assert_called_once_with(
            {"plan": True}, hunt_map=200, safe_map=100, plan_revision="12345678901234567890"
        )

    def test_cleanup_preview_respects_actual_equipment_and_protection(self) -> None:
        weak = equipment_item(1, 1452000, "1" * 32, "weak", attack=10)
        equal = equipment_item(2, 1452000, "2" * 32, "equal", attack=13)
        better = equipment_item(3, 1452000, "3" * 32, "better", attack=15)
        unknown = equipment_item(4, 1452000, "4" * 32, "unknown", attack=9)
        unknown["equipment"].pop("weapon_defense")
        current = equipment_item(-11, 1452001, "f" * 32, "equipped", attack=13)
        scrolled = equipment_item(5, 1452000, "5" * 32, "scrolled", attack=10)
        scrolled["equipment"]["upgrade_count"] = 1
        future = equipment_item(6, 1452002, "6" * 32, "future", attack=10)
        future["equipment"]["requirements"]["level"] = 35
        junk = [
            {"item_id": item, "slot": slot, "inventory_type": item // 1_000_000, "quantity": 2}
            for slot, item in enumerate((4000999, 4000008, 4030001, 4000998, 2000000, 2060000, 2021234, 4000888), 1)
        ]
        facts = {
            1452000: {**catalog_weapon(1452000), "info": {"price": 8}, "unavailable": []},
            1452002: {**catalog_weapon(1452002), "info": {"price": 8}, "unavailable": []},
            4000999: {"id": 4000999, "info": {"price": 5}, "unavailable": []},
            4000998: {"id": 4000998, "info": {"price": 5, "quest": 1}, "unavailable": []},
            2000000: {"id": 2000000, "info": {"price": 5}, "spec": {"hp": 50}, "unavailable": []},
            2021234: {"id": 2021234, "info": {"price": 5}, "spec": {"pad": 5}, "unavailable": []},
        }
        facts[1452000]["equipment"]["requirements"] = weak["equipment"]["requirements"]
        facts[1452002]["equipment"]["requirements"] = future["equipment"]["requirements"]
        inventory = {"items": [weak, equal, better, unknown, scrolled, future, *junk], "equipped": [current]}
        policy = bot_supply.CleanupPolicy.parse(
            {
                "item_ids": [
                    1452000,
                    1452001,
                    1452002,
                    *(i for i in (4000999, 4000008, 4030001, 4000998, 2000000, 2060000, 2021234)),
                ]
            }
        )
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(bot_supply, "bot_directory", side_effect=lambda *_: Path(directory)),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(
                bot_supply,
                "read_character",
                return_value={
                    "job": 300,
                    "level": 30,
                    **dict.fromkeys(("strength", "dexterity", "intelligence", "luck"), 10),
                },
            ),
            patch.object(bot_supply, "cli_json", side_effect=lambda *args: facts[int(args[-1])]),
            patch.object(bot_supply, "read_shop") as shop,
            patch.object(bot_supply, "sell") as sold,
        ):
            preview = bot_supply.cleanup_inventory("dev/test", policy, True)
            self.assertEqual([], list(Path(directory).iterdir()))
        self.assertEqual(
            [(1452000, 1), (4000999, 1), (2021234, 7)], [(c["item_id"], c["slot"]) for c in preview["candidates"]]
        )
        self.assertEqual("f" * 32, preview["candidates"][0]["dominator_fingerprint"])
        self.assertEqual(10, len(preview["kept"]))
        shop.assert_not_called()
        sold.assert_not_called()

    def test_cleanup_records_slot_release_and_blocks_unknown_without_replay(self) -> None:
        items = [{"item_id": 4000999, "slot": slot, "inventory_type": 4, "quantity": 2} for slot in (1, 2, 3)]
        receipt = {
            "completed": True,
            "trade_result": True,
            "inventory_slot": 1,
            "item_id": 4000999,
            "slot_quantity_before": 2,
            "slot_quantity_after": 0,
            "mesos_before": 50,
            "mesos_after": 60,
        }
        policy = bot_supply.CleanupPolicy.parse({"item_ids": [4000999], "max_count": 4, "max_proceeds": 20})
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(bot_supply, "bot_directory", side_effect=lambda *_: Path(directory)),
            patch.object(bot_supply, "read_inventory", return_value={"items": items, "equipped": []}),
            patch.object(bot_supply, "cli_json", return_value={"id": 4000999, "info": {"price": 5}, "unavailable": []}),
            patch.object(bot_supply, "read_shop", return_value={"open": True, "window": {"instance_ref": "shop"}}),
            patch.object(bot_supply, "sell", side_effect=[receipt, SystemExit("unknown request-id")]) as sold,
        ):
            with self.assertRaisesRegex(bot_supply.CleanupUnconfirmed, "不得重放"):
                bot_supply.cleanup_inventory("dev/test", policy, False)
            record = json.loads((Path(directory) / "cleanup-pending.json").read_text())
            self.assertEqual("unknown", record["status"])
            self.assertEqual([receipt], record["results"])
            self.assertEqual(2, record["in_flight"]["slot"])
            self.assertEqual([20, 10], [call.kwargs["max_proceeds"] for call in sold.call_args_list])
            self.assertEqual("count_limit", record["kept"][0]["reason"])
            with self.assertRaisesRegex(SystemExit, "禁止继续交易"):
                bot_supply.cleanup_inventory("dev/test", policy, False)
            self.assertEqual(2, sold.call_count)

    def test_cleanup_skips_only_native_quote_limit_and_persists_receipt(self) -> None:
        items = [{"item_id": 4000999, "slot": 1, "inventory_type": 4, "quantity": 2}]
        rejection = {"code": "shop_action_rejected", "details": {"reason": "shop_sell_proceeds_limit"}}
        policy = bot_supply.CleanupPolicy.parse({"item_ids": [4000999], "max_proceeds": 1})
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(bot_supply, "bot_directory", side_effect=lambda *_: Path(directory)),
            patch.object(bot_supply, "read_inventory", return_value={"items": items, "equipped": []}),
            patch.object(bot_supply, "cli_json", return_value={"id": 4000999, "info": {"price": 5}, "unavailable": []}),
            patch.object(bot_supply, "read_shop", return_value={"open": True, "window": {"instance_ref": "shop"}}),
            patch.object(bot_supply, "sell", side_effect=bot_supply.CliCommandError("limit", rejection)),
        ):
            report = bot_supply.cleanup_inventory("dev/test", policy, False)
            self.assertEqual(["cleanup-last-receipt.json"], [p.name for p in Path(directory).iterdir()])
            persisted = json.loads((Path(directory) / "cleanup-last-receipt.json").read_text())
        self.assertEqual("proceeds_limit", report["skipped"][0]["reason"])
        self.assertEqual([], persisted["results"])
        self.assertEqual(0, persisted["proceeds"])

    def test_restock_cleans_before_buying_and_leaves_unknown_shop_open(self) -> None:
        plan = {
            "map_id": 1,
            "shop_map": 1,
            "shop": "杂货店",
            "shop_npc_id": 2,
            "accepted_inventory_types": [4],
            "gaps": {"2000000": 1},
            "items": {2000000: {"stack_max": 100}},
            "complete": True,
            "safe_to_resume": True,
        }
        policy = bot_supply.CleanupPolicy.parse({"item_ids": [4000999]})
        for uncertain in (False, True):
            with self.subTest(uncertain=uncertain), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                steps = []

                def cleanup(_name, _policy, dry_run, **kwargs):
                    if not dry_run:
                        self.assertEqual(2, kwargs["expected_npc"])
                        self.assertEqual({4}, kwargs["accepted_types"])
                        steps.append("cleanup")
                        if uncertain:
                            (root / "cleanup-pending.json").write_text("{}")
                            raise bot_supply.CleanupUnconfirmed("待核对")
                    return {"candidates": [{"item_id": 4000999}], "results": []}

                def buy(*_args):
                    steps.append("buy")
                    return {
                        "completed": True,
                        "quantity_before": 0,
                        "quantity_after": 1,
                        "mesos_before": 10,
                        "mesos_after": 9,
                    }

                with (
                    patch.object(bot_supply, "bot_directory", return_value=root),
                    patch.object(bot_supply, "supply_plan", return_value=plan),
                    patch.object(bot_supply, "junk_list", return_value=[]),
                    patch.object(bot_supply, "open_shop", side_effect=lambda *_: steps.append("open")),
                    patch.object(bot_supply, "close_shop", side_effect=lambda *_: steps.append("close")),
                    patch.object(bot_supply, "cleanup_inventory", side_effect=cleanup),
                    patch.object(bot_supply, "read_character", return_value={"mesos": 10}),
                    patch.object(bot_supply, "read_inventory", return_value={"items": [], "capacities": {"2": 24}}),
                    patch.object(
                        bot_supply,
                        "read_shop",
                        return_value={"buy_items": [{"item_id": 2000000, "unit_price": 1, "bundle_quantity": 1}]},
                    ),
                    patch.object(bot_supply, "sync_supply_configs"),
                    patch.object(bot_supply, "buy", side_effect=buy),
                ):
                    if uncertain:
                        with self.assertRaisesRegex(bot_supply.RestockError, "待核对"):
                            bot_supply.restock("dev/test", False, cleanup=policy)
                        self.assertEqual(["open", "cleanup"], steps)
                    else:
                        report = bot_supply.restock("dev/test", False, cleanup=policy)
                        self.assertEqual("complete", report["status"])
                        self.assertEqual(["open", "cleanup", "buy", "close"], steps)

    def test_ready_equipment_sale_claims_and_uses_native_identity_guard(self) -> None:
        subject_fingerprint, dominator_fingerprint = "1" * 32, "2" * 32
        proof = {
            "schema": 1,
            "proof_id": "equipment-00000001",
            "quantity": 1,
            "inventory_type": 1,
            "item_id": 1452000.0,
            "content_signature": subject_fingerprint,
            "source": "dominated_swap",
            "rule_version": 1,
            "dominator": {
                "inventory_type": 1,
                "item_id": 1452001.0,
                "content_signature": dominator_fingerprint,
                "slot": -11,
            },
        }
        inventory = {
            "items": [
                equipment_item(5, 1452000, subject_fingerprint, "old-copy"),
                equipment_item(3, 1452000, subject_fingerprint, "old"),
            ],
            "equipped": [equipment_item(-11, 1452001, dominator_fingerprint, "new", attack=12)],
            "capacities": {"1": 24},
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ready = root / "private/workbenches/dev/test/bot/equipment-sales/ready"
            ready.mkdir(parents=True)
            (ready / "equipment-00000001.json").write_text(json.dumps(proof))
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(
                    bot_supply,
                    "sell",
                    return_value={
                        "completed": True,
                        "trade_result": True,
                        "slot_cleared": True,
                    },
                ) as sold,
            ):
                report = bot_supply.sell_ready_equipment("dev/test", True)
            self.assertTrue(
                (root / "private/workbenches/dev/test/bot/equipment-sales/done/equipment-00000001.json").is_file()
            )
        self.assertEqual("equipment-00000001", report["results"][0]["proof_id"])
        sold.assert_called_once_with(
            "dev/test",
            1452000,
            1,
            3,
            subject_fingerprint=subject_fingerprint,
            dominator_slot=-11,
            dominator_fingerprint=dominator_fingerprint,
        )

    def test_ready_equipment_sale_unknown_is_isolated_and_not_replayed(self) -> None:
        fingerprint = "3" * 32
        proof = {
            "schema": 1,
            "proof_id": "equipment-00000002",
            "quantity": 1,
            "inventory_type": 1,
            "item_id": 1452000,
            "content_signature": fingerprint,
            "source": "dominated_swap",
            "rule_version": 1,
            "dominator": {"inventory_type": 1, "item_id": 1452001, "content_signature": "4" * 32, "slot": -11},
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ready = root / "private/workbenches/dev/test/bot/equipment-sales/ready"
            ready.mkdir(parents=True)
            (ready / "equipment-00000002.json").write_text(json.dumps(proof))
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "read_inventory", side_effect=SystemExit("observation failed")),
            ):
                with self.assertRaisesRegex(SystemExit, "不得重放"):
                    bot_supply.sell_ready_equipment("dev/test", True)
            self.assertTrue(
                (root / "private/workbenches/dev/test/bot/equipment-sales/unknown/equipment-00000002.json").is_file()
            )
            self.assertFalse((ready / "equipment-00000002.json").exists())
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                self.assertRaisesRegex(SystemExit, "禁止继续自动交易"),
                patch.object(bot_supply, "read_inventory") as inventory,
            ):
                bot_supply.sell_ready_equipment("dev/test", True)
            inventory.assert_not_called()

    def test_pending_equipment_sale_blocks_later_automatic_commerce(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pending = root / "private/workbenches/dev/test/bot/equipment-sales/pending"
            pending.mkdir(parents=True)
            (pending / "equipment-00000003.json").write_text("{}")
            for apply in (False, True):
                with (
                    self.subTest(apply=apply),
                    patch.object(bot_supply, "REPO_ROOT", root),
                    self.assertRaisesRegex(SystemExit, "禁止继续自动交易"),
                    patch.object(bot_supply, "read_inventory") as inventory,
                ):
                    bot_supply.sell_ready_equipment("dev/test", apply)
                inventory.assert_not_called()

    def test_expiration_encoding_alone_is_not_a_strict_upgrade(self) -> None:
        current = bot_supply._equipment_instance(equipment_item(-11, 1452000, "e" * 32, "current", attack=10))
        candidate = bot_supply._static_equipment(catalog_weapon(1452000, attack=10))
        self.assertIsNotNone(current)
        self.assertIsNotNone(candidate)
        candidate["expiration"] = "0"
        self.assertFalse(bot_supply._strict_equipment_upgrade(candidate, current))

    def test_equipment_purchase_plan_requires_strict_current_upgrade_and_budget(self) -> None:
        current = equipment_item(-11, 1452000, "5" * 32, "current", attack=10)
        inventory = {"items": [], "equipped": [current], "capacities": {"1": 24}}
        character = {
            "level": 30,
            "job": 310,
            "strength": 50,
            "dexterity": 50,
            "intelligence": 10,
            "luck": 10,
            "mesos": 5000,
        }
        shop = {
            "open": True,
            "npc_id": 1011000,
            "busy": False,
            "quantity_dialog": None,
            "unavailable": [],
            "buy_items": [
                {"item_id": 1452001, "unit_price": 1000, "bundle_quantity": 1},
                {"item_id": 1462001, "unit_price": 1, "bundle_quantity": 1},
            ],
        }
        with (
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(
                bot_supply,
                "cli_json",
                side_effect=lambda _workbench, *_args: (
                    catalog_weapon(1452001, attack=12) if _args[-1] == "1452001" else catalog_weapon(1462001, attack=99)
                ),
            ),
        ):
            plan = bot_supply.equipment_purchase_plan("dev/test", 1011000, [1452001, 1462001], 2000, 3000)
        self.assertEqual(1452001, plan["candidate"]["item_id"])
        self.assertEqual(-11, plan["candidate"]["destination_slot"])
        with (
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "cli_json", return_value=catalog_weapon()),
        ):
            limited = bot_supply.equipment_purchase_plan("dev/test", 1011000, [1452001], 999, 0)
        self.assertIsNone(limited["candidate"])

    def test_equipment_purchase_plan_uses_unique_pareto_maximum_not_cheapest(self) -> None:
        current = equipment_item(-11, 1452000, "a" * 32, "current", attack=10)
        inventory = {"items": [], "equipped": [current], "capacities": {"1": 24}}
        character = {
            "level": 30,
            "job": 310,
            "strength": 50,
            "dexterity": 50,
            "intelligence": 10,
            "luck": 10,
            "mesos": 10000,
        }
        shop = {
            "open": True,
            "npc_id": 1011000,
            "busy": False,
            "quantity_dialog": None,
            "unavailable": [],
            "buy_items": [
                {"item_id": 1452001, "unit_price": 100, "bundle_quantity": 1},
                {"item_id": 1452002, "unit_price": 500, "bundle_quantity": 1},
            ],
        }
        catalogs = {1452001: catalog_weapon(1452001, attack=11), 1452002: catalog_weapon(1452002, attack=12)}
        with (
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "cli_json", side_effect=lambda _workbench, *_args: catalogs[int(_args[-1])]),
        ):
            plan = bot_supply.equipment_purchase_plan("dev/test", 1011000, [1452001, 1452002], 1000, 0)
        self.assertEqual(1452002, plan["candidate"]["item_id"])
        catalogs[1452001] = catalog_weapon(1452001, attack=12)
        incomparable = catalog_weapon(1452002, attack=11)
        incomparable["equipment"]["stats"]["dexterity"] = 1
        catalogs[1452002] = incomparable
        with (
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "cli_json", side_effect=lambda _workbench, *_args: catalogs[int(_args[-1])]),
        ):
            ambiguous = bot_supply.equipment_purchase_plan("dev/test", 1011000, [1452001, 1452002], 1000, 0)
        self.assertTrue(ambiguous["ambiguous"])
        self.assertIsNone(ambiguous["candidate"])

    def test_equipment_purchase_plan_prefers_existing_bag_upgrade(self) -> None:
        current = equipment_item(-11, 1452000, "b" * 32, "current", attack=10)
        owned = equipment_item(2, 1452002, "c" * 32, "owned", attack=13)
        inventory = {"items": [owned], "equipped": [current], "capacities": {"1": 24}}
        character = {
            "level": 30,
            "job": 310,
            "strength": 50,
            "dexterity": 50,
            "intelligence": 10,
            "luck": 10,
            "mesos": 10000,
        }
        shop = {
            "open": True,
            "npc_id": 1011000,
            "busy": False,
            "quantity_dialog": None,
            "unavailable": [],
            "buy_items": [{"item_id": 1452001, "unit_price": 100, "bundle_quantity": 1}],
        }
        with (
            patch.object(bot_supply, "read_shop", return_value=shop),
            patch.object(bot_supply, "read_inventory", return_value=inventory),
            patch.object(bot_supply, "read_character", return_value=character),
            patch.object(bot_supply, "cli_json", return_value=catalog_weapon(1452001, attack=12)),
        ):
            plan = bot_supply.equipment_purchase_plan("dev/test", 1011000, [1452001], 1000, 0)
        self.assertIsNone(plan["candidate"])

    def test_equipment_purchase_fence_confirms_exact_new_instance(self) -> None:
        current = equipment_item(-11, 1452000, "6" * 32, "current", attack=10)
        before = {"items": [], "equipped": [current], "capacities": {"1": 24}}
        purchased = equipment_item(2, 1452001, "7" * 32, "purchased", attack=12)
        after = {"items": [purchased], "equipped": [current], "capacities": {"1": 24}}
        character = {
            "level": 30,
            "job": 310,
            "strength": 50,
            "dexterity": 50,
            "intelligence": 10,
            "luck": 10,
            "mesos": 5000,
            "map_id": 100000101,
        }
        shop = {
            "open": True,
            "npc_id": 1011000,
            "busy": False,
            "quantity_dialog": None,
            "unavailable": [],
            "window": {"instance_ref": "shop-window"},
            "buy_items": [{"item_id": 1452001, "unit_price": 1000, "bundle_quantity": 1}],
        }
        receipt = {
            "completed": True,
            "trade_result": True,
            "count": 1,
            "shop_quote": 1000,
            "quantity_before": 0,
            "quantity_after": 1,
            "mesos_before": 5000,
            "mesos_after": 4000,
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "read_shop", return_value=shop),
                patch.object(bot_supply, "read_inventory", side_effect=[before, before, after]),
                patch.object(bot_supply, "read_character", return_value=character),
                patch.object(
                    bot_supply,
                    "cli_json",
                    side_effect=lambda _workbench, *args: (
                        {"map_id": 100000101, "scene_generation": 9, "instance_id": "scene-1"}
                        if args == ("inspect", "scene")
                        else catalog_weapon()
                    ),
                ),
                patch.object(bot_supply, "buy", return_value=receipt) as bought,
            ):
                result = bot_supply.purchase_equipment_at_open_shop(
                    "dev/test", "cycle-1", 1011000, [1452001], 2000, 3000, True
                )
            done = root / "private/workbenches/dev/test/bot/equipment-purchases/done/cycle-1.json"
            self.assertTrue(done.is_file())
            stored = json.loads(done.read_text())
        bought.assert_called_once_with("dev/test", 1452001, 1)
        self.assertEqual("7" * 32, stored["purchased_instance"]["fingerprint"])
        self.assertEqual(-11, stored["destination_slot"])
        self.assertEqual("confirmed", result["purchase"]["status"])

    def test_equipment_purchase_unknown_blocks_later_automatic_buy(self) -> None:
        current = equipment_item(-11, 1452000, "8" * 32, "current", attack=10)
        inventory = {"items": [], "equipped": [current], "capacities": {"1": 24}}
        character = {
            "level": 30,
            "job": 310,
            "strength": 50,
            "dexterity": 50,
            "intelligence": 10,
            "luck": 10,
            "mesos": 5000,
            "map_id": 100000101,
        }
        shop = {
            "open": True,
            "npc_id": 1011000,
            "busy": False,
            "quantity_dialog": None,
            "unavailable": [],
            "window": {"instance_ref": "shop-window"},
            "buy_items": [{"item_id": 1452001, "unit_price": 1000, "bundle_quantity": 1}],
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "private/workbenches/dev/test/bot").mkdir(parents=True)
            with (
                patch.object(bot_supply, "REPO_ROOT", root),
                patch.object(bot_supply, "read_shop", return_value=shop),
                patch.object(bot_supply, "read_inventory", return_value=inventory),
                patch.object(bot_supply, "read_character", return_value=character),
                patch.object(
                    bot_supply,
                    "cli_json",
                    side_effect=lambda _workbench, *args: (
                        {"map_id": 100000101, "scene_generation": 9, "instance_id": "scene-1"}
                        if args == ("inspect", "scene")
                        else catalog_weapon()
                    ),
                ),
                patch.object(bot_supply, "buy", side_effect=SystemExit("unknown")) as bought,
            ):
                with self.assertRaisesRegex(SystemExit, "不得重放"):
                    bot_supply.purchase_equipment_at_open_shop(
                        "dev/test", "cycle-2", 1011000, [1452001], 2000, 3000, True
                    )
                self.assertTrue(
                    (root / "private/workbenches/dev/test/bot/equipment-purchases/unknown/cycle-2.json").is_file()
                )
                with self.assertRaisesRegex(SystemExit, "未决或未知装备购买"):
                    bot_supply.purchase_equipment_at_open_shop(
                        "dev/test", "cycle-3", 1011000, [1452001], 2000, 3000, True
                    )
        bought.assert_called_once()

    def test_scoped_cycle_uses_exact_handoff_and_resumes_existing_controller(self) -> None:
        handoff_id = WORKFLOW_CONTROLLER + "-91"
        settings = {
            "cleanup": None,
            "towns": [1, 100000101],
            "safe_map": 1,
            "max_cost": 5000,
            "max_count": 100,
            "equipment_enabled": True,
            "equipment_max_cost": 2000,
            "equipment_mesos_reserve": 3000,
            "equipment_shops": [{"map_id": 1, "npc_id": 1011000, "items": [1302007]}],
        }
        events = [
            {
                "type": "supply/low",
                "data": {
                    "session_id": WORKFLOW_CONTROLLER,
                    "request_id": "low-1",
                    "handoff_id": handoff_id,
                    "reason": "low",
                    "items": [{"item_id": 2000000, "threshold": 5}],
                },
            },
            {
                "type": "supply/retreat",
                "data": {
                    "session_id": WORKFLOW_CONTROLLER,
                    "request_id": "low-1",
                    "result": "arrived",
                    "map_id": 1,
                    "goal": 1,
                    "handoff_mode": "scoped",
                    "handoff_id": handoff_id,
                    "character_id": 7,
                    "scene_generation": 17,
                },
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "bot"
            bot_dir.mkdir()
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))

            def restock(*_args, **_kwargs):
                self.assertIsNotNone(bot_supply._SCOPED_SUPPLY_WINDOW.get())
                return {"after": {"safe_to_resume": True}}

            def route(_workbench, start, goal):
                return {"from": start, "goal": goal, "legs": [{"map": start, "portal": f"to-{goal}"}]}

            fingerprint = "c" * 32
            reference = f"eq1|instance-1|run-1|7|17|1|3|{fingerprint}|ab"
            instance = {"slot": 3, "object_ref": reference, "fingerprint": fingerprint}
            fence = {
                "status": "confirmed",
                "purchased_instance": instance,
                "scene_generation": 17,
                "destination_slot": -11,
                "item_id": 1302007,
            }
            receipt = bot_dir / "equipment-purchases/done" / f"{handoff_id}.json"
            marker_path = bot_dir / "workflow-input.conf"

            def purchase(*_args, **_kwargs):
                self.assertIsNotNone(bot_supply._SCOPED_SUPPLY_WINDOW.get())
                receipt.parent.mkdir(parents=True)
                receipt.write_text(json.dumps(fence), encoding="utf-8")
                return {"purchase": fence}

            def inventory(_workbench):
                closed.assert_called_once()
                self.assertIn(f"2 supply {WORKFLOW_TOKEN}", marker_path.read_text())
                self.assertIn(reference, marker_path.read_text())
                return {
                    "items": [],
                    "equipped": [
                        {
                            "slot": -11,
                            "item_id": 1302007,
                            "equipment": {
                                "instance_fingerprint": fingerprint,
                                "object_ref": reference.replace("|1|3|", "|-1|-11|"),
                            },
                        }
                    ],
                }

            post_equipment_plan = {"safe_to_resume": True, "gaps": {}}

            def publish(_workbench, updated):
                self.assertEqual(post_equipment_plan, updated)
                self.assertIn(f"2 supply {WORKFLOW_TOKEN}", marker_path.read_text())
                self.assertIn(reference, marker_path.read_text())

            with (
                patch.dict(
                    os.environ,
                    {
                        bot_supply.SCOPED_SUPPLY_ENV: "1",
                        bot_supply.SCOPED_SUPPLY_HANDOFF_ENV: handoff_id,
                        bot_supply.WORKFLOW_CHARACTER_ENV: "7",
                        "BEIDOU_CONTROL_LEASE_TOKEN": WORKFLOW_TOKEN,
                    },
                    clear=True,
                ),
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply, "supply_config", return_value=settings),
                patch.object(bot_supply, "cli_json", return_value=workflow_status()) as cli,
                patch.object(bot_supply, "read_character", side_effect=[{"map_id": 1}, {"map_id": 1}, {"map_id": 1}]),
                patch.object(bot_supply, "supply_plan", side_effect=[{"shop_map": 1}, post_equipment_plan]) as planned,
                patch.object(bot_supply, "publish_supply_plan", side_effect=publish) as published,
                patch.object(bot_supply, "planned_route", side_effect=route),
                patch.object(bot_supply, "restock", side_effect=restock),
                patch.object(bot_supply, "route_payload", return_value=route("container", 1, 2)),
                patch.object(
                    bot_supply,
                    "send_local_bot_command",
                    return_value=bot_supply.LocalBotCommand("resume", 1, bot_dir / "queue/slot1.cmd"),
                ) as sent,
                patch.object(bot_supply, "_local_bot_resumed", return_value=True) as resumed,
                patch.object(bot_supply, "travel") as travel,
                patch.object(bot_supply, "open_shop") as opened,
                patch.object(bot_supply, "close_shop") as closed,
                patch.object(bot_supply, "purchase_equipment_at_open_shop", side_effect=purchase) as purchased,
                patch.object(bot_supply, "read_inventory", side_effect=inventory),
            ):
                report = bot_supply.supply_cycle("container", WORKFLOW_CONTROLLER, True, 0)
            self.assertEqual("resume_requested", report["status"])
            self.assertEqual(handoff_id, report["handoff_id"])
            self.assertEqual(WORKFLOW_CONTROLLER, report["resume_session_id"])
            self.assertTrue(report["equipment_equip"]["confirmed"])
            self.assertEqual("resident_equipped", json.loads(receipt.read_text())["status"])
            sent.assert_called_once_with(
                "container", "hunt", ttl_seconds=2, session_id=WORKFLOW_CONTROLLER, character_id="7"
            )
            resumed.assert_called_once_with("container", WORKFLOW_CONTROLLER, expected_mode="hunt")
            travel.assert_not_called()
            opened.assert_called_once_with("container", 1011000, 1)
            purchased.assert_called_once_with("container", handoff_id, 1011000, [1302007], 2000, 3000, True)
            self.assertEqual(
                [("container", {1, 100000101}), ("container", {1, 100000101})],
                [entry.args for entry in planned.call_args_list],
            )
            published.assert_called_once_with("container", post_equipment_plan)
            self.assertFalse(any(call.args[1:3] == ("script", "start") for call in cli.call_args_list))
            self.assertTrue((bot_dir / f"supply-cycle-{handoff_id}.json").is_file())
            self.assertFalse((bot_dir / f"supply-cycle-{WORKFLOW_CONTROLLER}.json").exists())
            marker = (bot_dir / "workflow-input.conf").read_text()
            self.assertIn(f"1 supply {WORKFLOW_TOKEN} instance-1 {WORKFLOW_CONTROLLER} 7 17 0", marker)

    def test_scoped_exact_equip_replans_and_stays_parked_when_new_plan_is_unsafe(self) -> None:
        handoff_id = WORKFLOW_CONTROLLER + "-94"
        settings = {
            "cleanup": None,
            "towns": [1],
            "safe_map": 1,
            "max_cost": 5000,
            "max_count": 100,
            "equipment_enabled": True,
            "equipment_max_cost": 2000,
            "equipment_mesos_reserve": 3000,
            "equipment_shops": [{"map_id": 1, "npc_id": 1011000, "items": [1302007]}],
        }
        events = [
            {
                "type": "supply/low",
                "data": {
                    "session_id": WORKFLOW_CONTROLLER,
                    "request_id": "low-unsafe",
                    "handoff_id": handoff_id,
                    "reason": "low",
                    "items": [{"item_id": 2000000, "threshold": 5}],
                },
            },
            {
                "type": "supply/retreat",
                "data": {
                    "session_id": WORKFLOW_CONTROLLER,
                    "request_id": "low-unsafe",
                    "result": "arrived",
                    "map_id": 1,
                    "goal": 1,
                    "handoff_mode": "scoped",
                    "handoff_id": handoff_id,
                    "character_id": 7,
                    "scene_generation": 17,
                },
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "bot"
            bot_dir.mkdir()
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            fingerprint = "e" * 32
            reference = f"eq1|instance-1|run-1|7|17|1|3|{fingerprint}|ab"
            instance = {"slot": 3, "object_ref": reference, "fingerprint": fingerprint}
            fence = {
                "status": "confirmed",
                "purchased_instance": instance,
                "scene_generation": 17,
                "destination_slot": -11,
                "item_id": 1302007,
            }
            equipment_receipt = bot_dir / "equipment-purchases/done" / f"{handoff_id}.json"
            order: list[str] = []

            class Window:
                def project(self, _status, *, equipment_ref=None, **_kwargs):
                    order.append("authorize" if equipment_ref is not None else "withdraw")

                def ready(self, _status):
                    return True

            def purchase(*_args, **_kwargs):
                equipment_receipt.parent.mkdir(parents=True)
                equipment_receipt.write_text(json.dumps(fence))
                return {"purchase": fence}

            post_equipment_plan = {"safe_to_resume": False, "gaps": {"2000002": 400}}
            with (
                patch.dict(
                    os.environ,
                    {
                        bot_supply.SCOPED_SUPPLY_ENV: "1",
                        bot_supply.SCOPED_SUPPLY_HANDOFF_ENV: handoff_id,
                        bot_supply.WORKFLOW_CHARACTER_ENV: "7",
                        "BEIDOU_CONTROL_LEASE_TOKEN": WORKFLOW_TOKEN,
                    },
                    clear=True,
                ),
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply, "supply_config", return_value=settings),
                patch.object(bot_supply, "_scoped_supply_window", return_value=Window()),
                patch.object(bot_supply, "cli_json", return_value=workflow_status()),
                patch.object(bot_supply, "read_character", side_effect=[{"map_id": 1}, {"map_id": 1}]),
                patch.object(bot_supply, "supply_plan", side_effect=[{"shop_map": 1}, post_equipment_plan]),
                patch.object(
                    bot_supply, "publish_supply_plan", side_effect=lambda *_args: order.append("publish")
                ) as publish,
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}),
                patch.object(
                    bot_supply,
                    "planned_route",
                    return_value={"from": 1, "goal": 2, "legs": [{"map": 1, "portal": "hunt"}]},
                ),
                patch.object(bot_supply, "open_shop"),
                patch.object(bot_supply, "close_shop"),
                patch.object(bot_supply, "purchase_equipment_at_open_shop", side_effect=purchase),
                patch.object(
                    bot_supply,
                    "read_inventory",
                    return_value={
                        "items": [],
                        "equipped": [
                            {
                                "slot": -11,
                                "item_id": 1302007,
                                "equipment": {
                                    "instance_fingerprint": fingerprint,
                                    "object_ref": reference.replace("|1|3|", "|-1|-11|"),
                                },
                            }
                        ],
                    },
                ),
                patch.object(bot_supply, "send_local_bot_command") as resumed,
            ):
                report = bot_supply.supply_cycle("container", WORKFLOW_CONTROLLER, True, 0)
            self.assertEqual("partial_stopped", report["status"])
            self.assertEqual({"2000002": 400}, report["deficits"])
            self.assertEqual(["authorize", "publish", "withdraw"], order)
            publish.assert_called_once_with("container", post_equipment_plan)
            resumed.assert_not_called()
            self.assertEqual("resident_equipped", json.loads(equipment_receipt.read_text())["status"])
            cycle_receipt = json.loads((bot_dir / f"supply-cycle-{handoff_id}.json").read_text())
            self.assertEqual("partial_stopped", cycle_receipt["status"])

    def test_scoped_automatic_idle_uses_hunt_handshake_without_hunt_route(self) -> None:
        handoff_id = WORKFLOW_CONTROLLER + "-93"
        events = [
            {
                "type": "supply/low",
                "data": {
                    "version": 2,
                    "session_id": WORKFLOW_CONTROLLER,
                    "handoff_id": handoff_id,
                    "reason": "low",
                    "items": [{"item_id": 2000000, "threshold": 5}],
                },
            },
            {
                "type": "supply/retreat",
                "data": {
                    "version": 2,
                    "session_id": WORKFLOW_CONTROLLER,
                    "result": "arrived",
                    "automatic": True,
                    "resume_kind": "idle",
                    "map_id": 1,
                    "goal": 1,
                    "handoff_mode": "scoped",
                    "handoff_id": handoff_id,
                    "character_id": 7,
                    "scene_generation": 17,
                },
            },
        ]
        settings = {
            "cleanup": None,
            "towns": [1],
            "safe_map": 1,
            "max_cost": 5000,
            "max_count": 100,
            "equipment_enabled": False,
            "equipment_max_cost": 0,
            "equipment_mesos_reserve": 0,
            "equipment_shops": [],
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "bot"
            bot_dir.mkdir()
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text("".join(json.dumps(event) + "\n" for event in events))
            with (
                patch.dict(
                    os.environ,
                    {
                        bot_supply.SCOPED_SUPPLY_ENV: "1",
                        bot_supply.SCOPED_SUPPLY_HANDOFF_ENV: handoff_id,
                        bot_supply.WORKFLOW_CHARACTER_ENV: "7",
                        "BEIDOU_CONTROL_LEASE_TOKEN": WORKFLOW_TOKEN,
                    },
                    clear=True,
                ),
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply, "supply_config", return_value=settings),
                patch.object(bot_supply, "cli_json", return_value=workflow_status()),
                patch.object(bot_supply, "read_character", side_effect=[{"map_id": 1}, {"map_id": 1}]),
                patch.object(bot_supply, "supply_plan", return_value={"shop_map": 1}),
                patch.object(bot_supply, "restock", return_value={"after": {"safe_to_resume": True}}),
                patch.object(bot_supply, "planned_route") as planned,
                patch.object(bot_supply, "route_payload") as route_payload,
                patch.object(
                    bot_supply,
                    "send_local_bot_command",
                    return_value=bot_supply.LocalBotCommand("resume", 1, bot_dir / "queue/slot1.cmd"),
                ) as sent,
                patch.object(bot_supply, "_local_bot_resumed", return_value=True) as resumed,
            ):
                report = bot_supply.supply_cycle("container", WORKFLOW_CONTROLLER, True, 0)
            self.assertEqual("idle", report["resume_kind"])
            planned.assert_not_called()
            route_payload.assert_not_called()
            sent.assert_called_once_with(
                "container", "hunt", ttl_seconds=2, session_id=WORKFLOW_CONTROLLER, character_id="7"
            )
            resumed.assert_called_once_with("container", WORKFLOW_CONTROLLER, expected_mode="idle")

    def test_scoped_cycle_ignores_arrival_for_a_different_handoff(self) -> None:
        handoff_id = WORKFLOW_CONTROLLER + "-92"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bot_dir = root / "bot"
            bot_dir.mkdir()
            (bot_dir / "plan.conf").write_text("hunt_map=2\nsafe_map=1\n")
            (bot_dir / "events.jsonl").write_text(
                json.dumps(
                    {
                        "type": "supply/low",
                        "data": {
                            "session_id": WORKFLOW_CONTROLLER,
                            "request_id": "low-2",
                            "handoff_id": handoff_id,
                            "reason": "low",
                            "items": [{"item_id": 2000000, "threshold": 5}],
                        },
                    }
                )
                + "\n"
                + json.dumps(
                    {
                        "type": "supply/retreat",
                        "data": {
                            "session_id": WORKFLOW_CONTROLLER,
                            "request_id": "low-2",
                            "result": "arrived",
                            "map_id": 1,
                            "goal": 1,
                            "handoff_mode": "scoped",
                            "handoff_id": WORKFLOW_CONTROLLER + "-other",
                            "character_id": 7,
                            "scene_generation": 17,
                        },
                    }
                )
                + "\n"
            )
            with (
                patch.dict(
                    os.environ,
                    {
                        bot_supply.SCOPED_SUPPLY_ENV: "1",
                        bot_supply.SCOPED_SUPPLY_HANDOFF_ENV: handoff_id,
                        bot_supply.WORKFLOW_CHARACTER_ENV: "7",
                        "BEIDOU_CONTROL_LEASE_TOKEN": WORKFLOW_TOKEN,
                    },
                    clear=True,
                ),
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(
                    bot_supply,
                    "supply_config",
                    return_value={
                        "cleanup": None,
                        "towns": [1],
                        "safe_map": 1,
                        "max_cost": 1,
                        "max_count": 1,
                        "equipment_enabled": False,
                        "equipment_max_cost": 0,
                        "equipment_mesos_reserve": 0,
                        "equipment_shops": [],
                    },
                ),
                patch.object(bot_supply, "cli_json") as cli,
            ):
                with self.assertRaisesRegex(SystemExit, "补给交接或撤退到达"):
                    bot_supply.supply_cycle("container", WORKFLOW_CONTROLLER, False, 0)
            cli.assert_not_called()

    def test_scoped_shop_interaction_projects_current_scene_before_request(self) -> None:
        from beidou_pilot.workflow_window import INTERACTION_ENV, WorkflowWindow

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            window = WorkflowWindow.from_status(root, "supply", WORKFLOW_TOKEN, workflow_status())
            assert window is not None
            calls = []

            def request(_workbench, *arguments):
                calls.append(arguments)
                if arguments[:2] in (("shop", "buy"), ("shop", "sell")):
                    self.assertEqual(WORKFLOW_TOKEN, os.environ.get(INTERACTION_ENV))
                    return {"completed": True}
                return workflow_status()

            def close(_workbench, *arguments):
                self.assertEqual(("shop", "close"), arguments)
                self.assertEqual(WORKFLOW_TOKEN, os.environ.get(INTERACTION_ENV))
                return subprocess.CompletedProcess([], 0, '{"data":{"closed":true}}', "")

            with (
                patch.dict(os.environ, {"BEIDOU_CONTROL_LEASE_TOKEN": WORKFLOW_TOKEN}, clear=True),
                patch.object(bot_supply, "cli_json", side_effect=request),
                patch.object(bot_supply, "workbench", side_effect=close),
                bot_supply._use_scoped_supply_window(window),
            ):
                self.assertEqual({"completed": True}, bot_supply.buy("container", 2000000, 1))
                self.assertEqual({"completed": True}, bot_supply.sell("container", 4000999, 1))
                bot_supply.close_shop("container")
            self.assertEqual(
                [
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                    ("shop", "buy", "2000000", "--count", "1"),
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                    ("shop", "sell", "4000999", "--count", "1"),
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                    ("script", "status", "--session", WORKFLOW_CONTROLLER),
                ],
                calls,
            )
            self.assertTrue(window.path.exists())
            self.assertNotIn(INTERACTION_ENV, os.environ)

    def test_timed_out_pending_hunt_stays_expired_and_retains_unknown_lease(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bot/queue/done").mkdir(parents=True)
            (root / "bot/queue/rejected").mkdir()
            with (
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply.time, "time_ns", return_value=1_700_000_000_000_000_000),
                patch.object(bot_supply.time, "monotonic", side_effect=[0.0, 4.0]),
            ):
                with self.assertRaises(bot_supply.CycleError) as raised:
                    bot_supply.send_local_bot_command("container", "hunt", ttl_seconds=2)
            self.assertTrue(raised.exception.retain_lease)
            pending = (root / "bot/queue/slot1.cmd").read_text(encoding="utf-8")
            self.assertIn("ttl=2\n", pending)
            self.assertIn("仍在待领取槽", str(raised.exception))

    def test_timeout_observation_never_moves_a_foreign_reused_slot(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            queue = root / "bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()
            original_command_id = bot_supply._command_id
            swapped = False

            def observe_then_reuse(path: Path) -> str | None:
                nonlocal swapped
                observed = original_command_id(path)
                if path.name == "slot1.cmd" and not swapped:
                    swapped = True
                    path.unlink()
                    path.write_text(
                        "id=foreign-command\nkind=status\nttl=30\nsource=test\ncreated_ms=1\n",
                        encoding="utf-8",
                    )
                return observed

            with (
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply.time, "time_ns", return_value=1_700_000_000_000_000_003),
                patch.object(bot_supply.time, "monotonic", side_effect=[0.0, 4.0]),
                patch.object(bot_supply, "_command_id", side_effect=observe_then_reuse),
            ):
                with self.assertRaises(bot_supply.CycleError) as raised:
                    bot_supply.send_local_bot_command("container", "hunt", ttl_seconds=2)
            self.assertTrue(raised.exception.retain_lease)
            self.assertEqual(original_command_id(queue / "slot1.cmd"), "foreign-command")
            self.assertEqual(list(queue.glob("*.cancelled")), [])

    def test_timed_out_claimed_hunt_keeps_unknown_lease_and_short_ttl(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            queue = root / "bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()

            def claim(_seconds: float) -> None:
                (queue / "slot1.cmd").rename(queue / "slot1.processing")

            with (
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply.time, "time_ns", return_value=1_700_000_000_000_000_001),
                patch.object(bot_supply.time, "monotonic", side_effect=[0.0, 1.0, 4.0]),
                patch.object(bot_supply.time, "sleep", side_effect=claim),
            ):
                with self.assertRaises(bot_supply.CycleError) as raised:
                    bot_supply.send_local_bot_command("container", "hunt", ttl_seconds=2)
            self.assertTrue(raised.exception.retain_lease)
            processing = (queue / "slot1.processing").read_text(encoding="utf-8")
            self.assertIn("ttl=2\n", processing)
            self.assertNotIn("保持停手", str(raised.exception))
            self.assertTrue(bot_supply._retain_resume_lease(raised.exception, cancelled=True))

    def test_done_hunt_receipt_returns_exact_command_identity_for_state_verification(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            queue = root / "bot/queue"
            (queue / "done").mkdir(parents=True)
            (queue / "rejected").mkdir()

            def complete(_seconds: float) -> None:
                command = queue / "slot1.cmd"
                command_id = next(
                    line.removeprefix("id=")
                    for line in command.read_text(encoding="utf-8").splitlines()
                    if line.startswith("id=")
                )
                command.unlink()
                (queue / "done" / command_id).write_text("ok\n", encoding="utf-8")

            with (
                patch.object(bot_supply, "CLIENT_ROOT", root),
                patch.object(bot_supply.time, "time_ns", return_value=1_700_000_000_000_000_002),
                patch.object(bot_supply.time, "monotonic", side_effect=[0.0, 1.0, 4.0]),
                patch.object(bot_supply.time, "sleep", side_effect=complete),
            ):
                command = bot_supply.send_local_bot_command("container", "hunt", ttl_seconds=2)
            self.assertEqual(command.slot, 1)
            self.assertEqual(command.command_id, "supply_1700000000000000002_" + str(os.getpid()))

    def test_local_resume_cancel_requires_target_and_global_release(self) -> None:
        released = {
            "script": {"id": "new-session", "status": "cancelled", "control_released": True},
            "scripts": [
                {"id": "new-session", "status": "cancelled", "control_released": True},
                {"id": "other", "status": "failed", "control_released": False},
            ],
            "held_keys": [],
        }
        with patch.object(bot_supply, "cli_json", side_effect=[{}, released]):
            self.assertFalse(bot_supply._cancel_local_session("container", "new-session"))
        released["scripts"][1]["control_released"] = True
        released["scripts"][1]["status"] = "rejected"
        with patch.object(bot_supply, "cli_json", side_effect=[{}, released]):
            self.assertTrue(bot_supply._cancel_local_session("container", "new-session"))

    def test_container_resume_sequence_confirms_session_and_cancels_on_post_start_failure(self) -> None:
        source = Path(bot_supply.__file__).read_text(encoding="utf-8")
        start = source.index('cli_json(workbench_name, "script", "start")')
        hunt = source.index("resume_command = send_local_bot_command(", start)
        confirm = source.index("_local_bot_resumed(workbench_name, resume_session, expected_mode=", hunt)
        self.assertIn("CLIENT_ROOT is not None and workflow_window is None", source[:start])
        self.assertIn(
            "resume_session = session_id if workflow_window is not None else started_session", source[start:hunt]
        )
        self.assertIn("session_id=resume_session", source[hunt:confirm])
        self.assertIn("character_id=os.environ.get(WORKFLOW_CHARACTER_ENV)", source[hunt:confirm])
        cancel = source.index("_cancel_local_session(workbench_name, started_session, started_survival)", confirm)
        self.assertLess(start, hunt)
        self.assertLess(hunt, confirm)
        self.assertLess(confirm, cancel)
        error = bot_supply.CycleError("cancel unknown", retain_lease=True)
        self.assertTrue(error.retain_lease)
        error = bot_supply.CycleError("cancelled", retain_lease=False)
        self.assertFalse(error.retain_lease)


if __name__ == "__main__":
    unittest.main()
