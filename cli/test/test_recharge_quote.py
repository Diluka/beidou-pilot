"""用原版格式 IMG 夹具和开发服实测读数验证无 UI 充值报价。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from beidou_pilot.recharge_quote import capacities, quotes
from test.img_fixture import Real, write_img


def group(slot, item_id, quantity):
    return {"inventory_type": 2, "slot": slot, "item_id": item_id, "quantity": quantity}


class RechargeQuoteTest(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        root = Path(self.enterContext(TemporaryDirectory()))
        self.backend = Mock(spec=Backend, root=root)
        consume = root / "Data/Item/Consume"
        write_img(
            consume / "0207.img",
            {
                "02070000": {"info": {"reqLevel": 10, "price": 250, "slotMax": 500, "unitPrice": Real(0.3)}},
                "02070001": {"info": {"slotMax": 64, "unitPrice": Real(1.015625)}},
                "02070002": {"info": {"price": 250, "slotMax": 500}},
                "02070003": {"info": {"unitPrice": 2}},
                "02070004": {"info": {"slotMax": 500, "unitPrice": 0}},
            },
        )
        write_img(
            consume / "0233.img",
            {"02330000": {"info": {"reqLevel": 10, "price": 250, "slotMax": 800, "unitPrice": Real(0.3)}}},
        )
        stamp = {"instance_id": "test", "scene_generation": 2, "native_values_valid": True, "unavailable": []}
        self.inventory = dict(stamp, checksums_valid=True, capacities={"2": 24}, items=[group(1, 2070000, 1)])
        self.actor = {"id": 8, "level": 1, "job": 0}
        self.learned = dict(stamp, character_id=8, skills_complete=True, skills={"12": {"level": 0}})
        domains = {
            "inventory": self.inventory,
            "observe": dict(stamp, character=self.actor),
            "character": self.learned,
        }
        self.backend.read.side_effect = lambda domain, *args: domains[domain]

    def test_dev_slot_one_before_and_after_recharge(self):
        # 1 级新手低于道具 reqLevel，但仍可取得原槽报价。实测金币 5050000 → 5049844。
        self.assertEqual(
            quotes(self.backend), [{"item_id": 2070000, "slot": 1, "quantity": 1, "capacity": 500, "cost": 156}]
        )
        self.inventory["items"] = [group(1, 2070000, 500), group(2, 2330000, 100), group(3, 2070000, 300)]
        self.assertEqual(
            quotes(self.backend),
            [
                {"item_id": 2330000, "slot": 2, "quantity": 100, "capacity": 800, "cost": 219},
                {"item_id": 2070000, "slot": 3, "quantity": 300, "capacity": 500, "cost": 63},
            ],
        )

    def test_mastery_depends_on_job_and_group_type(self):
        self.inventory["items"] = [group(2, 2070000, 500), group(3, 2330000, 800)]
        self.learned["skills"] = {"4100000": {"level": 2}, "14100000": {"level": 4}, "5200000": {"level": 3}}
        for job, capacity, cost in ((412, 520, 7), (1412, 540, 13)):
            with self.subTest(job=job):
                self.actor["job"] = job
                self.assertEqual(
                    quotes(self.backend),
                    [
                        {"item_id": 2070000, "slot": 2, "quantity": 500, "capacity": capacity, "cost": cost},
                        {"item_id": 2330000, "slot": 3, "quantity": 800, "capacity": 830, "cost": 10},
                    ],
                )

    def test_empty_groups_halfway_rounds_up_and_missing_prices_are_not_invented(self):
        self.inventory["items"] = [group(slot, 2070000 + slot, 0) for slot in range(1, 6)] + [group(6, 2070001, 63)]
        self.assertEqual(
            quotes(self.backend),
            [
                {"item_id": 2070001, "slot": 1, "quantity": 0, "capacity": 64, "cost": 66},
                {"item_id": 2070001, "slot": 6, "quantity": 63, "capacity": 64, "cost": 2},
            ],
        )

    def test_verified_no_rechargeable_groups_needs_only_inventory(self):
        self.inventory["items"] = [group(1, 2060000, 100), {"inventory_type": 4, "slot": 1, "item_id": 4161001}]
        self.assertEqual(quotes(self.backend), [])
        self.assertEqual(self.backend.read.call_args_list, [call("inventory", "--type", "2")])

    def test_basic_capacity_without_inventory_tracks_current_mastery(self):
        self.inventory["items"] = None
        self.assertEqual(capacities(self.backend), {2070000: 500, 2330000: 800})
        self.actor["job"] = 1411
        self.learned["skills"] = {"14100000": {"level": 8}, "5200000": {"level": 3}}
        self.assertEqual(capacities(self.backend), {2070000: 580, 2330000: 830})
        self.assertEqual(self.backend.read.call_args_list, [call("observe"), call("character")] * 2)
        self.learned["skills_complete"] = False
        with self.assertRaises(ClientError):
            capacities(self.backend)

    def test_basic_capacity_requires_slot_max_not_recharge_price(self):
        consume = self.backend.root / "Data/Item/Consume"
        write_img(consume / "0207.img", {"02070000": {"info": {"slotMax": 500}}})
        write_img(consume / "0233.img", {"02330000": {"info": {"unitPrice": Real(0.3)}}})
        self.assertEqual(capacities(self.backend), {2070000: 500})
        self.assertEqual(quotes(self.backend), [])

    def test_unverified_inventory_is_not_an_empty_result(self):
        for overrides in (
            {"checksums_valid": False},
            {"native_values_valid": False},
            {"unavailable": ["stale"]},
            {"capacities": {}},
            {"items": None},
            {"items": [group(1, 2070000, None)]},
            {"items": [group(1, 2070000, 1), group(1, 2070000, 2)]},
            {"items": [group(25, 2070000, 1)]},
        ):
            with self.subTest(overrides=overrides), patch.dict(self.inventory, overrides):
                with self.assertRaises(ClientError) as caught:
                    quotes(self.backend)
                self.assertEqual(caught.exception.code, "inventory_unavailable")

    def test_incomplete_mastery_and_changed_identity_are_not_zero_mastery(self):
        for overrides in (
            {"native_values_valid": False},
            {"skills_complete": False},
            {"skills": {"4100000": {"level": None}}},
            {"character_id": 9},
            {"scene_generation": 3},
            {"instance_id": "changed"},
        ):
            with self.subTest(overrides=overrides), patch.dict(self.learned, overrides):
                with self.assertRaises(ClientError) as caught:
                    quotes(self.backend)
                self.assertEqual(caught.exception.code, "skills_unavailable")
