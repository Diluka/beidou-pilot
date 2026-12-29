"""Test the GUI observation provider with small original-format Mob IMG fixtures."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from .img_fixture import Canvas, Real, write_img


class GuiMobTemplate(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = TemporaryDirectory(prefix="gui-mob-template-")
        cls.addClassCleanup(build.cleanup)
        cls.executable = Path(build.name) / "mob-template"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-Ishared/lua-runtime",
                "-Ibeidou-ijl15/ezorsia",
                "cli/test/gui_mob_template_contract.cpp",
                "beidou-ijl15/ezorsia/NativeMobTemplate.cpp",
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
        self.frames = {"0": Canvas(40, 32, {})}

    def observe(self, *ids):
        run = subprocess.run(
            [self.executable],
            input="".join(f"{self.root}\n{mid}\n" for mid in ids),
            text=True,
            capture_output=True,
            check=True,
            timeout=10,
        )
        return [json.loads(line) for line in run.stdout.splitlines()]

    def test_flight_is_an_action_not_a_speed_or_grounding_hint(self):
        for mid, speed in enumerate((0, -15, 10), 1):
            write_img(self.root / f"Mob/{mid:07}.img", {"fly": self.frames, "info": {"flySpeed": speed}})
        write_img(self.root / "Mob/0000004.img", {"fly": {"001": Canvas(41, 40, {})}, "jump": self.frames})
        write_img(self.root / "Mob/0000005.img", {"info": {"flySpeed": 10}, "move": self.frames})
        write_img(self.root / "Mob/0000006.img", {"jump": self.frames})
        self.assertEqual(self.observe(1, 2, 3, 4, 5, 6), [{"can_fly": True}] * 4 + [{"can_fly": False}] * 2)

    def test_links_resolve_only_to_local_templates_and_unknown_remains_absent(self):
        for mid, link in enumerate(("0000002", "3", "0000004", "0000003", "../other", "0000099", "00000001"), 1):
            write_img(self.root / f"Mob/{mid:07}.img", {"info": {"link": link}})
        write_img(self.root / "Mob/0000008.img", {"info": {"link": "0000009"}})
        write_img(self.root / "Mob/0000009.img", {"info": {"link": "0000010"}})
        write_img(self.root / "Mob/0000010.img", {"fly": self.frames})
        write_img(self.root / "Mob/0000011.img", {"stand": self.frames, "info": {"flySpeed": 80}})
        write_img(self.root / "Mob/0000012.img", {"fly": "bad", "move": self.frames})
        (self.root / "Mob/0000013.img").write_bytes(b"not an IMG")
        self.assertEqual(self.observe(8, 9, 10), [{"can_fly": True}] * 3)
        self.assertEqual(self.observe(0, 1, 2, 3, 4, 5, 6, 7, 11, 12, 13, 99), [{}] * 12)

    def test_only_explicit_integer_undead_flags_on_unlinked_templates(self):
        mobs = self.root / "Mob"
        for mid, value in enumerate((1, 0, 2, "1", Real(0)), 1):
            write_img(mobs / f"{mid:07}.img", {"info": {"undead": value}})
        write_img(mobs / "0000006.img", {"undead": 1})
        write_img(mobs / "0000007.img", {"info": Canvas(1, 1, {"undead": 1})})
        write_img(mobs / "0000008.img", {"info": {"link": 1, "undead": 1}})
        self.assertEqual(self.observe(1, 2, 3, 4, 5, 6, 7, 8), [{"undead": True}, {"undead": False}] + [{}] * 6)

    def test_only_flight_is_inherited_in_either_lookup_order(self):
        mobs = self.root / "Mob"
        write_img(mobs / "0000001.img", {"info": {"link": "2", "undead": 0}})
        write_img(mobs / "0000002.img", {"info": {"link": "3"}})
        write_img(mobs / "0000003.img", {"info": {"undead": 1}, "fly": self.frames})
        linked = {"can_fly": True}
        target = {"can_fly": True, "undead": True}
        self.assertEqual(self.observe(1, 2, 3, 1), [linked, linked, target, linked])
        self.assertEqual(self.observe(3, 1, 2, 3), [target, linked, linked, target])

    def test_only_encountered_templates_are_retained_until_the_root_changes(self):
        other = self.root / "other"
        path = self.root / "Mob/0000001.img"
        unseen = self.root / "Mob/0000002.img"
        write_img(path, {"fly": self.frames, "info": {"undead": 0}})
        write_img(unseen, {"info": {"undead": 0}})
        write_img(other / "Mob/0000001.img", {"move": self.frames, "info": {"undead": 1}})
        with subprocess.Popen([self.executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:

            def read(root, mid=1):
                process.stdin.write(f"{root}\n{mid}\n")
                process.stdin.flush()
                return json.loads(process.stdout.readline())

            self.assertEqual(read(self.root), {"can_fly": True, "undead": False})
            write_img(path, {"jump": self.frames})
            write_img(unseen, {"info": {"undead": 1}})
            self.assertEqual(read(self.root), {"can_fly": True, "undead": False})
            self.assertEqual(read(self.root, 2), {"undead": True})
            self.assertEqual(read(other), {"can_fly": False, "undead": True})
            self.assertEqual(read(""), {})
            process.stdin.close()
            self.assertEqual(process.wait(timeout=10), 0)
