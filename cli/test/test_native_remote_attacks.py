"""Offline decoder and bounded capture contracts, separate from the actual GUI path."""

from pathlib import Path
import subprocess
import tempfile
import unittest


class NativeRemoteAttacksContract(unittest.TestCase):
    def test_wire_layouts_and_retained_window(self) -> None:
        root = Path(__file__).resolve().parents[2]
        with tempfile.TemporaryDirectory(prefix="native-remote-attacks-") as temporary:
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
                    str(root / "cli/test/native_remote_attacks_contract.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)
