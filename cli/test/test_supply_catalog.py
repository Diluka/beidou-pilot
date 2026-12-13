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
        self.source = root / "shops.json"
        self.enterContext(patch.dict(os.environ, BEIDOU_SHOP_INDEX=str(self.source), BEIDOU_SHOP_SERVER_VERSION="dev"))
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
