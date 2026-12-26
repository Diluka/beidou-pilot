"""Use the GUI provider and original-format IMG fixtures; no game resources required."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from .img_fixture import Vector, write_img


class GuiSkillData(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = TemporaryDirectory(prefix="gui-skill-data-")
        cls.addClassCleanup(build.cleanup)
        cls.executable = Path(build.name) / "skill-data"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-Ishared/lua-runtime",
                "-Ibeidou-ijl15/ezorsia",
                "cli/test/gui_skill_data_contract.cpp",
                "beidou-ijl15/ezorsia/NativeSkillData.cpp",
                "shared/lua-runtime/Observation.cpp",
                "shared/img/ImgResources.cpp",
                "shared/img/ImgKeys.cpp",
                "-o",
                str(cls.executable),
            ],
            cwd=Path(__file__).resolve().parents[2],
            check=True,
            timeout=90,
        )

    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def observe(self, *requests):
        run = subprocess.run(
            [self.executable],
            input="".join(f"{root}\n{sid} {lv} {master}\n" for root, sid, lv, master in requests),
            text=True,
            capture_output=True,
            check=True,
            timeout=10,
        )
        return [
            json.loads(line)[str(sid)] for line, (_, sid, _, _) in zip(run.stdout.splitlines(), requests, strict=True)
        ]

    def test_current_level_and_root_not_an_embedded_catalog(self):
        other = self.root / "second"
        write_img(self.root / "String/Skill.img", {"4001344": {"name": "现场名字"}})
        write_img(
            self.root / "Skill/400.img",
            {
                "skill": {
                    "4001344": {
                        "level": {
                            "1": {"mpCon": 37, "damage": 65, "bulletCount": 4, "extra": 999},
                            "2": {"mpCon": 0, "mad": 83, "attackCount": 3, "range": 45},
                        }
                    }
                }
            },
        )
        write_img(other / "Skill/400.img", {"skill": {"4001344": {"level": {"1": {"mpCon": 2}}}}})
        first, same, second, absent, changed = self.observe(
            (self.root, 4001344, 1, 0),
            (self.root, 4001344, 1, 10),
            (self.root, 4001344, 2, 10),
            (self.root, 4001344, 3, 10),
            (other, 4001344, 1, 0),
        )
        self.assertEqual(
            first,
            {
                "level": 1,
                "master_level": None,
                "name": "现场名字",
                "resource": {"mpCon": 37, "damage": 65, "bulletCount": 4},
            },
        )
        self.assertEqual(same, {**first, "master_level": 10})
        self.assertEqual(second["resource"], {"mpCon": 0, "mad": 83, "attackCount": 3, "range": 45})
        self.assertNotIn("resource", absent)
        self.assertEqual(changed, {"level": 1, "master_level": None, "resource": {"mpCon": 2}})

    def test_target_count_and_costs_are_independent_per_level(self):
        area = {"mpCon": 8, "hpCon": 10, "damage": 130, "mobCount": 6, "attackCount": 2}
        projectile = {"mpCon": 12, "damage": 110, "bulletCount": 3, "bulletConsume": 1}
        levels = {"1": area, "2": projectile}
        for level, field in enumerate(("mobCount", "hpCon", "bulletConsume"), 3):
            levels[str(level)] = {**area, field: "invalid"}
        write_img(self.root / "Skill/100.img", {"skill": {"1001005": {"level": levels}}})
        first, second, *invalid = self.observe(*[(self.root, 1001005, level, 0) for level in range(1, 6)])
        self.assertEqual(first["resource"], area)
        self.assertEqual(second["resource"], projectile)
        for level, record in enumerate(invalid, 3):
            self.assertEqual(record, {"level": level, "master_level": None})

    def test_only_complete_vector_pairs_are_projected_at_the_learned_level(self):
        scalars = {"mpCon": 0, "damage": 130, "mobCount": 6}
        lt, rb = Vector(-320, -90), Vector(0, 24)
        levels = {
            "1": {**scalars, "lt": lt, "rb": rb},
            "2": {**scalars, "lt": lt},
            "3": {**scalars, "rb": rb},
            "4": {**scalars, "lt": {"x": -320, "y": -90}, "rb": rb},
            "5": {**scalars, "lt": lt, "rb": 0},
            "6": {"lt": Vector(-400, 0), "rb": Vector(200, 30)},
        }
        write_img(self.root / "Skill/100.img", {"skill": {"1001005": {"level": levels}}})
        first, *partial, last = self.observe(*[(self.root, 1001005, level, 10) for level in range(1, 7)])
        self.assertEqual(first["resource"], {**scalars, "lt": {"x": -320, "y": -90}, "rb": {"x": 0, "y": 24}})
        for level, record in enumerate(partial, 2):
            self.assertEqual(record, {"level": level, "master_level": 10, "resource": scalars})
        self.assertEqual(last["resource"], {"lt": {"x": -400, "y": 0}, "rb": {"x": 200, "y": 30}})

    def test_missing_or_malformed_resources_preserve_native_learned_levels(self):
        write_img(self.root / "String/Skill.img", {"0001000": {"name": "新手技能"}})
        write_img(self.root / "Skill/000.img", {"skill": {"0001000": {"level": {"1": {"mpCon": 3}}}}})
        write_img(self.root / "Skill/300.img", {"skill": {"3001005": {"level": {"2": {"bulletCount": "2"}}}}})
        (self.root / "Skill/200.img").write_bytes(b"not an IMG")
        beginner, malformed, corrupt, missing = self.observe(
            (self.root, 1000, 1, 0),
            (self.root, 3001005, 2, 0),
            (self.root, 2001004, 3, 0),
            ("", 4001344, 4, 0),
        )
        self.assertEqual(beginner, {"level": 1, "master_level": None, "name": "新手技能", "resource": {"mpCon": 3}})
        for level, record in enumerate([malformed, corrupt, missing], 2):
            self.assertEqual(record, {"level": level, "master_level": None})
