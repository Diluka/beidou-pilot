"""Compile the V17 read-only hunt trajectory contract."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeHuntTrajectoryTests(unittest.TestCase):
    def test_magic_trajectory_contract(self) -> None:
        source = ROOT / "cli/test/native_hunt_trajectory_contract.cpp"
        with tempfile.TemporaryDirectory() as temporary:
            executable = pathlib.Path(temporary) / "native-hunt-trajectory"
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(ROOT / "beidou-ijl15/ezorsia"),
                    str(source),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True)


if __name__ == "__main__":
    unittest.main()
