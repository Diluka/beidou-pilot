"""用原版格式 IMG 夹具和开发服实测读数验证无 UI 充值报价。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch

from beidou_pilot import shop
from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from test.img_fixture import Real, write_img


def group(slot, item_id, quantity):
    return {"inventory_type": 2, "slot": slot, "item_id": item_id, "quantity": quantity}


def offer(item_id, price=500):
    return {"item_id": item_id, "bundle_quantity": 1, "unit_price": price, "raw_price": price}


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
        self.store = dict(stamp, open=True, buy_items=[], sell_items=[])
        domains = {
            "shop": self.store,
            "inventory": self.inventory,
            "observe": dict(stamp, character=self.actor),
            "character": self.learned,
        }
        self.backend.read.side_effect = lambda domain, *args: domains[domain]

    def read(self):
        return shop.read_shop(self.backend, include_recharges=True, names=False)

    def test_dev_slot_one_before_and_after_recharge(self):
        # 1 级新手低于道具 reqLevel，但仍可取得原槽报价。实测金币 5050000 → 5049844。
        self.assertEqual(
            self.read()["recharges"], [{"item_id": 2070000, "slot": 1, "quantity": 1, "capacity": 500, "cost": 156}]
        )
        self.inventory["items"] = [group(1, 2070000, 500), group(2, 2330000, 100), group(3, 2070000, 300)]
        self.assertEqual(
            self.read()["recharges"],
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
                    self.read()["recharges"],
                    [
                        {"item_id": 2070000, "slot": 2, "quantity": 500, "capacity": capacity, "cost": cost},
                        {"item_id": 2330000, "slot": 3, "quantity": 800, "capacity": 830, "cost": 10},
                    ],
                )

    def test_empty_groups_halfway_rounds_up_and_missing_prices_are_not_invented(self):
        self.inventory["items"] = [group(slot, 2070000 + slot, 0) for slot in range(1, 6)] + [group(6, 2070001, 63)]
        self.assertEqual(
            self.read()["recharges"],
            [
                {"item_id": 2070001, "slot": 1, "quantity": 0, "capacity": 64, "cost": 66},
                {"item_id": 2070001, "slot": 6, "quantity": 63, "capacity": 64, "cost": 2},
            ],
        )

    def test_verified_no_rechargeable_groups_needs_only_inventory(self):
        self.inventory["items"] = [group(1, 2060000, 100), {"inventory_type": 4, "slot": 1, "item_id": 4161001}]
        self.store["buy_items"] = [offer(2000001), offer(2330000, 0), dict(offer(2070000), bundle_quantity=2)]
        with patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened:
            view = self.read()
        self.assertEqual((view["recharges"], view["groups"]), ([], []))
        self.assertEqual(self.backend.read.call_args_list, [call("shop"), call("inventory", "--type", "2")])
        opened.assert_not_called()

    def test_star_quotes_only_open_one_group_and_share_one_mastery_observation(self):
        data = self.backend.root / "Data"
        for unrelated in ("String/Consume.img", "Item/Etc/0400.img", "Item/Consume/0233.img"):
            path = data / unrelated
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"invalid")
        self.inventory["items"].append(group(2, 2070001, 63))
        self.store["buy_items"] = [offer(2070000), offer(2330001), dict(offer(2330000), raw_price=501)]
        with patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened:
            view = self.read()
        opened.assert_called_once_with(data / "Item/Consume/0207.img", single_file=True)
        self.assertEqual([row["cost"] for row in view["recharges"]], [156, 2])
        self.assertEqual(view["groups"], [{"item_id": 2070000, "capacity": 500, "cost": 500}])
        self.assertEqual(
            self.backend.read.call_args_list,
            [call("shop"), call("inventory", "--type", "2"), call("observe"), call("character")],
        )

    def test_needed_group_failure_recovers_on_a_later_request(self):
        path = self.backend.root / "Data/Item/Consume/0207.img"
        path.write_bytes(b"invalid")
        with self.assertRaises(ClientError) as caught:
            self.read()
        self.assertEqual(caught.exception.code, "metadata_unreadable")
        write_img(path, {"02070000": {"info": {"unitPrice": 1, "slotMax": 500}}})
        self.assertEqual(self.read()["recharges"][0]["cost"], 499)

    def test_display_names_are_independent_of_recharge_eligibility(self):
        write_img(self.backend.root / "Data/String/Consume.img", {"2070000": {"name": "海星镖"}})
        self.store["buy_items"] = [offer(2070000)]
        view = shop.read_shop(self.backend, include_recharges=True)
        self.assertEqual(view["buy_items"][0]["name"], "海星镖")
        self.assertEqual(view["recharges"][0]["cost"], 156)

    def test_eligible_offers_without_stock_track_current_mastery(self):
        self.inventory["items"] = []
        self.store["buy_items"] = [offer(2070000), offer(2330000)]
        self.assertEqual([row["capacity"] for row in self.read()["groups"]], [500, 800])
        self.actor["job"] = 1411
        self.learned["skills"] = {"14100000": {"level": 8}, "5200000": {"level": 3}}
        self.assertEqual([row["capacity"] for row in self.read()["groups"]], [580, 830])
        self.learned["skills_complete"] = False
        with self.assertRaises(ClientError):
            self.read()

    def test_basic_capacity_requires_slot_max_not_recharge_price(self):
        consume = self.backend.root / "Data/Item/Consume"
        write_img(consume / "0207.img", {"02070000": {"info": {"slotMax": 500}}})
        write_img(consume / "0233.img", {"02330000": {"info": {"unitPrice": Real(0.3)}}})
        self.store["buy_items"] = [offer(2070000), offer(2330000)]
        view = self.read()
        self.assertEqual(view["groups"], [{"item_id": 2070000, "capacity": 500, "cost": 500}])
        self.assertEqual(view["recharges"], [])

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
                    self.read()
                self.assertEqual(caught.exception.code, "inventory_unavailable")

    def test_shop_and_inventory_must_belong_to_the_same_scene_before_loading_prices(self):
        self.store["buy_items"] = [offer(2070000)]
        for change in ({"scene_generation": 1}, {"instance_id": "stale"}):
            with (
                self.subTest(change=change),
                patch.dict(self.store, change),
                patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened,
            ):
                with self.assertRaises(ClientError) as caught:
                    self.read()
                self.assertEqual(caught.exception.code, "observation_changed")
                opened.assert_not_called()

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
                    self.read()
                self.assertEqual(caught.exception.code, "skills_unavailable")
