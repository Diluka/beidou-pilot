"""Test the GUI observation provider with small original-format Mob IMG fixtures."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from .img_fixture import Canvas, write_img


class GuiMobFlight(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = TemporaryDirectory(prefix="gui-mob-flight-")
        cls.addClassCleanup(build.cleanup)
        cls.executable = Path(build.name) / "mob-flight"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-Ishared/lua-runtime",
                "-Ibeidou-ijl15/ezorsia",
                "cli/test/gui_mob_flight_contract.cpp",
                "beidou-ijl15/ezorsia/NativeMobFlight.cpp",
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

    def test_template_cache_is_scoped_to_the_current_root(self):
        other = self.root / "other"
        path = self.root / "Mob/0000001.img"
        write_img(path, {"fly": self.frames})
        write_img(other / "Mob/0000001.img", {"move": self.frames})
        with subprocess.Popen([self.executable], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:

            def read(root):
                process.stdin.write(f"{root}\n1\n")
                process.stdin.flush()
                return json.loads(process.stdout.readline())

            self.assertEqual(read(self.root), {"can_fly": True})
            write_img(path, {"jump": self.frames})
            self.assertEqual(read(self.root), {"can_fly": True})
            self.assertEqual(read(other), {"can_fly": False})
            self.assertEqual(read(""), {})
            process.stdin.close()
            self.assertEqual(process.wait(timeout=10), 0)
