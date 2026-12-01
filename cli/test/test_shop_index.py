"""Deterministic NPC shop index builder and read-only query contracts."""

from copy import deepcopy
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest

from tools import shop_index


SHOP_SOURCE = {
    "version": "dev-1.12/catalog-v1",
    "provenance": {
        "repo": "server-repo",
        "ref": "abc123",
        "source": "official read-only paged shop API",
    },
    "coverage": {"shop_pages": 2, "unresolved": ["buy policy is not exported"]},
    "shops": [
        {
            "shop_id": 20,
            "npc_id": 100,
            "entry": "ordinary",
            "item_ids": [200, 100, 200],
            "buys": {"status": "yes", "inventory_types": [2, 1, 2], "limits": ["mesos"]},
            "raw": {"name": "alpha", "page": 1},
        },
        {
            "shop_id": 20,
            "npc_id": 101,
            "entry": "scripted",
            "item_ids": None,
            "buys": {"status": "unknown", "inventory_types": None, "limits": []},
            "unknown_fields": ["items"],
        },
        {
            "shop_id": 30,
            "npc_id": None,
            "entry": "dynamic",
            "item_ids": [300],
            "buys": {"status": "no", "inventory_types": [4], "limits": ["script decides"]},
        },
        {
            "shop_id": 40,
            "npc_id": 999,
            "entry": "unknown",
            "item_ids": [],
            "buys": {"status": "yes", "inventory_types": [], "limits": []},
        },
    ],
}

PLACEMENTS_SOURCE = {
    "version": "client-img-v1",
    "provenance": {"repo": "client-assets", "source": "IMG reader"},
    "coverage": {"maps": 3, "unreadable": [{"map_id": 404, "reason": "missing IMG"}]},
    "placements": [
        {"npc_id": 100, "map_id": 2, "x": 20, "y": 21, "kind": "town"},
        {"npc_id": 100, "map_id": 1, "x": 10, "y": 11},
        {"npc_id": 101, "map_id": 3, "x": 30, "y": 31, "kind": None},
        {"npc_id": 555, "map_id": 4, "x": 40, "y": 41, "kind": "unknown", "raw": "kept"},
    ],
}


class ShopIndexContract(unittest.TestCase):
    def test_build_preserves_sources_and_records_all_coverage(self) -> None:
        shops = deepcopy(SHOP_SOURCE)
        placements = deepcopy(PLACEMENTS_SOURCE)
        index = shop_index.build_index(shops, placements)

        self.assertEqual(shop_index.SCHEMA, index["schema"])
        self.assertEqual(shop_index.SCHEMA_VERSION, index["schema_version"])
        self.assertEqual(SHOP_SOURCE["provenance"], index["source_metadata"]["shops"]["provenance"])
        self.assertEqual(SHOP_SOURCE["coverage"], index["source_metadata"]["shops"]["coverage"])
        self.assertEqual(PLACEMENTS_SOURCE["coverage"], index["source_metadata"]["placements"]["coverage"])
        self.assertEqual(SHOP_SOURCE["shops"], [record["shop"] for record in index["records"]])
        self.assertEqual(PLACEMENTS_SOURCE["placements"], index["placements"])
        self.assertEqual(
            [
                {"map_id": 2, "x": 20, "y": 21, "kind": "town"},
                {"map_id": 1, "x": 10, "y": 11, "kind": None},
            ],
            index["records"][0]["placements"],
        )
        self.assertEqual(
            ["matched", "matched", "npc_id_null", "npc_not_placed"],
            [record["placement_match"] for record in index["records"]],
        )

        self.assertEqual({"100": [0], "200": [0], "300": [2]}, index["indexes"]["by_item"])
        self.assertEqual({"20": [0, 1], "30": [2], "40": [3]}, index["indexes"]["by_shop"])
        self.assertEqual({"1": [0], "2": [0]}, index["indexes"]["by_inventory_type"])
        self.assertEqual({"1": [0], "2": [0], "3": [1]}, index["indexes"]["by_map"])
        self.assertEqual(
            [{"shop_id": 20, "source_indexes": [0, 1], "entries": ["ordinary", "scripted"]}],
            index["coverage"]["multiple_shop_entries"],
        )
        self.assertEqual(
            [
                {"source_index": 2, "shop_id": 30, "npc_id": None, "reason": "npc_id_null"},
                {"source_index": 3, "shop_id": 40, "npc_id": 999, "reason": "npc_not_placed"},
            ],
            index["coverage"]["unmatched_shop_entries"],
        )
        self.assertEqual(
            [{"source_index": 3, "placement": PLACEMENTS_SOURCE["placements"][3]}],
            index["coverage"]["unmatched_placements"],
        )
        self.assertEqual(
            {"ordinary": 1, "scripted": 1, "dynamic": 1, "unknown": 1},
            index["coverage"]["entry_counts"],
        )
        self.assertEqual({"1": 1, "2": 1}, index["coverage"]["inventory_type_counts"])
        self.assertEqual(
            PLACEMENTS_SOURCE["coverage"]["unreadable"],
            index["coverage"]["source_coverage"]["placements"]["unreadable"],
        )

        shops["shops"][0]["raw"]["name"] = "mutated"
        placements["coverage"]["unreadable"].clear()
        self.assertEqual("alpha", index["records"][0]["shop"]["raw"]["name"])
        self.assertEqual(1, len(index["source_metadata"]["placements"]["coverage"]["unreadable"]))

    def test_query_supports_item_shop_known_buy_type_and_map(self) -> None:
        index = shop_index.build_index(SHOP_SOURCE, PLACEMENTS_SOURCE)
        self.assertEqual([0], [record["source_index"] for record in shop_index.query_index(index, item_id=200)])
        self.assertEqual([0, 1], [record["source_index"] for record in shop_index.query_index(index, shop_id=20)])
        self.assertEqual([0], [record["source_index"] for record in shop_index.query_index(index, inventory_type=1)])
        self.assertEqual([1], [record["source_index"] for record in shop_index.query_index(index, map_id=3)])
        self.assertEqual([], shop_index.query_index(index, inventory_type=4))
        with self.assertRaisesRegex(shop_index.ShopIndexError, "exactly one"):
            shop_index.query_index(index)
        with self.assertRaisesRegex(shop_index.ShopIndexError, "exactly one"):
            shop_index.query_index(index, item_id=200, shop_id=20)
        with self.assertRaisesRegex(shop_index.ShopIndexError, "must be an integer"):
            shop_index.query_index(index, item_id=True)

    def test_write_uses_exact_input_bytes_and_is_deterministic(self) -> None:
        shop_text = json.dumps(SHOP_SOURCE, ensure_ascii=False, indent=1) + "\n"
        placement_text = json.dumps(PLACEMENTS_SOURCE, ensure_ascii=False, separators=(",", ":"))
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shop_path = root / "shops.json"
            placement_path = root / "placements.json"
            first_path = root / "first.json"
            second_path = root / "second.json"
            shop_path.write_text(shop_text, encoding="utf-8")
            placement_path.write_text(placement_text, encoding="utf-8")

            first = shop_index.write_index(shop_path, first_path, placement_path)
            second = shop_index.write_index(shop_path, second_path, placement_path)

            self.assertEqual(first, second)
            self.assertEqual(first_path.read_bytes(), second_path.read_bytes())
            self.assertTrue(first_path.read_bytes().endswith(b"\n"))
            self.assertEqual(hashlib.sha256(shop_text.encode()).hexdigest(), first["source_sha256"]["shops"])
            self.assertEqual(hashlib.sha256(placement_text.encode()).hexdigest(), first["source_sha256"]["placements"])
            self.assertEqual(first, shop_index.load_index(first_path))

    def test_build_without_placements_records_null_source_and_unmatched_npcs(self) -> None:
        index = shop_index.build_index(SHOP_SOURCE)
        self.assertIsNone(index["source_versions"]["placements"])
        self.assertIsNone(index["source_sha256"]["placements"])
        self.assertIsNone(index["source_metadata"]["placements"])
        self.assertEqual([], index["placements"])
        self.assertEqual({}, index["indexes"]["by_map"])
        self.assertEqual(4, len(index["coverage"]["unmatched_shop_entries"]))

    def test_build_rejects_invalid_normalized_source_fields(self) -> None:
        cases = [
            ("version", {**SHOP_SOURCE, "version": 12}),
            ("shop_id", {**SHOP_SOURCE, "shops": [{**SHOP_SOURCE["shops"][0], "shop_id": True}]}),
            ("entry", {**SHOP_SOURCE, "shops": [{**SHOP_SOURCE["shops"][0], "entry": "guessed"}]}),
            ("item_ids", {**SHOP_SOURCE, "shops": [{**SHOP_SOURCE["shops"][0], "item_ids": [1, "2"]}]}),
            (
                "inventory_types",
                {
                    **SHOP_SOURCE,
                    "shops": [
                        {
                            **SHOP_SOURCE["shops"][0],
                            "buys": {**SHOP_SOURCE["shops"][0]["buys"], "inventory_types": [False]},
                        }
                    ],
                },
            ),
            (
                "limits",
                {
                    **SHOP_SOURCE,
                    "shops": [
                        {
                            **SHOP_SOURCE["shops"][0],
                            "buys": {**SHOP_SOURCE["shops"][0]["buys"], "limits": [1]},
                        }
                    ],
                },
            ),
        ]
        for expected, source in cases:
            with self.subTest(expected=expected), self.assertRaisesRegex(shop_index.ShopIndexError, expected):
                shop_index.build_index(source)

        bad_placement = deepcopy(PLACEMENTS_SOURCE)
        bad_placement["placements"][0]["x"] = "20"
        with self.assertRaisesRegex(shop_index.ShopIndexError, r"placements\[0\].x"):
            shop_index.build_index(SHOP_SOURCE, bad_placement)
        with self.assertRaisesRegex(shop_index.ShopIndexError, "coverage must be an object"):
            shop_index.build_index({**SHOP_SOURCE, "coverage": []})
        with self.assertRaisesRegex(shop_index.ShopIndexError, "requires a placements source"):
            shop_index.build_index(SHOP_SOURCE, placements_source_sha256="a" * 64)

    def test_load_rejects_wrong_schema_version_and_bad_references(self) -> None:
        index = shop_index.build_index(SHOP_SOURCE, PLACEMENTS_SOURCE)
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "index.json"
            for mutation, expected in (
                (lambda value: value.__setitem__("schema", "other"), "unsupported.*schema"),
                (lambda value: value.__setitem__("schema_version", 2), "schema_version"),
                (
                    lambda value: value["indexes"]["by_item"].__setitem__("100", [999]),
                    "invalid record reference",
                ),
            ):
                candidate = deepcopy(index)
                mutation(candidate)
                path.write_text(json.dumps(candidate), encoding="utf-8")
                with self.subTest(expected=expected), self.assertRaisesRegex(shop_index.ShopIndexError, expected):
                    shop_index.load_index(path)

    def test_cli_build_query_and_report_only_consume_generated_index(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shops = root / "shops.json"
            placements = root / "placements.json"
            output = root / "index.json"
            shops.write_text(json.dumps(SHOP_SOURCE), encoding="utf-8")
            placements.write_text(json.dumps(PLACEMENTS_SOURCE), encoding="utf-8")

            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(
                    0,
                    shop_index.main(
                        [
                            "build",
                            "--shops",
                            str(shops),
                            "--placements",
                            str(placements),
                            "--output",
                            str(output),
                        ]
                    ),
                )
            self.assertEqual(4, json.loads(stdout.getvalue())["coverage"]["shop_entry_count"])

            shops.unlink()
            placements.unlink()
            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(0, shop_index.main(["query", str(output), "--map", "3"]))
            self.assertEqual([1], [record["source_index"] for record in json.loads(stdout.getvalue())])

            stdout = io.StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(0, shop_index.main(["report", str(output)]))
            report = json.loads(stdout.getvalue())
            self.assertEqual(shop_index.SCHEMA_VERSION, report["schema_version"])
            self.assertEqual("dev-1.12/catalog-v1", report["source_versions"]["shops"])

    def test_cli_reports_invalid_source_without_writing_output(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shops = root / "shops.json"
            output = root / "index.json"
            shops.write_text(json.dumps({"version": "bad", "shops": []}), encoding="utf-8")
            invalid = json.loads(shops.read_text())
            invalid["shops"] = [{"shop_id": 1}]
            shops.write_text(json.dumps(invalid), encoding="utf-8")

            stderr = io.StringIO()
            with redirect_stderr(stderr):
                self.assertEqual(
                    1,
                    shop_index.main(["build", "--shops", str(shops), "--output", str(output)]),
                )
            self.assertIn("shop index error", stderr.getvalue())
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
