"""Static catalogue contracts against original-format IMG resources."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from beidou_pilot.catalog import Catalog
from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from test.img_fixture import Canvas, Uol, Vector, write_img


class CatalogResourceContract(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.data = self.root / "Data"
        self._write_resources()
        (self.root / "config").mkdir()
        (self.root / "config/resources.json").write_text(json.dumps({"game_data": str(self.data)}))

    def _write_resources(self) -> None:
        write_img(
            self.data / "String/Map.img",
            {
                "60000": {"mapName": "南部草丛", "streetName": "彩虹岛"},
                "50000": {"mapName": "蜗牛树林", "streetName": "彩虹岛"},
                "40000": {"mapName": "小蘑菇森林", "streetName": "彩虹岛"},
            },
        )
        write_img(self.data / "String/Mob.img", {"100100": {"name": "绿蜗牛"}})
        write_img(self.data / "String/Npc.img", {"2003": {"name": "罗宾"}})
        write_img(
            self.data / "String/Consume.img",
            {"2000000": {"name": "红色药水"}, "2030004": {"name": "射手村回城卷"}},
        )
        write_img(
            self.data / "String/Eqp.img",
            {
                "1322005": {"name": "木棍"},
                "1322006": {"name": "缺少升级槽的武器"},
                "1322007": {"name": "缺少攻速的武器"},
            },
        )
        write_img(
            self.data / "Map002/Map/Map0/000050000.img",
            {
                "info": {"returnMap": 1000000},
                "portal": {"0": {"pn": "east", "pt": 2, "tm": 1000000, "tn": "west", "x": 1430, "y": 269}},
                "ladderRope": {"1": {"l": 0, "uf": 1, "x": 262, "y1": -23, "y2": 333}},
                "foothold": {"1": {"0": {"5": {"x1": 90, "x2": 180, "y1": 335, "y2": 335, "prev": 4, "next": 8}}}},
                "life": {
                    "0": {"type": "n", "id": "2003", "x": 167, "y": 335},
                    "1": {"type": "m", "id": "100100", "x": 500, "y": -25},
                },
            },
        )
        write_img(
            self.data / "Map002/Map/Map0/000040000.img",
            {
                "life": {
                    "0": {"type": "n", "id": "2003", "x": 100, "y": 200},
                    "1": {"type": "n", "id": "2003", "x": 300, "y": 200},
                    "2": {"type": "m", "id": "100100", "x": 500, "y": 200},
                },
            },
        )
        write_img(
            self.data / "Map002/Map/Map0/000060000.img",
            {"life": {"0": {"type": "m", "id": "100100", "x": 500, "y": 200}}},
        )
        write_img(
            self.data / "Map/Map/Map0/000070000.img",
            {
                "info": {"returnMap": 50000},
                "life": {"0": {"type": "n", "id": "2010", "x": 20, "y": 30}},
            },
        )
        write_img(
            self.data / "Item/Consume/0200.img",
            {"02000000": {"info": {"zMarker": 1, "price": 50}, "spec": {"hp": 50}}},
        )
        write_img(
            self.data / "Item/Consume/0203.img",
            {"02030004": {"info": {"price": 250}, "spec": {"moveTo": 100000000}}},
        )
        write_img(
            self.data / "Character/Weapon/01322005.img",
            {"info": {"reqLevel": 0, "reqSTR": 0, "attackSpeed": 5, "tuc": 7, "incPAD": 12, "price": 50}},
        )
        write_img(
            self.data / "Character/Weapon/01322006.img",
            {"info": {"reqLevel": 0, "attackSpeed": 5, "price": 50}},
        )
        write_img(
            self.data / "Character/Weapon/01322007.img",
            {"info": {"reqLevel": 0, "tuc": 7, "price": 50}},
        )
        write_img(self.data / "Mob/0100100.img", {"info": {"level": 1, "maxHP": 8, "exp": 3}})
        write_img(
            self.data / "Npc/0002003.img",
            {"info": {}, "stand": {"0": Uol("../../0002004.img/stand/0")}},
        )
        write_img(
            self.data / "Npc/0002004.img",
            {"stand": {"0": Canvas(40, 60, {"origin": Vector(20, 50)})}},
        )
        write_img(
            self.data / "Npc/0002005.img",
            {
                "info": {},
                "stand": {"0": Uol("../../missing.img/0002004.img/stand/0")},
                "walk": {"0": Uol("../../../0002004.img/stand/0")},
            },
        )

    def test_consumers_read_img_names_properties_geometry_and_real_sources(self) -> None:
        catalog = Catalog(self.root)
        map_data = catalog.map(50000)
        monster = catalog.monster(100100)
        npc = catalog.npc(2003)
        potion = catalog.item(2000000)
        return_scroll = catalog.item(2030004)
        weapon = catalog.item(1322005)

        self.assertEqual(("蜗牛树林", "彩虹岛"), (map_data["name"], map_data["street_name"]))
        self.assertEqual(
            {
                "index": 0,
                "name": "east",
                "x": 1430,
                "y": 269,
                "type": 2,
                "target_map_id": 1000000,
                "target_name": "west",
                "script": None,
            },
            map_data["portals"][0],
        )
        self.assertEqual({"index": 1, "l": 0, "uf": 1, "x": 262, "y1": -23, "y2": 333}, map_data["ropes"][0])
        self.assertEqual(
            {"id": 5, "x1": 90, "x2": 180, "y1": 335, "y2": 335, "prev": 4, "next": 8},
            map_data["footholds"][0],
        )
        self.assertEqual(("罗宾", "绿蜗牛"), (map_data["npcs"][0]["name"], map_data["monsters"][0]["name"]))
        self.assertEqual("绿蜗牛", monster["name"])
        self.assertEqual({"level": 1, "maxHP": 8, "exp": 3}, monster["info"])
        self.assertEqual("罗宾", npc["name"])
        self.assertEqual({"left": -20, "top": -50, "right": 20, "bottom": 10}, npc["click_rect"])
        self.assertEqual(("红色药水", {"hp": 50}, 50), (potion["name"], potion["spec"], potion["price"]))
        self.assertEqual(
            ("射手村回城卷", {"moveTo": 100000000}, 250),
            (return_scroll["name"], return_scroll["spec"], return_scroll["price"]),
        )
        self.assertEqual(("木棍", {"reqLevel": 0, "reqSTR": 0}), (weapon["name"], weapon["requirements"]))
        self.assertEqual(-11, weapon["equipment"]["destination_slot"])
        self.assertEqual(132, weapon["equipment"]["weapon_category"])
        self.assertEqual(7, weapon["equipment"]["remaining_upgrade_slots"])
        self.assertEqual(5, weapon["equipment"]["attack_speed"])
        self.assertEqual("150842304000000000", weapon["equipment"]["expiration"])
        self.assertEqual(12, weapon["equipment"]["stats"]["weapon_attack"])
        self.assertTrue(weapon["equipment"]["facts_complete"])
        incomplete = catalog.item(1322006)["equipment"]
        self.assertFalse(incomplete["facts_complete"])
        self.assertIsNone(incomplete["remaining_upgrade_slots"])
        self.assertFalse(catalog.item(1322007)["equipment"]["facts_complete"])

        self.assertEqual({"price": 50, "zMarker": 1}, potion["info"])

        expected = {
            "map": {
                self.data / "Map002/Map/Map0/000050000.img",
                self.data / "String/Map.img",
                self.data / "String/Npc.img",
                self.data / "String/Mob.img",
            },
            "monster": {self.data / "Mob/0100100.img", self.data / "String/Mob.img"},
            "npc": {self.data / "Npc/0002003.img", self.data / "Npc/0002004.img", self.data / "String/Npc.img"},
            "potion": {self.data / "Item/Consume/0200.img", self.data / "String/Consume.img"},
            "return_scroll": {self.data / "Item/Consume/0203.img", self.data / "String/Consume.img"},
            "weapon": {self.data / "Character/Weapon/01322005.img", self.data / "String/Eqp.img"},
        }
        for key, result in (
            ("map", map_data),
            ("monster", monster),
            ("npc", npc),
            ("potion", potion),
            ("return_scroll", return_scroll),
            ("weapon", weapon),
        ):
            with self.subTest(id=result["id"]):
                paths = {str(path) for path in expected[key]}
                self.assertEqual(paths, set(result["metadata_source"]))
                self.assertEqual(
                    {path: hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in paths},
                    {entry["path"]: entry["sha256"] for entry in result["metadata_sources"]},
                )
                self.assertEqual("local-original-img", result["source_kind"])
                self.assertIsNone(result["resource_version"])
                self.assertIsNone(result["resource_manifest"])
        self.assertEqual(str(self.data / "Map002/Map/Map0/000050000.img"), map_data["geometry_source"])

    def test_point_queries_ignore_unrelated_files_and_branches(self) -> None:
        for other in (
            "String/Skill.img",
            "Character/Cap/01000000.img",
            "Item/Etc/0400.img",
            "Map002/Map/Map0/000060000.img",
            "Map/Map/Map9/999999999.img",
        ):
            path = self.data / other
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"not requested")
        write_img(self.data / "String/Eqp.img", {"Eqp": {"Weapon": {"1322005": {"name": "木棍"}}}})
        write_img(self.data / "String/Map.img", {"victoria": {"50000": {"mapName": "蜗牛树林"}}})
        write_img(self.data / "String/Etc.img", {"Etc": {"4000000": {"name": "蜗牛壳"}}})
        write_img(
            self.data / "Item/Consume/0200.img",
            {
                "02000000": {"info": {"price": 50}, "spec": {"hp": 50}, "effect": Uol("../../Etc/0400.img/unused")},
                "02000001": Uol("../missing.img/02000001"),
            },
        )
        with (
            patch("beidou_pilot.img_resources.ImgDirectory", side_effect=AssertionError("不应打开无关引用")),
            patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened,
        ):
            catalog = Catalog(self.root)
            self.assertEqual(catalog.item(1322005)["name"], "木棍")
            self.assertEqual(catalog.item(2000000)["spec"], {"hp": 50})
            self.assertEqual(catalog.item_name(4000000), "蜗牛壳")
            self.assertEqual(catalog.map(50000)["name"], "蜗牛树林")
            self.assertEqual(catalog.monster(100100)["name"], "绿蜗牛")
        actual = [call.args[0].relative_to(self.data).as_posix() for call in opened.call_args_list]
        self.assertCountEqual(
            actual,
            [
                "Character/Weapon/01322005.img",
                "Item/Consume/0200.img",
                "Map002/Map/Map0/000050000.img",
                "Mob/0100100.img",
                "String/Eqp.img",
                "String/Consume.img",
                "String/Etc.img",
                "String/Map.img",
                "String/Npc.img",
                "String/Mob.img",
            ],
        )

    def test_life_map_indexes_share_a_single_scan_of_the_selected_maps(self) -> None:
        catalog = Catalog(self.root)

        with patch("beidou_pilot.catalog.ImgDirectory", wraps=ImgDirectory) as opened:
            npc_maps = catalog.maps_with_npc(2003)
            monster_maps = catalog.maps_with_monster(100100)
        self.assertEqual(opened.call_count, 4)
        self.assertTrue(all(call.kwargs["single_file"] for call in opened.call_args_list))

        self.assertEqual((40000, 50000), npc_maps)
        self.assertEqual((40000, 50000, 60000), monster_maps)
        self.assertEqual((70000,), catalog.maps_with_npc(2010))
        self.assertEqual((), catalog.maps_with_npc(9999999))
        self.assertEqual((), catalog.maps_with_monster(9999999))
        self.assertIs(npc_maps, catalog.maps_with_npc(2003))
        self.assertIs(monster_maps, catalog.maps_with_monster(100100))
        self.assertEqual(50000, catalog.map(70000)["info"]["returnMap"])
        self.assertEqual(str(self.data / "Map/Map/Map0/000070000.img"), catalog.map(70000)["geometry_source"])

    def test_absent_entries_and_unresolved_links_remain_unknown(self) -> None:
        catalog = Catalog(self.root)
        potion = catalog.item(2000001)
        npc = catalog.npc(2005)
        monster = catalog.monster(100101)

        self.assertIsNone(potion["name"])
        self.assertIsNone(potion["price"])
        self.assertEqual({}, potion["spec"])
        self.assertEqual({}, potion["requirements"])
        self.assertTrue(potion["unavailable"])
        self.assertIsNone(npc["name"])
        self.assertIsNone(npc["click_rect"])
        self.assertTrue(npc["unavailable"])
        self.assertNotIn(str(self.data / "Npc/missing.img"), npc["metadata_source"])
        self.assertTrue(any("/stand/0" in reason for reason in npc["unavailable"]))
        self.assertFalse(any("/walk/" in reason for reason in npc["unavailable"]))
        self.assertIsNone(monster["name"])
        self.assertEqual({}, monster["info"])
        self.assertTrue(monster["unavailable"])

    def test_unresolved_img_references_do_not_supply_placeholder_geometry(self) -> None:
        write_img(
            self.data / "String/Npc.img",
            {
                "2003": {"name": "罗宾"},
                "2006": {"name": "缺失引用"},
                "2007": {"name": "未解析引用链"},
                "2008": {"name": "缺失地图引用"},
                "2009": {"name": "有效外链"},
                "2010": {"name": "缺失来源"},
                "2011": {"name": "有效来源"},
                "2012": {"name": "未解析来源链"},
            },
        )
        write_img(
            self.data / "Npc/0002006.img",
            {"stand": {"0": Canvas(10, 20, {"origin": Vector(1, 2), "_outlink": "missing.img/b.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002007.img",
            {"stand": {"0": Canvas(12, 24, {"origin": Vector(2, 4), "_outlink": "0002006.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002008.img",
            {"stand": {"0": Canvas(14, 28, {"origin": Vector(3, 6), "_outlink": "Map/Map0/000050000.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002009.img",
            {"stand": {"0": Canvas(1, 1, {"origin": Vector(20, 50), "_outlink": "0002004.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002010.img",
            {"stand": {"0": Canvas(10, 20, {"origin": Vector(1, 2), "source": "missing.img/b.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002011.img",
            {"stand": {"0": Canvas(1, 1, {"origin": Vector(20, 50), "source": "0002004.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002012.img",
            {"stand": {"0": Canvas(12, 24, {"origin": Vector(2, 4), "source": "0002010.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/b.img",
            {"stand": {"0": Canvas(91, 92, {"origin": Vector(20, 50)})}},
        )
        catalog = Catalog(self.root)
        for npc_id in (2006, 2007, 2008, 2010, 2012):
            with self.subTest(npc_id=npc_id):
                npc = catalog.npc(npc_id)
                self.assertIsNone(npc["click_rect"])
                self.assertNotIn(str(self.data / "Npc/b.img"), npc["metadata_source"])

        linked = catalog.npc(2009)
        sourced = catalog.npc(2011)
        self.assertEqual({"left": -20, "top": -50, "right": 20, "bottom": 10}, linked["click_rect"])
        self.assertEqual(linked["click_rect"], sourced["click_rect"])
        self.assertIn(str(self.data / "Npc/0002004.img"), linked["metadata_source"])
        self.assertIn(str(self.data / "Npc/0002004.img"), sourced["metadata_source"])

    def test_mixed_reference_chains_wait_for_resolved_geometry(self) -> None:
        write_img(
            self.data / "Npc/0002013.img",
            {"stand": {"0": Canvas(1, 1, {"source": "0002014.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002014.img",
            {"stand": {"0": Canvas(3, 4, {"_outlink": "missing.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002015.img",
            {"stand": {"0": Canvas(1, 1, {"source": "0002016.img/stand/0", "origin": Vector(7, 8)})}},
        )
        write_img(
            self.data / "Npc/0002016.img",
            {"stand": {"0": Canvas(3, 4, {"_outlink": "0002004.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002017.img",
            {"stand": {"0": Uol("../../0002014.img/stand/0")}},
        )
        write_img(
            self.data / "Npc/0002018.img",
            {"stand": {"0": Canvas(1, 1, {"_outlink": "0002019.img/stand/0"})}},
        )
        write_img(
            self.data / "Npc/0002019.img",
            {"stand": {"0": Canvas(5, 6, {"_inlink": "missing/0"})}},
        )

        catalog = Catalog(self.root)
        for npc_id in (2013, 2017, 2018):
            with self.subTest(npc_id=npc_id):
                result = catalog.npc(npc_id)
                self.assertIsNone(result["click_rect"])
                self.assertTrue(any("missing_" in reason for reason in result["unavailable"]))
        result = catalog.npc(2015)
        self.assertEqual(result["click_rect"], {"left": -7, "top": -8, "right": 33, "bottom": 52})
        self.assertEqual(
            {"Npc.img", "0002015.img", "0002004.img"}, {Path(path).name for path in result["metadata_source"]}
        )

    def test_template_queries_follow_only_requested_properties_and_frames(self) -> None:
        npc = self.data / "Npc"
        (npc / "unrelated.img").write_bytes(b"invalid")
        (self.data / "Mob/broken.img").write_bytes(b"invalid")
        original = write_img(
            npc / "0002010.img",
            {
                "stand": {
                    "0": Canvas(10, 20, {"origin": Vector(3, 5)}),
                    "1": Canvas(1, 1, {"_outlink": "Npc/0002004.img/stand/0"}),
                }
            },
        )
        write_img(self.data / "Mob/0100102.img", {"info": Uol("../0100100.img/info")})
        catalog = Catalog(self.root)
        monster = catalog.monster(100102)
        self.assertEqual(monster["info"]["maxHP"], 8)
        self.assertIn(str(self.data / "Mob/0100100.img"), monster["metadata_source"])
        result = catalog.npc(2010)
        self.assertEqual(result["click_rect"], {"left": -3, "top": -5, "right": 7, "bottom": 15})
        self.assertEqual(set(result["metadata_source"]), {str(original), str(self.data / "String/Npc.img")})

    def test_npc_retries_a_missing_reference_and_diagnoses_bad_links(self) -> None:
        npc = self.data / "Npc"
        write_img(
            npc / "0002010.img",
            {
                "stand": {
                    "0": Canvas(
                        1,
                        1,
                        {
                            "_outlink": "Npc/_Canvas/0002020.img/stand/0",
                            "origin": Vector(22, 50),
                        },
                    )
                }
            },
        )
        catalog = Catalog(self.root)
        result = catalog.npc(2010)
        self.assertIsNone(result["click_rect"])
        self.assertTrue(any("missing_file" in value and "0002020.img" in value for value in result["unavailable"]))
        target = write_img(npc / "_Canvas/0002020.img", {"stand": {"0": Canvas(44, 60, {})}})
        result = catalog.npc(2010)
        self.assertEqual(result["click_rect"], {"left": -22, "top": -50, "right": 22, "bottom": 10})
        self.assertIn(str(target), result["metadata_source"])
        for link, code in [
            ("bad", "invalid_link"),
            ("", "invalid_link"),
            ("0002011", "link_cycle"),
            (Vector(1, 2), "invalid_link"),
            (Uol("../../missing.img/info/link"), "missing_file"),
        ]:
            write_img(
                npc / "0002011.img", {"info": {"link": link}, "stand": {"0": Canvas(22, 50, {"origin": Vector(1, 1)})}}
            )
            result = catalog.npc(2011)
            self.assertIsNone(result["click_rect"])
            self.assertTrue(any(code in value for value in result["unavailable"]))
        (npc / "0002012.img").mkdir()
        with self.assertRaises(ClientError) as raised:
            catalog.npc(2012)
        self.assertEqual(raised.exception.details["kind"], "invalid_img")

    def test_legacy_xml_and_nx_are_not_catalog_sources(self) -> None:
        xml = self.root / "xml/String.wz/Mob.img.xml"
        xml.parent.mkdir(parents=True)
        xml.write_text(
            '<imgdir name="Mob.img"><imgdir name="100100"><string name="name" value="XML蜗牛"/></imgdir></imgdir>'
        )
        (self.root / "nx").mkdir()
        (self.root / "nx/Mob.nx").write_bytes(b"PKG4")

        result = Catalog(self.root).monster(100100)

        self.assertEqual("绿蜗牛", result["name"])
        self.assertEqual(8, result["info"]["maxHP"])
        self.assertEqual(
            {str(self.data / "String/Mob.img"), str(self.data / "Mob/0100100.img")}, set(result["metadata_source"])
        )
        self.assertEqual("local-original-img", result["source_kind"])
        self.assertIsNone(result["resource_version"])

    def test_catalog_reads_in_fresh_process_without_client_runtime(self) -> None:
        # No client assets, GUI DLL, bridge, account or server configuration exists here.
        config = self.root / "config/resources.json"
        result = subprocess.run(
            [
                sys.executable,
                "-c",
                """
import json
from pathlib import Path
from beidou_pilot.catalog import Catalog
catalog = Catalog(Path.cwd())
print(json.dumps([catalog.map(50000), catalog.npc(2003),
                  catalog.monster(100100), catalog.item(2000000)]))
""",
            ],
            cwd=self.root,
            env={
                **os.environ,
                "MAPLE_RESOURCES_CONFIG": str(config),
                "PYTHONPATH": str(Path(__file__).resolve().parents[1]),
            },
            capture_output=True,
            text=True,
            check=True,
            timeout=30,
        )
        map_data, npc, monster, potion = json.loads(result.stdout)
        self.assertEqual(
            ["蜗牛树林", "罗宾", "绿蜗牛", "红色药水"], [entry["name"] for entry in (map_data, npc, monster, potion)]
        )
        self.assertEqual({"left": -20, "top": -50, "right": 20, "bottom": 10}, npc["click_rect"])
        self.assertEqual(50, potion["spec"]["hp"])
        for entry in (map_data, npc, monster, potion):
            self.assertEqual("local-original-img", entry["source_kind"])
            self.assertTrue(all(Path(path).is_relative_to(self.data) for path in entry["metadata_source"]))

    def test_missing_img_does_not_fall_back_to_legacy_resources(self) -> None:
        # Legacy content at the configured resource root must not fill missing IMG data.
        legacy = self.data / "String.wz/Mob.img.xml"
        legacy.parent.mkdir()
        legacy.write_text(
            '<imgdir name="Mob.img"><imgdir name="100100"><string name="name" value="旧XML"/></imgdir></imgdir>'
        )
        (self.data / "Mob.nx").write_bytes(b"PKG4")
        (self.data / "String/Mob.img").unlink()
        (self.data / "Mob/0100100.img").unlink()

        monster = Catalog(self.root).monster(100100)

        self.assertIsNone(monster["name"])
        self.assertEqual({}, monster["info"])
        self.assertEqual([], monster["metadata_source"])
        self.assertEqual("unavailable", monster["source_kind"])

    def test_map_retains_all_used_name_sources_but_does_not_leak_them_to_the_next_query(self) -> None:
        external = write_img(self.data / "String/extra.img", {"first": {"name": "别名商人"}})
        write_img(self.data / "String/Npc.img", {"2003": Uol("../extra.img/first"), "2010": {"name": "本地商人"}})
        write_img(
            self.data / "Map002/Map/Map0/000050000.img",
            {
                "life": {"0": {"type": "n", "id": "2003"}, "1": {"type": "n", "id": "2010"}},
            },
        )
        catalog = Catalog(self.root)
        result = catalog.map(50000)
        self.assertEqual([row["name"] for row in result["npcs"]], ["别名商人", "本地商人"])
        self.assertIn(str(external), result["metadata_source"])
        self.assertNotIn(str(external), catalog.map(70000)["metadata_source"])

    def test_map_sources_exclude_unrelated_static_names(self) -> None:
        write_img(
            self.data / "Map002/Map/Map0/000050000.img",
            {"info": {}, "foothold": {"1": {"0": {"5": {"x1": 90, "x2": 180, "y1": 335, "y2": 335}}}}},
        )
        result = Catalog(self.root).map(50000)

        self.assertEqual([], result["npcs"])
        self.assertEqual([], result["monsters"])
        self.assertEqual("local-original-img", result["source_kind"])
        self.assertEqual(
            {str(self.data / "Map002/Map/Map0/000050000.img"), str(self.data / "String/Map.img")},
            set(result["metadata_source"]),
        )


if __name__ == "__main__":
    unittest.main()
