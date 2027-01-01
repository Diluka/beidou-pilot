"""Supply projection contracts using original-format IMG fixtures and a real generated index."""

import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from beidou_pilot.supply_catalog import prepare
from test.img_fixture import Real, write_img
from tools.shop_index import build_index


class SupplyCatalogTest(unittest.TestCase):
    def setUp(self) -> None:
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.backend = Mock(spec=Backend, root=root)
        self.path = root / "bot/supply.tsv"
        self.bot = root / "role" / "bot"
        self.bot.mkdir(parents=True)
        self.guard = self.bot / "trade-guard.state"
        self.limits = {
            "version": 1,
            "sale_count": 2000,
            "sale_mesos": 100000,
            "sale_ids": [],
            "buy_mesos": 0,
            "keep_mesos": 0,
            "offers": [],
        }
        self.source = root / "shops.json"
        self.enterContext(
            patch.dict(
                os.environ,
                BEIDOU_SHOP_INDEX=str(self.source),
                BEIDOU_SHOP_SERVER_VERSION="dev",
                BEIDOU_BOT_ROOT=str(self.bot),
            )
        )
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        consume = root / "Data/Item/Consume"
        self.consume = consume
        write_img(
            consume / "0200.img",
            {
                "02000001": {"info": {"price": 80}, "spec": {"hp": 150}},
                "02000002": {"info": {"slotMax": 150, "reqLevel": 10}, "spec": {"hpR": 50, "mpR": 25}},
                "02000003": {"info": {}, "spec": {"mp": "1\t2"}},
                "02000004": {"info": {}, "spec": {"hp": 200, "consumeOnPickup": 1}},
                "02000005": {"info": {"slotMax": 0}, "spec": {"mp": 50}},
            },
        )
        write_img(consume / "0203.img", {"02030000": {"info": {}}, "02030004": {"info": {}}})
        write_img(consume / "0206.img", {"02060000": {"info": {"slotMax": 2000}}, "02061000": {"info": {}}})
        write_img(
            consume / "0207.img",
            {
                "02070000": {"info": {"slotMax": 500, "reqLevel": 10, "unitPrice": Real(0.3)}},
                "02070015": {"info": {"slotMax": 1000, "reqLevel": 10, "price": 1, "notSale": 1}},
            },
        )
        write_img(consume / "0212.img", {"02120000": {"info": {"slotMax": 200}}, "02120001": {"info": {}}})
        write_img(consume / "0233.img", {"02330000": {"info": {"slotMax": 800, "reqLevel": 10}}})
        shop = {
            "entry": "ordinary",
            "npc_id": 10,
            "shop_id": 20,
            "item_ids": [2120000, 2030000, 2000001, 2000001, 2061000, 2000003, 2070000],
            "buys": {"status": "unknown", "inventory_types": None, "limits": []},
        }
        self.index = build_index(
            {
                "version": "dev",
                "shops": [
                    shop,
                    dict(shop, npc_id=11, entry="scripted"),
                    dict(shop, npc_id=12, item_ids=None),
                    dict(shop, npc_id=13),
                    dict(shop, npc_id=13, shop_id=21),
                ],
            },
            {
                "version": "client",
                "coverage": {"maps_without_static_mobs": [1, 3]},
                "placements": [
                    {"map_id": mid, "npc_id": npc, "x": i, "y": 0}
                    for i, (mid, npc) in enumerate([(1, 10), (2, 10), (3, 10), (3, 10), (1, 11), (1, 12), (1, 13)])
                ],
            },
        )
        self.source.write_text(json.dumps(self.index))

    def merchandise(self) -> tuple[list[str], list[str], list[str]]:
        header, *lines = self.path.read_text().splitlines()
        _, _, item_count, shop_count = map(int, header.split("\t"))
        return lines[:item_count], lines[item_count : item_count + shop_count], lines[item_count + shop_count :]

    def test_first_job_claw_only_needs_stars_and_fixed_supplies(self) -> None:
        for name in ("0206.img", "0233.img", "0243.img"):
            (self.consume / name).write_bytes(b"invalid")
        with (
            patch("beidou_pilot.supply_catalog.ImgDirectory", wraps=ImgDirectory) as opened,
            patch.object(ImgDirectory, "read_tree", autospec=True, side_effect=ImgDirectory.read_tree) as read,
        ):
            self.assertIsNone(prepare(self.backend, self.path, job=400, weapon_id=1472061, maintenance=True))
        self.assertCountEqual([c.args[0].name for c in opened.call_args_list], ["0200.img", "0207.img", "0212.img"])
        self.assertCountEqual(
            [c.args[1] for c in read.call_args_list if c.args[0].path.name in ("0203.img", "0212.img")],
            [("02120000", "info")],
        )
        self.assertEqual(
            self.path.read_text(),
            (
                "1\t2120000\t5\t1\n"
                "2000001\t100\t0\t150\t0\t0\t0\n"
                "2000002\t150\t10\t0\t0\t50\t25\n"
                "2070000\t500\t10\t0\t0\t0\t0\t1\n"
                "2070015\t1000\t10\t0\t0\t0\t0\t0\n"
                "2120000\t200\t0\t0\t0\t0\t0\n"
                "1\t10\t20\t3\t2000001\t2070000\t2120000\n"
            ),
        )
        self.backend.read.assert_not_called()

    def test_only_applicable_ammunition_is_loaded_on_start_or_resume(self) -> None:
        write_img(
            self.consume / "0206.img",
            {"02060000": {"info": {"slotMax": 2000}}, "02061000": {"info": {"slotMax": 2000}}},
        )
        for job, weapon_id, groups in (
            (300, 1452000, {206}),
            (320, 1462000, {206}),
            (400, 1472063, {206}),
            (520, 1492000, {233}),
            (0, 1302000, {233}),
            (500, 1482000, {233}),
            (520, 1302000, {233}),
            (521, 1482000, {233}),
            (522, 1482000, {233}),
            (510, 1482000, set()),
            (100, 1322005, set()),
            (420, 1332000, set()),
            (231, None, set()),
            (400, None, {206, 207}),
            (None, None, {206, 207, 233}),
        ):
            with (
                self.subTest(job=job, weapon=weapon_id),
                patch("beidou_pilot.supply_catalog.ImgDirectory", wraps=ImgDirectory) as opened,
            ):
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=weapon_id, maintenance=True))
                self.assertCountEqual([int(c.args[0].stem) for c in opened.call_args_list], [200, 212, *groups])
                items, shops, _ = self.merchandise()
                ids = {int(line.split("\t", 1)[0]) for line in items}
                self.assertEqual({i // 10000 for i in ids} & {206, 207, 233}, groups)
                self.assertEqual(2061000 in ids, 206 in groups)
                self.assertEqual("2061000" in shops[0].split("\t"), 206 in groups)
                self.assertEqual("2070000" in shops[0].split("\t"), 207 in groups)
        self.backend.read.assert_not_called()

    def test_limited_controller_prepares_only_recovery_without_shop_or_inventory(self) -> None:
        with (
            patch("beidou_pilot.supply_catalog.ImgDirectory", wraps=ImgDirectory) as opened,
            patch("beidou_pilot.supply_catalog.load_index", side_effect=AssertionError("不需要商店索引")),
            patch("beidou_pilot.commerce_catalog.settings", side_effect=AssertionError("不需要交易策略")),
        ):
            self.assertIsNone(prepare(self.backend, self.path, job=400, weapon_id=1472061, maintenance=False))
        self.backend.read.assert_not_called()
        self.assertEqual([c.args[0].name for c in opened.call_args_list], ["0200.img"])
        self.assertEqual(
            self.path.read_text(), "2\t2120000\t2\t0\n2000001\t100\t0\t150\t0\t0\t0\n2000002\t150\t10\t0\t0\t50\t25\n"
        )

    def test_ammo_corruption_disables_its_offer_but_keeps_medicine(self) -> None:
        (self.consume / "0207.img").write_bytes(b"invalid")
        self.assertEqual(
            prepare(self.backend, self.path, job=400, weapon_id=1472061, maintenance=True), "supply_catalog_unavailable"
        )
        items, shops, _ = self.merchandise()
        self.assertIn("2000001\t100\t0\t150\t0\t0\t0", items)
        self.assertIn("1\t10\t20\t2\t2000001\t2120000", shops)
        self.assertNotIn("2070000", self.path.read_text())

    def test_other_base_ammo_only_proves_recharge_not_purchase_or_sale(self) -> None:
        self.commerce_index(only_offer=2330000)
        (self.consume / "0233.img").write_bytes(b"invalid")
        self.assertIsNone(prepare(self.backend, self.path, job=400, weapon_id=1472061, maintenance=True))
        items, shops, _ = self.merchandise()
        self.assertIn("2070000\t500\t10\t0\t0\t0\t0\t1", items)
        self.assertEqual(shops, ["1\t10\t20\t0\t8"])
        self.assertNotIn("2330000", self.path.read_text())
        self.backend.read.assert_not_called()

    def test_weapon_slot_is_reused_without_reading_unrelated_categories(self) -> None:
        self.commerce_index()
        self.backend.read.return_value = {
            "items": [{"item_id": 1492000}, {"item_id": 4030000}, {"item_id": 4161001}],
            "equipped": [{"item_id": 1472063, "slot": -11}],
        }
        data = self.backend.root / "Data/Item/Etc"
        write_img(data / "0403.img", {"04030000": {"info": {"price": 1}}})
        write_img(data / "0416.img", {"04161001": {"info": {"price": 1}}})
        with (
            patch("beidou_pilot.supply_catalog.ImgDirectory", wraps=ImgDirectory) as opened,
            patch("beidou_pilot.commerce_catalog.ImgDirectory", wraps=ImgDirectory) as trades,
        ):
            self.assertIsNone(prepare(self.backend, self.path, job=400, weapon_id=None, maintenance=True))
        self.backend.read.assert_called_once_with("inventory", "--type", "1", "--type", "4", "--equipped")
        self.assertCountEqual([int(c.args[0].stem) for c in opened.call_args_list], [200, 203, 206, 207, 212, 233])
        items, _, _ = self.merchandise()
        self.assertFalse(any(row.startswith(("207", "233")) for row in items))
        trades.assert_not_called()

    def test_no_fallback_to_another_version_or_unverified_location(self) -> None:
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        items = self.path.read_text().splitlines()[1:-1]
        for setting in (
            "missing",
            "missing_file",
            "unknown_version",
            "mismatch",
            "malformed",
            "no_coverage",
            "no_safe_maps",
        ):
            with self.subTest(setting=setting), patch.dict(os.environ):
                if setting == "missing":
                    os.environ.pop("BEIDOU_SHOP_INDEX")
                elif setting == "missing_file":
                    os.environ["BEIDOU_SHOP_INDEX"] = str(self.source.with_name("shop-index-live.json"))
                elif setting == "unknown_version":
                    os.environ.pop("BEIDOU_SHOP_SERVER_VERSION")
                elif setting == "mismatch":
                    os.environ["BEIDOU_SHOP_SERVER_VERSION"] = "other"
                elif setting == "malformed":
                    self.source.write_text("{}")
                else:
                    coverage = self.index["source_metadata"]["placements"]["coverage"]
                    coverage["maps_without_static_mobs"] = [] if setting == "no_safe_maps" else [True]
                    self.source.write_text(json.dumps(self.index))
                self.assertEqual(
                    prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True),
                    "supply_catalog_unavailable",
                )
                self.assertEqual(self.path.read_text().splitlines(), [f"2\t2120000\t{len(items)}\t0", *items])

    def test_missing_item_data_never_publishes_a_catalog(self) -> None:
        self.backend.root = self.backend.root / "empty"
        with self.assertRaises(ClientError) as caught:
            prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True)
        self.assertEqual(caught.exception.code, "supply_catalog_unavailable")
        self.assertFalse(self.path.exists())

    def test_mixed_recovery_is_marked_for_condition(self) -> None:
        write_img(
            self.backend.root / "Data/Item/Consume/0202.img",
            {"02020001": {"info": {}, "spec": {"hp": 100, "pdd": 5, "time": 30000}}},
        )
        prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True)
        self.assertIn("2020001\t100\t0\t100\t0\t0\t0\t1\n", self.path.read_text())

    def commerce_index(self, *, only_offer: int | None = None) -> None:
        store = {
            "entry": "ordinary",
            "npc_id": 10,
            "shop_id": 20,
            "item_ids": [2000001],
            "buys": {"status": "yes", "inventory_types": [1, 2, 3, 4, 5], "limits": []},
        }
        if only_offer is not None:
            store.update(item_ids=[only_offer], buys={"status": "unknown", "inventory_types": None, "limits": []})
        index = build_index(
            {
                "version": "dev",
                "shops": [
                    store,
                    dict(
                        store,
                        npc_id=11,
                        shop_id=21,
                        item_ids=[1322007, 1322008],
                        buys={"status": "unknown", "inventory_types": [1, 4], "limits": []},
                    ),
                    dict(
                        store,
                        npc_id=12,
                        shop_id=22,
                        item_ids=[],
                        buys={"status": "yes", "inventory_types": [4], "limits": []},
                    ),
                    dict(store, npc_id=13, shop_id=23, entry="scripted", item_ids=[1322007]),
                ],
            },
            {
                "version": "client",
                "coverage": {"maps_without_static_mobs": [1]},
                "placements": [
                    {"map_id": 1, "npc_id": npc, "x": 0, "y": 0} for npc in range(10, 11 if only_offer else 14)
                ],
            },
        )
        self.source.write_text(json.dumps(index))
        self.backend.read.return_value = {"items": [], "equipped": []}

    def test_new_pickups_use_compact_etc_and_consume_facts_without_authorizing_purchases(self) -> None:
        self.commerce_index()
        data = self.backend.root / "Data/Item"
        write_img(
            data / "Etc/0400.img",
            {
                "04000009": {"info": {"price": 100}},
                "04000011": {"info": {"price": 1, "quest": 0}},
                "04000012": {"info": {"notSale": 1}},
                "04000013": {"info": {}},
                "04000014": {},
                "04000015": {"info": {"price": 1, "pquest": 1}},
            },
        )
        write_img(
            data / "Consume/0202.img",
            {
                "02020001": {"info": {"price": 10}, "spec": {"pad": 4, "time": 300}},
                "02020002": {"info": {"price": 20}, "spec": {"moveTo": 0}},
                "02020003": {"info": {"onlyEquip": 1}, "spec": {"foo": 2}},
                "02020004": {"info": {"price": 40}, "spec": {"hp": "0\t0\n"}},
                "02020005": {"info": {"price": 30}},
                "02020006": {"info": {"price": 40}, "spec": {"party": 1, "curse": 1}},
                "02020007": {"info": {"price": 40}, "spec": {"expinc": 5, "consumeOnPickup": 1}},
            },
        )
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        lines = self.path.read_text().splitlines()
        _, shops, commerce = self.merchandise()
        self.assertEqual(shops, ["1\t10\t20\t1\t2000001\t23", "1\t12\t22\t0\t4"])
        self.assertEqual(commerce[0], f"ok\t10000\t1000000\t0\t0\t0\t{len(commerce) - 1}")
        self.assertIn("etc\t0\t4000009\t4000011", lines)
        self.assertIn("etc\t16\t4000012", lines)
        self.assertIn("etc\t8192\t4000015", lines)
        self.assertNotIn("4000013", self.path.read_text())
        self.assertNotIn("4000014", self.path.read_text())
        self.assertIn("2000001\t0\thp=150", lines)
        self.assertIn("2020001\t0\tstat=1", lines)
        self.assertIn("2020002\t0\tmoveTo=0", lines)
        self.assertIn("2020003\t64\tother=1", lines)
        self.assertIn("2020004\t0", lines)
        self.assertIn("2020005\t0", lines)
        self.assertIn("2020006\t0\tspecial=1", lines)
        self.assertIn("2020007\t0\tbuff=1\tspecial=1", lines)

    def test_new_scroll_summon_and_chair_facts_require_plain_metadata_not_just_an_id(self) -> None:
        self.commerce_index()
        write_img(
            self.consume / "0203.img",
            {
                "02030000": {"info": {"price": 200}, "spec": {"moveTo": 999999999}},
                "02030001": {"info": {"price": 250, "quest": 1}, "spec": {"moveTo": 104000000}},
                "02030002": {"info": {"price": 250}, "spec": {"moveTo": 101000000, "script": "unknown"}},
                "02030003": {"info": {"price": 250}, "spec": {"moveTo": 211041500}},
                "02030004": {"info": {"price": 250}, "spec": {"moveTo": 100000000}},
                "02030005": {"info": {"price": 250}, "spec": {"moveTo": Real(103000000)}},
                "02030006": {"info": {"price": -1}, "spec": {"moveTo": 105040300}},
                "02030007": {"info": {"price": 1}, "spec": {"moveTo": 211041500}},
                "02030008": {"info": {"price": 200}, "spec": {"moveTo": 999999999}},
                "02030019": {"info": {"price": 250}, "spec": {"moveTo": 120000000}},
                "02030020": {"info": {"price": 250}, "spec": {"moveTo": 600000000}},
                "02030100": {"info": {"price": 225}, "spec": {"moveTo": 999999999}},
            },
        )
        scroll = {"success": 60, "incPAD": 2, "price": 1}
        write_img(
            self.consume / "0204.img",
            {
                "02044901": {"info": scroll},
                "02044902": {"info": {**scroll, "success": 10, "cursed": 50}},
                "02044903": {"info": {**scroll, "tradeBlock": 1}},
                "02044904": {"info": {**scroll, "quest": 1}},
                "02044905": {"info": {**scroll, "success": 0}},
                "02044906": {"info": {**scroll, "success": 101}},
                "02044907": {"info": {**scroll, "success": "60"}},
                "02044908": {"info": {"incPAD": 1}},
                "02044909": {"info": {**scroll, "script": "unknown"}},
                "02044910": {"info": scroll, "spec": {"script": "unknown"}},
                "02044911": {"info": scroll, "req": {"0": 1492000}},
                "02044912": {"info": {**scroll, "special": {"0": 1}}},
                "02049003": {"info": {"success": 20, "recover": 1}},
                "02049100": {"info": {"success": 60, "randstat": 1}},
            },
        )
        write_img(
            self.consume / "0210.img",
            {"02101001": {"info": {"type": 1}, "mob": {"0": {"id": 1}}}, "02101002": {"info": {"type": 1}}},
        )
        write_img(
            self.consume.parent / "Install/0301.img",
            {
                "03010019": {"info": {"slotMax": 1, "recoveryMP": 60, "tradeBlock": 1}},
                "03010063": {"info": {"slotMax": 1, "recoveryHP": 60}},
                "03010064": {"info": {"price": 1, "slotMax": 1}},
            },
        )
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        items, shops, commerce = self.merchandise()
        self.assertIn("1\t10\t20\t1\t2000001\t23", shops)
        self.assertFalse(any(row.startswith(("203", "204", "210", "301")) for row in items))
        self.assertCountEqual(
            [line for line in commerce if line.startswith("plain\t")],
            [
                "plain\t0\t2030000\t2030004\t2030007\t2030019\t2030020",
                "plain\t1\t2030001",
                "plain\t0\t2044901\t2044902",
                "plain\t8\t2044903",
                "plain\t1\t2044904",
                "plain\t0\t2101001",
                "plain\t8\t3010019",
                "plain\t0\t3010063",
            ],
        )
        self.guard.write_text(json.dumps(self.limits | {"sale_ids": [3010019]}))
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        self.assertEqual(self.merchandise()[2], ["ok\t2000\t100000\t0\t0\t0\t1\t3010019", "plain\t8\t3010019"])

    def test_sale_ammo_is_independent_of_weapon_and_does_not_change_recharge_or_purchase(self) -> None:
        self.commerce_index()
        star = {"price": 20000, "unitPrice": Real(0.8), "slotMax": 800, "incPAD": 27, "reqLevel": 10}
        write_img(
            self.consume / "0207.img",
            {
                "02070006": {"bullet": {}, "info": star},
                "02070007": {"bullet": {}, "info": {**star, "pquest": 1}},
                "02070008": {"bullet": {}, "info": {**star, "slotMax": 0}},
                "02070009": {"bullet": {}, "info": {**star, "unitPrice": "0.8"}},
                "02070010": {"bullet": {}, "info": {**star, "proc": 1}},
                "02070011": {"bullet": {}, "info": star, "spec": {"script": "special"}},
                "02070012": {"info": star},
                "02070013": {"bullet": {}, "info": {"price": 500, "slotMax": 800}},
                "02070014": {"bullet": {}, "info": {**star, "unitPrice": Real(-0.1)}},
                "02070015": {"bullet": {}, "info": {"price": 1, "slotMax": 1000, "notSale": 1, "tradeBlock": 1}},
                "02070016": {"bullet": {}, "info": {"unitPrice": Real(1), "slotMax": 800}},
            },
        )
        write_img(
            self.consume / "0233.img",
            {"02330000": {"bullet": {}, "info": {**star, "price": 250, "unitPrice": Real(0.3), "incPAD": 10}}},
        )
        arrow = {"bullet": {}, "info": {"price": 0, "slotMax": 2000}}
        write_img(
            self.consume / "0206.img",
            {
                "02060000": arrow,
                "02061000": arrow,
                "02062000": arrow,
                "02060005": {"bullet": {}, "hit": {}, "info": {"tradeBlock": 1, "slotMax": 800}},
            },
        )
        for job, weapon, expected in [(100, 1322005, set()), (400, 1472061, {207}), (520, 1492000, {233})]:
            with self.subTest(job=job):
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=weapon, maintenance=True))
                items, shops, commerce = self.merchandise()
                self.assertEqual({int(s[:3]) for s in items} & {206, 207, 233}, expected)
                self.assertEqual(shops, ["1\t10\t20\t1\t2000001\t23", "1\t12\t22\t0\t4"])
                self.assertCountEqual(
                    [line for line in commerce if line.startswith(("arrow\t", "ammo\t"))],
                    [
                        "arrow\t0\t2060000\t2061000",
                        "arrow\t8\t2060005",
                        "ammo\t0\t2070006\t20000\t26",
                        "ammo\t0\t2330000\t250\t10",
                        "ammo\t24\t2070015\t1\t0",
                        "ammo\t8192\t2070007\t20000\t26",
                    ],
                )
        self.guard.write_text(json.dumps(self.limits | {"sale_ids": [2070006]}))
        self.assertIsNone(prepare(self.backend, self.path, job=520, weapon_id=1492000, maintenance=True))
        items, _, commerce = self.merchandise()
        self.assertIn("2330000\t800\t10\t0\t0\t0\t0\t1", items)
        self.assertEqual(commerce[1:], ["ammo\t0\t2070006\t20000\t26"])
        (self.consume / "0207.img").write_bytes(b"invalid")
        self.assertIsNone(prepare(self.backend, self.path, job=520, weapon_id=1492000, maintenance=True))
        self.assertEqual(self.merchandise()[2][1:], [])

    def weapon_index(self, **gun_changes) -> None:
        shop = {
            "entry": "ordinary",
            "npc_id": 1091000,
            "shop_id": 1091000,
            "item_ids": [1492000, 1492001, 1482000],
            "buys": {"status": "yes", "inventory_types": [1], "limits": []},
        }
        index = build_index(
            {
                "version": "dev",
                "shops": [
                    shop | gun_changes,
                    dict(shop, npc_id=1091002, shop_id=1091002, item_ids=[2330000]),
                    dict(shop, npc_id=1001000, shop_id=1001000, item_ids=[1332007, 1332008, 1492000]),
                ],
            },
            {
                "version": "client",
                "coverage": {"maps_without_static_mobs": [104000003, 120000200]},
                "placements": [
                    {"map_id": 104000003, "npc_id": 1001000, "x": -276, "y": 136},
                    {"map_id": 120000200, "npc_id": 1091000, "x": 484, "y": 146},
                    {"map_id": 120000200, "npc_id": 1091002, "x": 3305, "y": 141},
                ],
            },
        )
        self.source.write_text(json.dumps(index))
        self.backend.read.return_value = {"items": [], "equipped": [{"slot": -11, "item_id": 1482000}]}

    def test_starter_wand_before_and_after_mage_advancement(self) -> None:
        shop = {
            "entry": "ordinary",
            "npc_id": 1031000,
            "shop_id": 1031000,
            "item_ids": [1372005, 1372006, 1382000],
            "buys": {"status": "yes", "inventory_types": [1], "limits": []},
        }
        index = build_index(
            {"version": "dev", "shops": [shop, dict(shop, npc_id=1031001, shop_id=1031001)]},
            {
                "version": "client",
                "coverage": {"maps_without_static_mobs": [101000001]},
                "placements": [{"map_id": 101000001, "npc_id": npc, "x": -302, "y": 138} for npc in (1031000, 1031001)],
            },
        )
        self.source.write_text(json.dumps(index))
        self.backend.read.return_value = {"items": [], "equipped": [{"slot": -11, "item_id": 1322005}]}
        write_img(
            self.backend.root / "Data/Character/Weapon/01372005.img",
            {
                "info": {
                    "tuc": 7,
                    "attackSpeed": 6,
                    "reqLevel": 8,
                    "reqJob": 0,
                    "incPAD": 15,
                    "incMAD": 23,
                    "attack": 6,
                    "afterImage": "mace",
                }
            },
        )
        for job in (0, 200, 210, 211, 212, 220, 221, 222, 230, 231, 232):
            with self.subTest(job=job):
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=1322005, maintenance=True))
                _, shops, commerce = self.merchandise()
                self.assertEqual(
                    shops, ["101000001\t1031000\t1031000\t0\t1\t1372005", "101000001\t1031001\t1031001\t0\t1"]
                )
                self.assertEqual(commerce[0], "starter_weapon\t10000\t1000000\t2000\t0\t0\t1")
                self.assertEqual(commerce[1].split("\t")[:7], ["1372005", "0", "-11", "7", "6", "8", "0"])
                self.assertEqual(commerce[1].split("\t")[18:20], ["15", "23"])
                self.assertEqual(commerce[1].split("\t")[-2:], ["6", "mace"])
        for job in (None, 100, 201, 1200):
            self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=1322005, maintenance=True))
            self.assertNotIn("1372005", self.path.read_text())
        self.guard.write_text(json.dumps(self.limits))
        self.assertIsNone(prepare(self.backend, self.path, job=200, weapon_id=1322005, maintenance=True))
        self.assertNotIn("1372005", self.path.read_text())
        self.guard.unlink()
        pending = self.bot / "equipment-purchases/pending"
        pending.mkdir(parents=True)
        (pending / "wand.json").write_text("{}")
        self.assertIsNone(prepare(self.backend, self.path, job=200, weapon_id=1322005, maintenance=True))
        self.assertNotIn("1372005", self.path.read_text())
        self.assertTrue(self.merchandise()[2][0].startswith("legacy_equipment_purchase_pending\t"))

    def test_starter_gun_only_at_morgan_with_bullets_before_switch(self) -> None:
        self.weapon_index()
        write_img(
            self.backend.root / "Data/Character/Weapon/01492000.img",
            {"info": {"tuc": 7, "attackSpeed": 5, "reqLevel": 10, "reqJob": 16, "incPAD": 13}},
        )
        for job in (500, 520, 521, 522):
            with self.subTest(job=job):
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=None, maintenance=True))
                items, shops, commerce = self.merchandise()
                self.assertIn("2330000\t800\t10\t0\t0\t0\t0\t0", items)
                self.assertEqual(
                    shops,
                    [
                        "104000003\t1001000\t1001000\t0\t1",
                        "120000200\t1091000\t1091000\t0\t1\t1492000",
                        "120000200\t1091002\t1091002\t1\t2330000\t1",
                    ],
                )
                self.assertEqual(commerce[0], "starter_weapon\t10000\t1000000\t3000\t0\t0\t1")
                self.assertTrue(commerce[1].startswith("1492000\t0\t-11\t7\t5\t10\t16\t"))
        for job, changes in (
            (510, {}),
            (410, {}),
            (500, {"shop_id": 123}),
            (500, {"item_ids": [1492001]}),
            (500, {"entry": "scripted"}),
        ):
            with self.subTest(job=job, changes=changes):
                self.weapon_index(**changes)
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=None, maintenance=True))
                self.assertEqual(self.merchandise()[2], ["ok\t10000\t1000000\t0\t0\t0\t0"])
                self.assertNotIn("1492000", self.path.read_text())
                self.assertNotIn("1332007", self.path.read_text())

    def test_starter_dagger_and_beginner_budget_follow_verified_offers(self) -> None:
        self.weapon_index()
        write_img(
            self.backend.root / "Data/Character/Weapon/01332007.img",
            {"info": {"tuc": 7, "attackSpeed": 3, "reqLevel": 8, "incPAD": 22}},
        )
        for job in (400, 420, 421, 422):
            with self.subTest(job=job):
                self.assertIsNone(prepare(self.backend, self.path, job=job, weapon_id=1302000, maintenance=True))
                items, shops, commerce = self.merchandise()
                self.assertEqual(shops[0], "104000003\t1001000\t1001000\t0\t1\t1332007")
                self.assertNotIn("1492000", self.path.read_text())
                self.assertFalse(any(row.startswith("233") for row in items))
                self.assertEqual(commerce[0], "starter_weapon\t10000\t1000000\t1000\t0\t0\t1")
                self.assertTrue(commerce[1].startswith("1332007\t0\t-11\t7\t3\t8\t0\t"))
        for changes, budget in (({}, 3000), ({"item_ids": [1492001]}, 1000)):
            with self.subTest(changes=changes):
                self.weapon_index(**changes)
                self.assertIsNone(prepare(self.backend, self.path, job=0, weapon_id=1302000, maintenance=True))
                _, shops, commerce = self.merchandise()
                self.assertEqual(shops[0], "104000003\t1001000\t1001000\t0\t1\t1332007")
                self.assertEqual("1492000" in shops[1].split("\t"), not changes)
                self.assertEqual(commerce[0].split("\t")[3], str(budget))

    def test_starter_weapons_never_expand_existing_guard_or_pending_trade(self) -> None:
        self.weapon_index()
        pending = self.bot / "cleanup-pending.json"
        pending.write_text("{}")
        self.assertIsNone(prepare(self.backend, self.path, job=0, weapon_id=None, maintenance=True))
        self.assertEqual(self.merchandise()[2], ["legacy_cleanup_pending\t10000\t1000000\t0\t0\t0\t0"])
        self.assertNotIn("1492000", self.path.read_text())
        self.assertNotIn("1332007", self.path.read_text())
        pending.unlink()
        for guard, header, offer in (
            (self.limits, "ok\t2000\t100000\t0\t0", ""),
            ({}, "trade_guard_invalid\t10000\t1000000\t0\t0", ""),
            (
                self.limits | {"buy_mesos": 500, "keep_mesos": 80, "offers": [[120000200, 1091000, 1492001]]},
                "ok\t2000\t100000\t500\t80",
                "\t1492001",
            ),
        ):
            with self.subTest(guard=guard):
                self.guard.write_text(json.dumps(guard))
                self.assertIsNone(prepare(self.backend, self.path, job=0, weapon_id=None, maintenance=True))
                _, shops, commerce = self.merchandise()
                self.assertEqual(shops[0], "104000003\t1001000\t1001000\t0\t1")
                self.assertEqual(shops[1], "120000200\t1091000\t1091000\t0\t1" + offer)
                self.assertEqual(commerce, [header + "\t0\t0"])
                self.assertIn("2330000", shops[2])

    def test_sale_caps_are_independent_of_purchase_budget(self) -> None:
        self.commerce_index()
        for count, proceeds in ((100, 100000), (2000, 20), (2000, 100000)):
            with self.subTest(count=count, proceeds=proceeds):
                self.guard.write_text(json.dumps(self.limits | {"sale_count": count, "sale_mesos": proceeds}))
                self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
                _, _, commerce = self.merchandise()
                header = commerce[0].split("\t")
                self.assertEqual(header[:5], ["ok", str(count), str(proceeds), "0", "0"])

    def test_exact_authorization_inventory_and_single_file_projection(self) -> None:
        self.commerce_index()
        self.guard.write_text(
            json.dumps(
                {
                    "version": 1,
                    "sale_count": 42,
                    "sale_mesos": 100000,
                    "sale_ids": [4000009, 1322007],
                    "buy_mesos": 1000,
                    "keep_mesos": 300,
                    "offers": [[1, 11, 1322007]],
                }
            )
        )
        self.backend.read.return_value = {
            "items": [{"item_id": i} for i in (1000002, 1000002, 1322009, 4101002)],
            "equipped": [{"item_id": 1000001}],
        }
        data = self.backend.root / "Data"
        write_img(
            data / "Character/Weapon/01322007.img",
            {
                "info": {"tuc": 7, "attackSpeed": 4, "reqLevel": 10, "reqSTR": 12, "incPAD": 5, "incSpeed": -1},
            },
        )
        write_img(data / "Character/Weapon/01322008.img", {"info": {"tuc": 7, "attackSpeed": 3}})
        write_img(data / "Character/Weapon/01322009.img", {"info": {"tuc": 7}})  # 攻速未知
        write_img(data / "Character/Cap/01000001.img", {"info": {"tuc": 3}})
        write_img(data / "Character/Cap/01000002.img", {"info": {"tuc": 4, "tradeBlock": 1}})
        (data / "Character/Cap/broken.img").write_bytes(b"invalid")
        write_img(data / "Item/Etc/0400.img", {"04000009": {"info": {"price": 1}}, "04000011": {"info": {"price": 1}}})
        write_img(data / "Item/Etc/0410.img", {"04101002": {"info": {"quest": 1}}})
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        self.backend.read.assert_called_once_with("inventory", "--type", "1", "--equipped")
        lines = self.path.read_text().splitlines()
        _, shops, commerce = self.merchandise()
        self.assertEqual(len(shops), 3)
        self.assertIn("1\t11\t21\t0\t0\t1322007", lines)
        self.assertNotIn("1322008", self.path.read_text())
        self.assertEqual(commerce[0], f"ok\t42\t100000\t1000\t300\t0\t{len(commerce) - 1}\t1322007\t4000009")
        self.assertIn("etc\t0\t4000009", commerce)
        self.assertNotIn("4000011", self.path.read_text())
        self.assertNotIn("etc\t1\t4101002", lines)
        self.assertIn("1322009\t0", lines)
        self.assertTrue(any(line.startswith("1000001\t0\t-1\t3\t0\t") for line in lines))
        self.assertEqual(sum(line.startswith("1000002\t8\t-1\t4\t0\t") for line in lines), 1)
        self.assertIn(
            "1322007\t0\t-11\t7\t4\t10\t0\t12\t0\t0\t0\t0\t0\t0\t0\t0\t0\t0\t5\t0\t0\t0\t0\t0\t0\t-1\t0\t150842304000000000",
            lines,
        )

    def test_unreadable_guard_cannot_relax_sale_caps(self) -> None:
        self.commerce_index()
        self.guard.symlink_to("missing")
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        self.assertTrue(self.merchandise()[2][0].startswith("trade_guard_invalid\t"))
        self.backend.read.assert_not_called()

    def test_invalid_guard_disables_commerce_only(self) -> None:
        self.commerce_index()
        for state in (
            "{",
            "[]",
            json.dumps({k: v for k, v in self.limits.items() if k != "sale_ids"}),
            {"version": True},
            {"sale_count": False},
            {"sale_count": 2001},
            {"sale_mesos": 100001},
            {"sale_count": 10000, "sale_mesos": 1000000},
            {"sale_ids": [1]},
            {"buy_mesos": -1},
            {"buy_mesos": 1000},
            {"offers": [[1, 11, 1322007]]},
            {"keep_mesos": 10},
            {"unknown": True},
            {"buy_mesos": 1000, "offers": [[True, 11, 1322007]]},
            {"buy_mesos": 1000, "offers": [[1, 13, 1322007]]},
            {"buy_mesos": 1000, "offers": [[1, 11, 1322007], [1, 11, 1322009]]},
            {"buy_mesos": 1000, "offers": [[2, 11, 1322007]]},
        ):
            with self.subTest(state=state):
                self.guard.write_text(state if isinstance(state, str) else json.dumps(self.limits | state))
                self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
                text = self.path.read_text()
                self.assertIn("trade_guard_invalid\t", text)
                self.assertIn("1\t10\t20\t1\t2000001\t23\n", text)
                self.assertIn("2120000\t200\t0\t0\t0\t0\t0\n", text)
                self.assertNotIn("1322007", text)
        self.backend.read.assert_not_called()

    def test_legacy_proofs_are_read_only_and_unsettled_records_block_new_trades(self) -> None:
        self.commerce_index()
        for status, char in (("ready", "a"), ("done", "b")):
            path = self.bot / f"equipment-sales/{status}/proof.json"
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps({"content_signature": char * 32}))
        done = self.bot / "equipment-purchases/done/previous.json"
        done.parent.mkdir(parents=True)
        done.write_text('{"status":"resident_equipped"}')
        self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
        _, _, commerce = self.merchandise()
        self.assertEqual(commerce[1:3], ["a" * 32, "b" * 32])
        for name, reason in (
            ("cleanup-pending.json", "legacy_cleanup_pending"),
            ("equipment-sales/pending/a.json", "legacy_equipment_sale_pending"),
            ("equipment-sales/unknown/a.json", "legacy_equipment_sale_pending"),
            ("equipment-sales/ready/bad.json", "legacy_commerce_invalid"),
            ("equipment-purchases/done/b.json", "legacy_equipment_purchase_pending"),
            ("equipment-purchases/pending/b.json", "legacy_equipment_purchase_pending"),
            ("equipment-purchases/unknown/b.json", "legacy_equipment_purchase_pending"),
        ):
            with (
                self.subTest(name=name),
                TemporaryDirectory() as directory,
                patch.dict(os.environ, BEIDOU_BOT_ROOT=directory),
            ):
                record = Path(directory) / name
                record.parent.mkdir(parents=True, exist_ok=True)
                record.write_text("{}")
                self.assertIsNone(prepare(self.backend, self.path, job=100, weapon_id=1322005, maintenance=True))
                self.assertIn(reason + "\t", self.path.read_text())
                self.assertEqual(record.read_text(), "{}")
        self.assertEqual(done.read_text(), '{"status":"resident_equipped"}')
