"""Supply projection contracts using original-format IMG fixtures and a real generated index."""

import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot.backend import Backend
from beidou_pilot.errors import ClientError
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
        write_img(consume / "0212.img", {"02120000": {"info": {"slotMax": 200}}})
        write_img(consume / "0233.img", {"02330000": {"info": {"slotMax": 800, "reqLevel": 10}}})
        shop = {
            "entry": "ordinary",
            "npc_id": 10,
            "shop_id": 20,
            "item_ids": [2120000, 2030000, 2000001, 2000001, 2061000, 2000003],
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

    def test_numeric_projection_and_unique_safe_ordinary_shops(self) -> None:
        # 无关分组损坏不能影响补给资料；缺少的药品分组仍然跳过。
        (self.backend.root / "Data/Item/Consume/0243.img").write_bytes(b"invalid")
        self.assertIsNone(prepare(self.backend, self.path))
        self.assertEqual(
            self.path.read_text(),
            (
                "1\t2120000\t8\t1\n"
                "2000001\t100\t0\t150\t0\t0\t0\n"
                "2000002\t150\t10\t0\t0\t50\t25\n"
                "2030000\t100\t0\t0\t0\t0\t0\n"
                "2060000\t2000\t0\t0\t0\t0\t0\n"
                "2070000\t500\t10\t0\t0\t0\t0\t1\n"
                "2070015\t1000\t10\t0\t0\t0\t0\t0\n"
                "2120000\t200\t0\t0\t0\t0\t0\n"
                "2330000\t800\t10\t0\t0\t0\t0\t0\n"
                "1\t10\t20\t3\t2000001\t2030000\t2120000\n"
            ),
        )
        self.backend.read.assert_not_called()

    def test_no_fallback_to_another_version_or_unverified_location(self) -> None:
        self.assertIsNone(prepare(self.backend, self.path))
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
                self.assertEqual(prepare(self.backend, self.path), "supply_catalog_unavailable")
                self.assertEqual(self.path.read_text().splitlines(), ["2\t2120000\t8\t0", *items])

    def test_missing_item_data_never_publishes_a_catalog(self) -> None:
        with patch("beidou_pilot.supply_catalog._items", return_value={}), self.assertRaises(ClientError) as caught:
            prepare(self.backend, self.path)
        self.assertEqual(caught.exception.code, "supply_catalog_unavailable")
        self.assertFalse(self.path.exists())

    def test_mixed_recovery_is_marked_for_condition(self) -> None:
        write_img(
            self.backend.root / "Data/Item/Consume/0202.img",
            {"02020001": {"info": {}, "spec": {"hp": 100, "pdd": 5, "time": 30000}}},
        )
        prepare(self.backend, self.path)
        self.assertIn("2020001\t100\t0\t100\t0\t0\t0\t1\n", self.path.read_text())

    def commerce_index(self) -> None:
        store = {
            "entry": "ordinary",
            "npc_id": 10,
            "shop_id": 20,
            "item_ids": [2000001],
            "buys": {"status": "yes", "inventory_types": [1, 2, 3, 4, 5], "limits": []},
        }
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
                "placements": [{"map_id": 1, "npc_id": npc, "x": 0, "y": 0} for npc in range(10, 14)],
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
        self.assertIsNone(prepare(self.backend, self.path))
        lines = self.path.read_text().splitlines()
        self.assertEqual(lines[0], "3\t2120000\t8\t2")
        self.assertEqual(lines[9:11], ["1\t10\t20\t1\t2000001\t7", "1\t12\t22\t0\t4"])
        self.assertEqual(lines[11], f"ok\t2000\t100000\t0\t0\t0\t{len(lines) - 12}")
        self.assertIn("etc\t0\t4000009\t4000011", lines)
        self.assertIn("etc\t16\t4000012", lines)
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

    def test_cleanup_limits_do_not_override_explicit_caps_or_reuse_purchase_budget(self) -> None:
        self.commerce_index()
        for cleanup, count, proceeds in (
            ({}, 2000, 100000),
            ({"max_count": 100}, 100, 100000),
            ({"max_proceeds": 20}, 2000, 20),
        ):
            with self.subTest(cleanup=cleanup):
                (self.bot / "supply_host.json").write_text(json.dumps({"max_count": 1, "cleanup": cleanup}))
                self.assertIsNone(prepare(self.backend, self.path))
                header = self.path.read_text().splitlines()[11].split("\t")
                self.assertEqual(header[:3], ["ok", str(count), str(proceeds)])

    def test_exact_authorization_inventory_and_single_file_projection(self) -> None:
        self.commerce_index()
        (self.bot / "supply_host.json").write_text(
            json.dumps(
                {
                    "cleanup": {"max_count": 42, "max_proceeds": 4294967295, "item_ids": [4000009, 1322007]},
                    "equipment_enabled": True,
                    "equipment_max_cost": 1000,
                    "equipment_mesos_reserve": 300,
                    "equipment_shops": [{"map_id": 1, "npc_id": 11, "items": [1322007]}],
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
        write_img(data / "Item/Etc/0410.img", {"04101002": {"info": {"quest": 1}}})
        self.assertIsNone(prepare(self.backend, self.path))
        self.backend.read.assert_called_once_with("inventory", "--type", "1", "--type", "4", "--equipped")
        lines = self.path.read_text().splitlines()
        self.assertEqual(lines[0], "3\t2120000\t8\t3")
        self.assertIn("1\t11\t21\t0\t0\t1322007", lines)
        self.assertNotIn("1322008", self.path.read_text())
        self.assertEqual(lines[12], f"ok\t42\t4294967295\t1000\t300\t0\t{len(lines) - 13}\t1322007\t4000009")
        self.assertIn("etc\t1\t4101002", lines)
        self.assertIn("1322009\t0", lines)
        self.assertTrue(any(line.startswith("1000001\t0\t-1\t3\t0\t") for line in lines))
        self.assertEqual(sum(line.startswith("1000002\t8\t-1\t4\t0\t") for line in lines), 1)
        self.assertIn(
            "1322007\t0\t-11\t7\t4\t10\t0\t12\t0\t0\t0\t0\t0\t0\t0\t0\t0\t0\t5\t0\t0\t0\t0\t0\t0\t-1\t0\t150842304000000000",
            lines,
        )

    def test_purchase_scope_is_available_for_live_management_changes(self) -> None:
        self.commerce_index()
        policy = {"equipment_shops": [{"map_id": 1, "npc_id": 11, "items": [1322007]}], "equipment_max_cost": 1000}
        for legacy, status in (({}, "ok"), ({"equipment_enabled": False}, "legacy_purchase_off")):
            (self.bot / "supply_host.json").write_text(json.dumps(policy | legacy))
            self.assertIsNone(prepare(self.backend, self.path))
            lines = self.path.read_text().splitlines()
            self.assertIn("1\t11\t21\t0\t0\t1322007", lines)
            self.assertTrue(any(line.startswith(f"{status}\t2000\t100000\t1000\t") for line in lines))

    def test_invalid_config_disables_commerce_only(self) -> None:
        self.commerce_index()
        for config in (
            "{",
            "[]",
            '{"cleanup":{"max_count":false}}',
            '{"cleanup":{"item_ids":[1]}}',
            '{"equipment_enabled":true}',
            '{"equipment_max_cost":-1}',
            '{"unknown":true}',
            '{"equipment_enabled":true,"equipment_shops":[{"map_id":1,"npc_id":13,"items":[1322007]}]}',
            '{"equipment_enabled":true,"equipment_shops":[{"map_id":1,"npc_id":11,"items":[1322007,1322009]}]}',
            '{"equipment_enabled":true,"equipment_shops":[{"map_id":2,"npc_id":11,"items":[1322007]}]}',
        ):
            with self.subTest(config=config):
                (self.bot / "supply_host.json").write_text(config)
                self.assertIsNone(prepare(self.backend, self.path))
                text = self.path.read_text()
                self.assertIn("commerce_config_invalid\t", text)
                self.assertIn("1\t10\t20\t1\t2000001\t7\n", text)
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
        self.assertIsNone(prepare(self.backend, self.path))
        self.assertEqual(self.path.read_text().splitlines()[12:14], ["a" * 32, "b" * 32])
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
                self.assertIsNone(prepare(self.backend, self.path))
                self.assertIn(reason + "\t", self.path.read_text())
                self.assertEqual(record.read_text(), "{}")
        self.assertEqual(done.read_text(), '{"status":"resident_equipped"}')
