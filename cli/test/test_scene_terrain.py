"""Terrain contract over the shared restricted IMG C API nodes."""

from copy import deepcopy
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from test.img_fixture import Uol, write_img


FOOTHOLDS = [
    {"id": 5, "x1": -90, "x2": 180, "y1": 335, "y2": 335, "prev": 0, "next": 7},
    {"id": 7, "x1": 180, "x2": 250, "y1": 335, "y2": 290, "prev": 5, "next": 9},
    {"id": 9, "x1": 250, "x2": 250, "y1": 290, "y2": 120, "prev": 7, "next": 0},
]
ROPE = {"index": 1, "x": 262, "y1": -23, "y2": 333, "l": 0, "uf": 1}


# Richer static geometry for the navigation topology contract: a wall splits a
# merged floor, and the fixtures cover walk/step/jumpup/drop/rope candidates.
NAVIGATION_FOOTHOLDS = [
    {"id": 1, "x1": -200, "x2": 0, "y1": 300, "y2": 300, "prev": 0, "next": 2},
    {"id": 2, "x1": 0, "x2": 200, "y1": 300, "y2": 300, "prev": 1, "next": 0},
    {"id": 3, "x1": 240, "x2": 400, "y1": 250, "y2": 250, "prev": 0, "next": 0},
    {"id": 4, "x1": 402, "x2": 560, "y1": 250, "y2": 250, "prev": 0, "next": 0},
    {"id": 5, "x1": 250, "x2": 350, "y1": 300, "y2": 300, "prev": 0, "next": 0},
    {"id": 6, "x1": 230, "x2": 320, "y1": 400, "y2": 400, "prev": 0, "next": 0},
    {"id": 7, "x1": 100, "x2": 200, "y1": 200, "y2": 200, "prev": 0, "next": 0},
    {"id": 8, "x1": 100, "x2": 100, "y1": 250, "y2": 320, "prev": 0, "next": 0},
]
NAVIGATION_ROPE = {"index": 2, "x": 140, "y1": 100, "y2": 320}


def map_properties() -> dict:
    return {
        "info": {},
        "foothold": {
            "1": {"0": {str(row["id"]): {key: value for key, value in row.items() if key != "id"} for row in FOOTHOLDS}}
        },
        "ladderRope": {"1": {key: value for key, value in ROPE.items() if key != "index"}},
    }


def navigation_properties() -> dict:
    return {
        "info": {},
        "foothold": {
            "1": {
                "0": {
                    str(row["id"]): {key: value for key, value in row.items() if key != "id"}
                    for row in NAVIGATION_FOOTHOLDS
                }
            }
        },
        "ladderRope": {
            str(NAVIGATION_ROPE["index"]): {key: value for key, value in NAVIGATION_ROPE.items() if key != "index"}
        },
    }


class SceneTerrainContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.temporary = tempfile.TemporaryDirectory(prefix="scene-terrain-contract-")
        cls.addClassCleanup(cls.temporary.cleanup)
        cls.directory = Path(cls.temporary.name)
        root = Path(__file__).resolve().parents[2]
        native = root / "shared/img"
        shared = root / "shared/lua-runtime"
        library = cls.directory / "libbeidou-img.so"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-O2",
                "-fPIC",
                "-shared",
                str(native / "ImgResources.cpp"),
                str(native / "ImgKeys.cpp"),
                "-o",
                str(library),
            ],
            check=True,
            cwd=cls.directory,
            timeout=90,
        )
        common = [
            "-Wall",
            "-Wextra",
            "-Werror",
            "-ffunction-sections",
            "-fdata-sections",
            "-Wl,--gc-sections",
            f"-I{native}",
            f"-I{shared}",
            str(root / "cli/test/scene_terrain_contract.cpp"),
            str(shared / "Observation.cpp"),
        ]
        linking = [f"-L{cls.directory}", "-Wl,-rpath,$ORIGIN", "-lbeidou-img"]
        cls.executable = cls.directory / "terrain-cpp14"
        subprocess.run(
            ["g++", "-std=c++14", *common, *linking, "-o", str(cls.executable)],
            check=True,
            cwd=cls.directory,
            timeout=90,
        )

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(dir=self.directory)
        self.addCleanup(temporary.cleanup)
        self.data = Path(temporary.name)

    def query(self, properties: dict, map_id: int = 50000) -> list[dict]:
        source = write_img(self.data / f"{map_id:09d}.img", properties)
        completed = subprocess.run(
            [str(self.executable), str(self.data), source.name, str(map_id)],
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        )
        result = json.loads(completed.stdout)
        self.assertEqual(map_id, result["data"]["map_id"])
        self.assertEqual(str(source), result["data"]["source"])
        return [result]

    def assert_failure(self, properties: dict, status: str, error: str) -> None:
        for result in self.query(properties):
            self.assertEqual(status, result["status"])
            self.assertEqual(error, result["error"])
            self.assertNotIn("footholds", result["data"])
            self.assertNotIn("ropes", result["data"])
            self.assertNotIn("navigation", result["data"])

    def test_flat_sloped_wall_and_rope_coordinates_keep_original_connections(self) -> None:
        for result in self.query(map_properties(), 123456789):
            self.assertEqual("ok", result["status"])
            self.assertIsNone(result["error"])
            self.assertEqual(FOOTHOLDS, result["data"]["footholds"])
            self.assertEqual([ROPE], result["data"]["ropes"])
            self.assertEqual([], result["data"]["monster_spawns"])
            self.assertEqual([], result["data"]["portals"])
            self.assertNotIn("terrain", result["data"])

    def test_only_actual_local_return_field_is_projected(self) -> None:
        for value in (100000000, "100000000", 0, 999999999):
            properties = map_properties()
            properties["info"] = {"returnMap": value}
            for result in self.query(properties):
                self.assertEqual(result["data"].get("return_map"), 100000000 if value == 100000000 else None)

    def test_monster_life_records_publish_static_spawn_coordinates(self) -> None:
        properties = map_properties()
        properties["life"] = {
            "0": {"type": "m", "id": "0100100", "x": -20, "y": 335, "fh": 5},
            "1": {"type": "n", "id": "100100", "x": 10, "y": 335, "fh": 5},
            "2": {"type": "m", "x": 200, "y": 290},
            "3": {"type": "m", "id": 100100, "x": 100, "y": 335},
        }
        for result in self.query(properties):
            self.assertEqual("ok", result["status"])
            self.assertEqual(
                [
                    {"x": -20, "y": 335, "foothold": 5, "template_id": 100100},
                    {"x": 200, "y": 290},
                    {"x": 100, "y": 335, "template_id": 100100},
                ],
                result["data"]["monster_spawns"],
            )

    def test_bad_monster_template_does_not_erase_static_spawns(self) -> None:
        properties = map_properties()
        invalid = [0, -1, "0000", "", " 1", "1 ", "+1", "-1", "1.2", "1e2", "2147483648", "9" * 64, {}]
        properties["life"] = {
            str(i): {"type": "m", "id": value, "x": i, "y": 335, "fh": 5} for i, value in enumerate(invalid)
        }
        for result in self.query(properties):
            self.assertEqual("ok", result["status"])
            self.assertCountEqual(
                [{"x": i, "y": 335, "foothold": 5} for i in range(len(invalid))], result["data"]["monster_spawns"]
            )

    def test_malformed_life_record_invalidates_terrain(self) -> None:
        for life in ({"0": {"x": 10, "y": 20}}, {"0": {"type": "m", "x": "10", "y": 20}}):
            with self.subTest(life=life):
                properties = map_properties()
                properties["life"] = life
                self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")

    def test_complete_portal_record_keeps_original_fields(self) -> None:
        properties = map_properties()
        properties["portal"] = {
            "12": {
                "pn": "hp00",
                "x": 1302,
                "y": 93,
                "pt": 10,
                "tm": 100000000,
                "tn": "hp00_1",
                "script": "",
            }
        }
        result = self.query(properties, 100000000)[0]
        self.assertEqual("ok", result["status"])
        self.assertEqual(
            [
                {
                    "index": 12,
                    "name": "hp00",
                    "x": 1302,
                    "y": 93,
                    "type": 10,
                    "target_map_id": 100000000,
                    "target_name": "hp00_1",
                    "script": "",
                }
            ],
            result["data"]["portals"],
        )

    def test_missing_or_mistyped_portal_fields_stay_missing_without_invalidating_terrain(self) -> None:
        properties = map_properties()
        properties["portal"] = {
            "not-an-index": {
                "pn": "partial",
                "x": "1302",
                "y": 93,
                "pt": "10",
                "tn": 7,
                "script": 9,
            }
        }
        result = self.query(properties)[0]
        self.assertEqual("ok", result["status"])
        self.assertEqual([{"name": "partial", "y": 93, "malformed": True}], result["data"]["portals"])
        self.assertEqual(FOOTHOLDS, result["data"]["footholds"])
        self.assertIn("navigation", result["data"])

    def test_duplicate_portal_names_and_img_order_are_preserved(self) -> None:
        properties = map_properties()
        properties["portal"] = {
            "3": {"pn": "same", "x": 10, "y": 20, "pt": 2},
            "1": {"pn": "same", "x": 30, "y": 40, "pt": 3},
        }
        result = self.query(properties)[0]
        self.assertEqual(
            [
                {"index": 3, "name": "same", "x": 10, "y": 20, "type": 2},
                {"index": 1, "name": "same", "x": 30, "y": 40, "type": 3},
            ],
            result["data"]["portals"],
        )

    def test_navigation_uses_foothold_links_for_walls_and_cliff_edges(self) -> None:
        # get_wall follows prev/next (and their neighbours), not arbitrary
        # vertical geometry crossing a floor. A missing link marks a cliff.
        cases = {
            "continuous_floor_with_unlinked_vertical": (
                [(1, 0, 100, 300, 300, 0, 2), (2, 100, 200, 300, 300, 1, 0), (3, 50, 50, 200, 320, 0, 0)],
                [(0, 200, True, True)],
            ),
            "cliff_above_lower_floor": (
                [(1, 0, 100, 300, 300, 0, 0), (2, 110, 250, 400, 400, 0, 0)],
                [(0, 100, True, True), (110, 250, True, True)],
            ),
            "dead_end_wall": (
                [(1, 0, 100, 300, 300, 0, 2), (2, 100, 100, 200, 300, 1, 0)],
                [(0, 100, True, False)],
            ),
        }
        for name, (rows, expected) in cases.items():
            with self.subTest(case=name):
                properties = {
                    "foothold": {
                        "1": {
                            "0": {
                                str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": prev, "next": next_}
                                for i, x1, x2, y1, y2, prev, next_ in rows
                            }
                        }
                    }
                }
                for result in self.query(properties):
                    platforms = result["data"]["navigation"]["platforms"]
                    self.assertEqual(
                        expected, [(p["left"], p["right"], p["open_left"], p["open_right"]) for p in platforms]
                    )
                    if name == "cliff_above_lower_floor":
                        drop = result["data"]["navigation"]["candidates"]["drop"]
                        self.assertIn((1, 2), [(drop[i], drop[i + 1]) for i in range(0, len(drop), 5)])

    def test_one_way_foothold_join_preserves_separate_platforms_and_direction(self) -> None:
        # The branch ends exactly at an interior junction on the main chain,
        # but the receiving foothold's reverse link leads to the main chain.
        main = [(1, 0, 100, 100, 100, 0, 3), (3, 100, 200, 100, 100, 1, 0)]
        branch = (2, 20, 100, 101, 100, 0, 3)
        reversed_branch = (2, 100, 20, 100, 101, 3, 0)
        detached_branch = (2, 20, 100, 101, 100, 0, 0)
        offset_branch = (2, 20, 100, 101, 101, 0, 3)
        for rows, source, target, walk in (
            ([*main, branch], (20, 100), (0, 200), [92, 114, 0]),
            (
                [(1, 20, 100, 101, 100, 0, 3), (2, 0, 100, 100, 100, 0, 3), (3, 100, 200, 100, 100, 2, 0)],
                (20, 100),
                (0, 200),
                [92, 114, 0],
            ),
            ([*main, reversed_branch], (20, 100), (0, 200), [92, 114, 0]),
            ([*main, detached_branch], (20, 100), (0, 200), []),
            ([*main, offset_branch], (20, 100), (0, 200), []),
            (
                [(1, 0, 100, 100, 100, 0, 2), (2, 100, 200, 100, 100, 3, 0), (3, 100, 100, 50, 120, 0, 2)],
                (0, 100),
                (100, 200),
                [],
            ),
            ([(1, 100, 200, 100, 100, 2, 0), (2, 0, 100, 100, 100, 0, 0)], (100, 200), (0, 100), [108, 86, 0]),
        ):
            with self.subTest(rows=rows):
                properties = {
                    "foothold": {
                        "1": {
                            "0": {
                                str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": prev, "next": next_}
                                for i, x1, x2, y1, y2, prev, next_ in rows
                            }
                        }
                    }
                }
                for result in self.query(properties):
                    nav = result["data"]["navigation"]
                    indices = {(p["left"], p["right"]): p["index"] for p in nav["platforms"]}
                    self.assertEqual({source, target}, set(indices))
                    self.assertEqual(
                        [indices[source], indices[target], *walk] if walk else [], nav["candidates"]["walk"]
                    )

    def test_navigation_retains_only_unique_ground_foothold_ids(self) -> None:
        # The original IDs of the Perion slope chain and its overlapping
        # neighbour are independent of the order or numbering of platforms.
        def row(x1: int, x2: int, y1: int, y2: int, prev: int = 0, next_: int = 0) -> dict:
            return {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": prev, "next": next_}

        properties = {
            "foothold": {
                "1": {
                    "0": {
                        "83": row(629, 811, 598, 594, next_=108),
                        "84": row(631, 813, 598, 594),
                        "85": row(631, 813, 598, 594),  # exactly coincident; a different owner
                        "108": row(900, 811, 590, 594, 113, 83),  # reverse endpoints
                        "113": row(900, 950, 590, 588, 108),
                        "201": row(1000, 1100, 700, 700),
                        "202": row(1250, 1300, 720, 720),
                        "0": row(1300, 1380, 700, 700),
                        "-3": row(1400, 1480, 700, 700),
                        "9007199254740993": row(1500, 1580, 700, 700),
                    },
                    "1": {
                        "201": row(1000, 1000, 650, 700),  # ground ID repeated by a wall
                        "202": row(1150, 1200, 710, 710),  # ID repeated by another ground
                        "203": row(1200, 1200, 650, 710),  # wall with a unique ID never maps
                    },
                }
            }
        }
        for result in self.query(properties):
            platforms = result["data"]["navigation"]["platforms"]
            self.assertEqual(list(range(1, len(platforms) + 1)), [p["index"] for p in platforms])
            with_ids = {tuple(p["foothold_ids"]): p for p in platforms if "foothold_ids" in p}
            self.assertEqual({(83, 108, 113), (84,), (85,)}, set(with_ids))
            self.assertEqual(
                [629, 811, 598, 594, 811, 900, 594, 590, 900, 950, 590, 588], with_ids[(83, 108, 113)]["segments"]
            )
            self.assertEqual(with_ids[(84,)]["segments"], with_ids[(85,)]["segments"])
            self.assertNotEqual(with_ids[(84,)]["index"], with_ids[(85,)]["index"])

    def test_map_102000000_linked_wall_steps_have_descending_candidates(self) -> None:
        # Real IMG footholds around the 485 -> 545 -> 605 descent. Vertical
        # links comprise two segments at each ledge, not a free-standing wall.
        rows = [
            (56, 636, 636, 570, 545, 75, 57),
            (57, 636, 714, 545, 545, 56, 58),
            (58, 714, 726, 545, 545, 57, 60),
            (60, 726, 726, 545, 510, 58, 63),
            (63, 726, 726, 510, 485, 60, 64),
            (64, 726, 765, 485, 485, 63, 61),
            (61, 765, 804, 485, 485, 64, 65),
            (65, 804, 855, 485, 485, 61, 62),
            (73, 405, 495, 605, 605, 72, 76),
            (76, 495, 585, 605, 605, 73, 74),
            (74, 585, 636, 605, 605, 76, 75),
            (75, 636, 636, 605, 570, 74, 56),
        ]
        properties = {
            "foothold": {
                "1": {
                    "0": {
                        str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": prev, "next": next_}
                        for i, x1, x2, y1, y2, prev, next_ in rows
                    }
                }
            }
        }
        for result in self.query(properties):
            navigation = result["data"]["navigation"]
            by_height = {p["segments"][2]: p["index"] for p in navigation["platforms"]}
            edges = navigation["candidates"]["drop"]
            pairs = [(edges[i], edges[i + 1]) for i in range(0, len(edges), 5)]
            self.assertIn((by_height[485], by_height[545]), pairs)
            self.assertIn((by_height[545], by_height[605]), pairs)

    def test_overlapping_sloped_platform_samples_safe_jump_strip(self) -> None:
        rows = [(1, -662, 572, 500, 500), (2, -527, 797, -34, 603)]
        properties = {
            "info": {},
            "foothold": {
                "1": {
                    "0": {
                        str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": 0, "next": 0}
                        for i, x1, x2, y1, y2 in rows
                    }
                }
            },
        }
        edges = self.query(properties)[0]["data"]["navigation"]["candidates"]["jumpup"]
        tuples = [edges[i : i + 5] for i in range(0, len(edges), 5)]
        self.assertTrue(any(edge[:2] == [1, 2] and 6 < edge[4] <= 75 for edge in tuples), tuples)
        self.assertFalse(any(edge[:2] == [2, 1] for edge in tuples), tuples)

    def test_overlapping_jump_checks_the_alignment_strip_and_wall(self) -> None:
        for label, source_y, wall, expected in (
            ("narrow-window", 500, False, True),
            ("blocked-window", 500, True, False),
            ("center-alone-too-high-with-tolerance", 550, False, False),
        ):
            with self.subTest(label=label):
                rows = [(1, 0, 140, source_y, source_y), (2, 0, 100, 100, 500)]
                if wall:
                    rows.append((3, 90, 90, 499, 350))
                properties = {
                    "info": {},
                    "foothold": {
                        "1": {
                            "0": {
                                str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": 0, "next": 0}
                                for i, x1, x2, y1, y2 in rows
                            }
                        }
                    },
                }
                navigation = self.query(properties)[0]["data"]["navigation"]
                edges = navigation["candidates"]["jumpup"]
                stationary = [edges[i : i + 5] for i in range(0, len(edges), 5) if edges[i + 2] == edges[i + 3]]
                self.assertEqual(bool(stationary), expected, stationary)
                if expected:
                    [edge] = stationary
                    self.assertTrue(89.25 <= edge[2] <= 92, edge)
                    self.assertLessEqual(edge[4] + 32, 75)

    def test_wall_adjacent_upward_jumps(self) -> None:
        # Observed map 10000 wall and floor endpoints, simplified to merged segments.
        rows = [
            (1, 225, 366, 485, 485),
            (2, 366, 456, 425, 425),
            (3, 456, 495, 365, 365),
            (4, 366, 366, 425, 485),
            (5, 456, 456, 365, 425),
        ]
        properties = {
            "info": {},
            "foothold": {
                "1": {
                    "0": {
                        str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": 0, "next": 0}
                        for i, x1, x2, y1, y2 in rows
                    }
                }
            },
        }
        result = self.query(properties)[0]
        edges = result["data"]["navigation"]["candidates"]["jumpup"]
        tuples = [edges[i : i + 5] for i in range(0, len(edges), 5)]
        self.assertIn([1, 2, 360, 376, 60], tuples)
        self.assertIn([2, 3, 450, 466, 60], tuples)

    def test_wall_jump_rejects_unsafe_geometry(self) -> None:
        base = [(1, 225, 366, 485, 485), (2, 366, 456, 425, 425), (3, 366, 366, 425, 485)]
        cases = {
            "wall_too_high": [base[0], base[1], (3, 366, 366, 420, 485)],
            "rise_too_high": [base[0], (2, 366, 456, 409, 409), (3, 366, 366, 409, 485)],
            "no_landing": [base[0], (2, 366, 366, 425, 425), base[2]],
            "not_standable": [*base, (4, 366, 456, 375, 375)],
            "narrow_target": [base[0], (2, 366, 374, 425, 425), base[2]],
            "landing_blocked": [*base, (4, 376, 376, 400, 450)],
            "middle_wall": [*base, (4, 370, 370, 395, 410)],
            "middle_ceiling": [*base, (4, 360, 368, 390, 390)],
        }
        for name, rows in cases.items():
            with self.subTest(case=name):
                properties = {
                    "info": {},
                    "foothold": {
                        "1": {
                            "0": {
                                str(i): {"x1": x1, "x2": x2, "y1": y1, "y2": y2, "prev": 0, "next": 0}
                                for i, x1, x2, y1, y2 in rows
                            }
                        }
                    },
                }
                for result in self.query(properties):
                    edges = result["data"]["navigation"]["candidates"]["jumpup"]
                    self.assertNotIn((1, 2), [(edges[i], edges[i + 1]) for i in range(0, len(edges), 5)])

    def test_static_navigation_topology_exposes_platforms_walls_ropes_and_candidates(self) -> None:
        for result in self.query(navigation_properties(), 123456789):
            self.assertEqual("ok", result["status"], result)
            navigation = result["data"]["navigation"]
            self.assertEqual(
                {
                    "stand_height": 70,
                    "wall_margin": 12,
                    "min_platform_width": 16,
                    "jump_rise": 75,
                    "drop_min": 4,
                    "drop_max": 65,
                    "rope_grab": 76,
                },
                navigation["model"],
            )
            self.assertEqual([-200, 560], [navigation["terrain_left"], navigation["terrain_right"]])
            self.assertEqual([100, 250, 320], navigation["walls"])
            platforms = navigation["platforms"]
            self.assertEqual(
                [(-200, 200), (240, 400), (402, 560), (250, 350), (230, 320), (100, 200)],
                [(p["left"], p["right"]) for p in platforms],
            )
            self.assertEqual([-200, 0, 300, 300, 0, 200, 300, 300], platforms[0]["segments"])
            self.assertTrue(platforms[0]["open_left"])
            self.assertTrue(platforms[0]["open_right"])
            self.assertEqual(
                [{"index": 2, "x": 140, "y1": 100, "y2": 320, "platforms": [6, 200, 1, 300]}],
                navigation["ropes"],
            )
            self.assertEqual(
                {
                    "walk": [2, 3, 392, 416, 0, 3, 2, 410, 386, 0],
                    "step": [1, 2, 194, 250, 50, 2, 6, 246, 190, 50],
                    "jumpup": [4, 2, 300, 300, 50],
                    "drop": [
                        1,
                        5,
                        192,
                        247.5,
                        100,
                        2,
                        1,
                        248,
                        187.5,
                        50,
                        2,
                        5,
                        248,
                        233,
                        150,
                        3,
                        4,
                        410,
                        343.5,
                        50,
                        4,
                        5,
                        258,
                        238,
                        100,
                        6,
                        1,
                        108,
                        65.5,
                        100,
                        6,
                        2,
                        192,
                        252.5,
                        50,
                        6,
                        4,
                        192,
                        257.5,
                        100,
                        6,
                        5,
                        192,
                        247.5,
                        200,
                    ],
                    "rope": [6, 1, 140, 140, 100, 2, 1, 6, 140, 140, -100, 2],
                },
                navigation["candidates"],
            )

    def test_empty_rope_is_available_and_minimal_rope_fields_are_sufficient(self) -> None:
        properties = map_properties()
        del properties["ladderRope"]
        for result in self.query(properties):
            self.assertEqual("ok", result["status"])
            self.assertEqual([], result["data"]["ropes"])
        properties["ladderRope"] = {"1": {"x": 262, "y1": -23, "y2": 333}}
        for result in self.query(properties):
            self.assertEqual("ok", result["status"])
            self.assertEqual([{"index": 1, "x": 262, "y1": -23, "y2": 333}], result["data"]["ropes"])

    def test_link_does_not_override_or_reject_complete_own_geometry(self) -> None:
        properties = map_properties()
        properties["info"] = {"link": "50001"}
        write_img(self.data / "000050001.img", {"foothold": {"1": {"0": {"1": {"x1": 9999}}}}})
        for result in self.query(properties):
            self.assertEqual("ok", result["status"])
            self.assertEqual(FOOTHOLDS, result["data"]["footholds"])

    def test_empty_own_footholds_is_unavailable_or_link_unsupported_without_fallback(self) -> None:
        self.assert_failure({}, "unavailable", "hunt_terrain_unavailable")
        self.assert_failure({"foothold": {}}, "unavailable", "hunt_terrain_unavailable")
        # Even a present target with valid geometry cannot fill this map.
        write_img(self.data / "000050001.img", map_properties())
        self.assert_failure({"info": {"link": 50001}}, "unsupported", "hunt_terrain_unsupported")

    def test_every_missing_foothold_field_and_noninteger_coordinate_is_invalid(self) -> None:
        for field in ("x1", "x2", "y1", "y2", "prev", "next"):
            with self.subTest(field=field):
                properties = map_properties()
                del properties["foothold"]["1"]["0"]["5"][field]
                self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")
        properties = map_properties()
        properties["foothold"]["1"]["0"]["5"]["x1"] = "-90"
        self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")

    def test_invalid_foothold_id_and_rope_index_are_not_coerced_to_zero(self) -> None:
        properties = map_properties()
        rows = properties["foothold"]["1"]["0"]
        rows["not-an-id"] = rows.pop("5")
        self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")
        properties = map_properties()
        properties["ladderRope"]["not-an-index"] = properties["ladderRope"].pop("1")
        self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")

    def test_incomplete_or_noninteger_rope_cannot_publish_partial_footholds(self) -> None:
        for field in ("x", "y1", "y2"):
            with self.subTest(field=field):
                properties = map_properties()
                del properties["ladderRope"]["1"][field]
                self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")
        properties = map_properties()
        properties["ladderRope"]["1"]["y1"] = "-23"
        self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")

    def test_unresolved_required_geometry_uol_is_not_a_zero_coordinate(self) -> None:
        properties = deepcopy(map_properties())
        properties["foothold"]["1"]["0"]["5"]["x1"] = Uol("missing")
        self.assert_failure(properties, "unavailable", "hunt_terrain_invalid")


if __name__ == "__main__":
    unittest.main()
