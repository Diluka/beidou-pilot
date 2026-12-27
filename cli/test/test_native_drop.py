"""Exercise the GUI stack guards with synthetic IMG data, not game assets."""

from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from .img_fixture import write_img


class NativeDropTests(unittest.TestCase):
    def test_stack_identity_restrictions_and_pending_receipt(self):
        with TemporaryDirectory() as directory:
            work = Path(directory)
            etc = {"04001008": {"info": {"pquest": 1, "price": 1}}}
            for index, flag in enumerate(("cash", "tradeBlock", "accountSharable", "quest")):
                etc[f"0400200{index}"] = {"info": {flag: 1}}
            etc["04002004"] = {"info": {"tradeBlock": "unknown"}}
            etc["04002005"] = {"not_info": 1}
            write_img(work / "Item/Etc/0400.img", etc)
            write_img(work / "Item/Consume/0200.img", {"02000002": {"info": {"cash": 0, "price": 1}}})
            executable = work / "native-drop"
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Ishared/lua-runtime",
                    "-Ibeidou-ijl15/ezorsia",
                    "beidou-ijl15/tests/native_drop.cpp",
                    "beidou-ijl15/ezorsia/NativeSkillData.cpp",
                    "shared/lua-runtime/Observation.cpp",
                    "shared/img/ImgResources.cpp",
                    "shared/img/ImgKeys.cpp",
                    "-o",
                    str(executable),
                ],
                cwd=Path(__file__).resolve().parents[2],
                check=True,
                timeout=90,
            )
            subprocess.run([str(executable), directory], cwd=work, check=True, timeout=10)
