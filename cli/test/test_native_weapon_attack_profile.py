"""Check V17 memory and original-format IMG together, without client assets."""

import json
import pathlib
import subprocess
import tempfile
import unittest

from .img_fixture import Vector, write_img

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeWeaponAttackProfileTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(build.cleanup)
        cls.executable = pathlib.Path(build.name) / "native-weapon-attack-profile"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-fPIC",
                "-shared",
                "shared/img/ImgResources.cpp",
                "shared/img/ImgKeys.cpp",
                "-o",
                str(pathlib.Path(build.name) / "libbeidou-img.so"),
            ],
            cwd=ROOT,
            check=True,
            timeout=90,
        )
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-Ibeidou-ijl15/ezorsia",
                "-Ishared/lua-runtime",
                "cli/test/native_weapon_attack_profile_contract.cpp",
                "beidou-ijl15/ezorsia/NativeSkillData.cpp",
                "shared/lua-runtime/Observation.cpp",
                f"-L{build.name}",
                "-Wl,-rpath,$ORIGIN",
                "-lbeidou-img",
                "-o",
                str(cls.executable),
            ],
            cwd=ROOT,
            check=True,
            timeout=90,
        )

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name)

    def weapon(self, item, attack, family):
        write_img(self.root / f"Character/Weapon/{item:08}.img", {"info": {"attack": attack, "afterImage": family}})

    def observe(self, *ids):
        lines = subprocess.check_output([self.executable, self.root, *map(str, ids)], text=True).splitlines()
        return [json.loads(line) for line in lines]

    def test_verified_weapon_profile_contract(self):
        write_img(
            self.root / "Character/Weapon/01442007.img",
            {"info": {"attack": 2, "afterImage": "poleArm", "reqLevel": 20, "reqJob": 1, "attackSpeed": 7}},
        )
        write_img(
            self.root / "Character/Cap/01002000.img",
            {"info": {"attack": 2, "afterImage": "poleArm", "reqDEX": 10, "reqLUK": 5}},
        )
        write_img(self.root / "Character/Cap/01002001.img", {"info": {"reqSTR": "bad"}})
        self.weapon(1472063, 7, "swordOL")
        self.weapon(1452053, "3", "bow")
        self.weapon(1442009, 2, "poleArm")
        first = {"lt": Vector(-133, -120), "rb": Vector(-51, 24)}
        second = {"lt": Vector(-111, -46), "rb": Vector(-24, 0)}
        write_img(
            self.root / "Character/Afterimage/poleArm.img",
            {
                "0": {"swingP1": first, "incomplete": first, "missing": first, "bad": first, "empty": first},
                "1": {"swingP1": first, "incomplete": first, "missing": first, "bad": first, "empty": first},
                "10": {
                    "swingP1": second,
                    "incomplete": {"lt": Vector(-99, -30)},
                    "bad": {**first, "rb": 0},
                    "empty": {**first, "rb": Vector(-133, 0)},
                    "late": first,
                },
                "charge": {},
            },
        )
        (character,) = self.observe()
        self.assertEqual(
            character["attack_profile"],
            {
                "weapon_id": 1442007,
                "family": "poleArm",
                "action_set": 2,
                "move_action": 2,
                "actions": {"swingP1": [[-133, -120, -51, 24], [-111, -46, -24, 0]]},
            },
        )

    def test_templates_replace_the_id_list_but_not_the_arrow_glove_exception(self):
        self.weapon(1452052, 3, "swordTS")
        self.weapon(1472063, 7, "swordOL")
        self.weapon(1452053, "3", "bow")
        self.weapon(1452054, 3, "../bow")
        self.weapon(1452055, 3, "bow")
        write_img(self.root / "Character/Afterimage/bow.img", {"0": {"shoot1": {}}})
        first, glove, malformed, unsafe, second = self.observe(1452052, 1472063, 1452053, 1452054, 1452055)
        self.assertEqual(
            first,
            {"weapon_id": 1452052, "family": "swordTS", "action_set": 3, "move_action": 0, "actions_pending": True},
        )
        self.assertEqual(second, {"weapon_id": 1452055, "family": "bow", "action_set": 3, "move_action": 0})
        self.assertIsNone(glove)
        self.assertIsNone(malformed)
        self.assertIsNone(unsafe)

    def test_afterimage_open_failure_stays_pending_until_retry(self):
        self.weapon(1442007, 2, "poleArm")
        write_img(
            self.root / "Character/Afterimage/restored.img",
            {"0": {"swingP1": {"lt": Vector(-133, -120), "rb": Vector(-51, 24)}}},
        )
        first, waiting, restored, cached = self.observe("retry")
        fields = {"weapon_id": 1442007, "family": "poleArm", "action_set": 2, "move_action": 0}
        self.assertEqual(first, {**fields, "actions_pending": True})
        self.assertEqual(waiting, first)
        self.assertEqual(restored, {**fields, "actions": {"swingP1": [[-133, -120, -51, 24]]}})
        self.assertEqual(cached, restored)

    def test_shared_family_does_not_override_weapon_action_set(self):
        for item, attack in ((1322005, 1), (1372000, 6), (1382000, 6)):
            self.weapon(item, attack, "mace")
        write_img(self.root / "Character/Weapon/01382058.img", {"info": {"cash": 1}})
        write_img(
            self.root / "Character/Afterimage/mace.img",
            {"0": {"swingO1": {"lt": Vector(-77, -61), "rb": Vector(0, -9)}}},
        )
        mace, wand, staff, appearance = self.observe(1322005, 1372000, 1382000, 1382058)
        self.assertEqual(mace["action_set"], 1)
        self.assertEqual(mace["actions"], {"swingO1": [[-77, -61, 0, -9]]})
        self.assertEqual(wand, {**mace, "weapon_id": 1372000, "action_set": 6})
        self.assertEqual(staff, {**mace, "weapon_id": 1382000, "action_set": 6})
        self.assertIsNone(appearance)

    def test_runtime_and_published_state_use_the_same_profile_document(self) -> None:
        runtime = (ROOT / "shared/lua-runtime/TickRuntime.cpp").read_text(encoding="utf-8")
        bridge = (ROOT / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text(encoding="utf-8")
        self.assertIn("observed.character.attackProfile.AddTo(value);", runtime)
        self.assertIn("state.character.attackProfile.AddTo(character);", bridge)
        self.assertIn("NativeWeaponAttackProfile::Capture", bridge)


if __name__ == "__main__":
    unittest.main()
