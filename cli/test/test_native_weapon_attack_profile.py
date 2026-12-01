"""Compile the strict V17 native weapon attack-profile contract."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeWeaponAttackProfileTests(unittest.TestCase):
    def test_verified_weapon_profile_contract(self) -> None:
        source = ROOT / "cli/test/native_weapon_attack_profile_contract.cpp"
        with tempfile.TemporaryDirectory() as temporary:
            executable = pathlib.Path(temporary) / "native-weapon-attack-profile"
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(ROOT / "beidou-ijl15/ezorsia"),
                    "-I",
                    str(ROOT / "shared/lua-runtime"),
                    str(source),
                    str(ROOT / "shared/lua-runtime/Observation.cpp"),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            subprocess.run([str(executable)], check=True)

    def test_runtime_and_published_state_use_the_same_profile_document(self) -> None:
        runtime = (ROOT / "shared/lua-runtime/TickRuntime.cpp").read_text(encoding="utf-8")
        bridge = (ROOT / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text(encoding="utf-8")
        self.assertIn("observed.character.attackProfile.AddTo(value);", runtime)
        self.assertIn("state.character.attackProfile.AddTo(character);", bridge)
        self.assertIn("NativeWeaponAttackProfile::Capture", bridge)


if __name__ == "__main__":
    unittest.main()
