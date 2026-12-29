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
        for group in (0, 200, 211, 232, 1000, 1211, 2000, 2112):
            write_img(
                self.skills / f"{group:03}.img",
                {"skill": {f"{group * 10000 + 1:07}": {"level": {"1": {"x": 105}}}}},
            )

    def test_job_family_and_beginner(self):
        for job, groups in [
            (0, [0]),
            (200, [0, 200, 211, 232]),
            (210, [0, 200, 211, 232]),
            (211, [0, 200, 211, 232]),
            (232, [0, 200, 211, 232]),
            (1211, [1000, 1211]),
            (2112, [2000, 2112]),
        ]:
            with self.subTest(job=job):
                prepare(self.backend, self.path, job)
                self.assertEqual(
                    self.path.read_text().splitlines(),
                    [f"1\t{len(groups)}", *(f"{group * 10000 + 1}\t1\tx=105" for group in groups)],
                )

    def test_sparse_levels(self):
        levels = {"1": {"acc": "12", "mpCon": 0, "pdd": -5, "hs": "h1"}, "2": {"time": 90, "x": 7}}
        write_img(self.skills / "300.img", {"skill": {"3001003": {"level": levels}}})
        prepare(self.backend, self.path, 300)
        self.assertEqual(
            self.path.read_text(),
            "1\t3\n1\t1\tx=105\n3001003\t1\tacc=12\tmpCon=0\tpdd=-5\n3001003\t2\ttime=90\tx=7\n",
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
