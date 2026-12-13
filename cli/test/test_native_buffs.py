"""Compile the same temporary-stat decoder used by the GUI bridge."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class NativeBuffsContract(unittest.TestCase):
    def test_temporary_stats(self) -> None:
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory(prefix="native-buffs-") as temporary:
            executable = Path(temporary) / "contract"
            subprocess.run(
                [
                    "g++",
                    "-std=c++14",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-pedantic",
                    f"-I{root / 'beidou-ijl15/ezorsia'}",
                    str(root / "cli/test/native_buffs_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)
