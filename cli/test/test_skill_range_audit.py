"""Resource hints are not native skill effects or hit geometry."""

from pathlib import Path
import tempfile
import unittest

from beidou_pilot.skill_range_audit import inventory
from test.img_fixture import Vector, write_img


class SkillRangeAuditTest(unittest.TestCase):
    def test_preserves_level_fields_and_unknowns(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            write_img(root / "200.img", {"skill": {
                "2001005": {"level": {"20": {"mpCon": 20}}},
                "2001006": {"range": 140, "level": {
                    "10": {"lt": Vector(-100, -45), "rb": Vector(50, 20)},
                    "2": {"lt": Vector(-90, -40)},
                }},
                "metadata": {"range": 20},
            }})
            write_img(root / "230.img", {"info": {"note": "no skill directory"}})
            write_img(root / "MobSkill.img", {"skill": {"101": {"range": 20}}})
            actual = inventory(root)
            self.assertEqual(actual, inventory(root))

        self.assertEqual(actual["group_images"], 2)
        self.assertEqual(actual["unparsed_groups"], ["230.img"])
        self.assertEqual(actual["unparsed_entries"], [{"image": "200.img", "name": "metadata"}])
        self.assertEqual(actual["non_group_images"], ["MobSkill.img"])
        missing, hinted = actual["skills"]
        self.assertEqual(missing["skill_id"], 2001005)
        self.assertEqual(missing["range_evidence"], "unknown")
        self.assertEqual(missing["levels"][0]["fields"], {})
        self.assertEqual(hinted["range_evidence"], "resource_hint")
        self.assertEqual(hinted["root"]["fields"]["range"], {"type": "long", "value": "140"})
        self.assertEqual([row["level"] for row in hinted["levels"]], [2, 10])
        self.assertFalse(hinted["levels"][0]["has_box_hint"])
        self.assertTrue(hinted["levels"][1]["has_box_hint"])
        self.assertEqual(hinted["levels"][1]["fields"]["lt"], {"type": "vector", "x": "-100", "y": "-45"})
