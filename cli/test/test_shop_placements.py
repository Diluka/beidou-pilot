"""Static NPC placement exporter contracts against original-format IMG fixtures."""

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from test.img_fixture import write_img


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/export_shop_placements.py"


def _load_exporter():
    spec = importlib.util.spec_from_file_location("export_shop_placements", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


exporter = _load_exporter()


class ShopPlacementExportContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.build = tempfile.TemporaryDirectory(prefix="shop-placement-library-")
        cls.addClassCleanup(cls.build.cleanup)
        cls.library = Path(cls.build.name) / "libbeidou-img.so"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-O2",
                "-fPIC",
                "-shared",
                str(ROOT / "shared/img/ImgResources.cpp"),
                str(ROOT / "shared/img/ImgKeys.cpp"),
                "-o",
                str(cls.library),
            ],
            check=True,
            cwd=cls.build.name,
            timeout=90,
        )

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="shop-placement-contract-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.client = self.directory / "client"
        self.data = self.client / "Data"
        self.base_source = write_img(
            self.data / "Map/Map/Map1/103000002.img",
            {"life": {"0": {"type": "n", "id": "1051002", "x": 1, "y": 2}}},
        )
        self.override_source = write_img(
            self.data / "Map002/Map/Map1/103000002.img",
            {"life": {"0": {"type": "n", "id": "1051002", "x": -297, "y": -79}}},
        )
        self.other_source = write_img(
            self.data / "Map/Map/Map1/100000001.img",
            {
                "life": {
                    "0": {"type": "n", "id": "1051002", "x": 10, "y": 20},
                    "1": {"type": "n", "id": "2003", "x": 30, "y": 40},
                    "2": {"type": "n", "id": "bad", "x": 50, "y": 60},
                    "3": {"type": "m", "id": "100100", "x": 70, "y": 80},
                }
            },
        )

    def run_export(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--client-root",
                str(self.client),
                "--library",
                str(self.library),
                *arguments,
            ],
            text=True,
            capture_output=True,
            timeout=30,
        )

    def expected_version(self) -> str:
        manifest = hashlib.sha256()
        for source in sorted(
            (self.other_source, self.override_source),
            key=lambda path: path.relative_to(self.data).as_posix(),
        ):
            manifest.update(source.relative_to(self.data).as_posix().encode())
            manifest.update(b"\0")
            manifest.update(hashlib.sha256(source.read_bytes()).digest())
            manifest.update(b"\n")
        return manifest.hexdigest()

    def test_full_export_is_normalized_sorted_and_uses_map002_override(self) -> None:
        output = self.directory / "out/placements.json"
        result = self.run_export("--output", str(output))
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(output.read_text())
        self.assertEqual(self.expected_version(), data["version"])
        self.assertEqual(
            [
                {"npc_id": 2003, "map_id": 100000001, "x": 30, "y": 40, "kind": "n"},
                {"npc_id": 1051002, "map_id": 100000001, "x": 10, "y": 20, "kind": "n"},
                {"npc_id": 1051002, "map_id": 103000002, "x": -297, "y": -79, "kind": "n"},
            ],
            data["placements"],
        )
        self.assertEqual(
            {
                "root": "Data/{Map,Map002}/Map/Map*/*.img",
                "reader": "libbeidou-img",
            },
            data["provenance"],
        )
        self.assertEqual(2, data["coverage"]["map_count"])
        self.assertEqual(3, data["coverage"]["placement_count"])
        self.assertEqual([103000002], data["coverage"]["maps_without_static_mobs"])
        self.assertEqual("npc_placement_invalid", data["coverage"]["unreadable"][0]["reason"])
        self.assertNotIn("unreadable", set(data))
        self.assertNotIn(str(self.directory), output.read_text())

    def test_shops_filter_reports_null_missing_and_unparseable_entries(self) -> None:
        shops = self.directory / "shops.json"
        shops.write_text(
            json.dumps(
                {
                    "version": "dev-api-sample",
                    "shops": [
                        {"shop_id": 1, "npc_id": 1051002},
                        {"shop_id": 2, "npc_id": 9999999},
                        {"shop_id": 3, "npc_id": None},
                    ],
                }
            )
        )
        output = self.directory / "placements.json"
        result = self.run_export("--shops", str(shops), "--output", str(output))
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(output.read_text())
        self.assertEqual({1051002}, {placement["npc_id"] for placement in data["placements"]})
        self.assertEqual(
            {"npc_placement_invalid", "shop_npc_id_missing"},
            {entry["reason"] for entry in data["coverage"]["unreadable"]},
        )
        self.assertEqual([9999999], data["coverage"]["unmatched"])
        self.assertEqual(2, data["coverage"]["requested_npc_count"])
        self.assertEqual(1, data["coverage"]["matched_npc_count"])
        self.assertEqual([103000002], data["coverage"]["maps_without_static_mobs"])

    def test_version_is_stable_across_client_root_relocation(self) -> None:
        relocated = self.directory / "relocated/Data"
        for source in (self.other_source, self.override_source):
            target = relocated / source.relative_to(self.data)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
        first = exporter._source_version(self.data, exporter._map_sources(self.data).values())
        second = exporter._source_version(relocated, exporter._map_sources(relocated).values())
        self.assertEqual(first, second)

    def test_output_cannot_modify_original_client_resources(self) -> None:
        output = self.data / "placements.json"
        result = self.run_export("--output", str(output))
        self.assertEqual(1, result.returncode)
        self.assertIn("输出不能写入", result.stderr)
        self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
