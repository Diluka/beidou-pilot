"""以原版格式的 IMG 夹具验证职业分组、等级字段和失败降级。"""

import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from beidou_pilot.backend import Backend
from beidou_pilot.condition_catalog import prepare
from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory
from test.img_fixture import write_img


class ConditionCatalogTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.backend = Mock(spec=Backend, root=root)
        self.path = root / "bot/condition.tsv"
        self.enterContext(patch.dict(os.environ))
        os.environ.pop("MAPLE_RESOURCES_CONFIG", None)
        self.skills = root / "Data/Skill"

    def test_advancement_keeps_only_the_current_branch_and_its_ancestors(self):
        cases = {
            0: {1002},
            200: {1002, 2001002},
            210: {1002, 2001002, 2101001},
            231: {1002, 2001002, 2301002, 2311003},
            232: {1002, 2001002, 2301002, 2311003, 2321005},
            1000: {10001002},
            1211: {10001002, 12001001, 12101000, 12110001},
            2000: {20001002},
            2112: {20001002, 21001001, 21101003, 21111001, 21121003},
        }
        for skill in set().union(*cases.values()):
            write_img(
                self.skills / f"{skill // 10000:03d}.img",
                {"skill": {f"{skill:07d}": {"level": {"1": {"mpCon": 12}}}}},
            )
        (self.skills / "220.img").write_bytes(b"invalid")
        for job, skills in cases.items():
            with self.subTest(job=job):
                prepare(self.backend, self.path, job)
                header, *rows = self.path.read_text().splitlines()
                self.assertEqual(header, f"1\t{len(skills)}")
                self.assertEqual({int(row.split("\t")[0]) for row in rows}, skills)

    def test_thief_can_level_up_without_reading_future_or_unrelated_jobs(self):
        levels = {"1": {"bulletCount": 2, "mpCon": 8}, "2": {"bulletCount": 2, "mpCon": 9}}
        write_img(self.skills / "400.img", {"skill": {"4001344": {"level": levels, "effect": {"0": {"delay": 100}}}}})
        for job in (230, 410, 420, 422):
            (self.skills / f"{job}.img").write_bytes(b"invalid")
        with patch.object(ImgDirectory, "read_tree", autospec=True, side_effect=ImgDirectory.read_tree) as project:
            prepare(self.backend, self.path, 400)
        self.assertEqual([call.args[1] for call in project.call_args_list], [("skill", "4001344", "level")])
        self.assertEqual(
            self.path.read_text().splitlines(),
            ["1\t2", "4001344\t1\tbulletCount=2\tmpCon=8", "4001344\t2\tbulletCount=2\tmpCon=9"],
        )

    def test_sparse_levels(self):
        levels = {"1": {"acc": "12", "mpCon": 0, "pdd": -5, "hs": "h1", "z": 15}, "2": {"time": 90, "x": 7}}
        write_img(self.skills / "300.img", {"skill": {"3001003": {"level": levels}}})
        prepare(self.backend, self.path, 300)
        self.assertEqual(
            self.path.read_text(),
            "1\t2\n3001003\t1\tacc=12\tmpCon=0\tpdd=-5\n3001003\t2\ttime=90\tx=7\n",
        )

    def test_opens_only_matching_skill_files_in_configured_data(self):
        root = self.backend.root
        config = root / "resources.json"
        config.write_text('{"game_data":"configured"}')
        os.environ["MAPLE_RESOURCES_CONFIG"] = str(config)
        skills = root / "configured/Skill"
        write_img(skills / "000.img", {"skill": {"1": {"level": {"1": {"x": 12}}}}})
        (skills / "400.img").write_bytes(b"invalid")
        write_img(root / "configured/Mob/0000001.img", {"info": {"undead": 1}})
        with patch("beidou_pilot.condition_catalog.ImgDirectory", wraps=ImgDirectory) as opened:
            prepare(self.backend, self.path, 0)
        opened.assert_called_once_with(skills / "000.img", single_file=True)
        self.assertEqual(self.path.read_text(), "1\t1\n1\t1\tx=12\n")

    def test_unavailable(self):
        write_img(self.skills / "300.img", {"skill": {"3001003": {"level": {"1": {"mpCon": "bad"}}}}})
        for job in (None, 900, 300):
            with self.subTest(job=job), self.assertRaises(ClientError) as error:
                prepare(self.backend, self.path, job)
            self.assertEqual(error.exception.code, "condition_catalog_unavailable")
            self.assertFalse(self.path.exists())
