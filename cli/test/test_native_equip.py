"""Compile the V17 equipment contracts and guard the native no-GUI route."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeEquipTests(unittest.TestCase):
    def test_equipment_layout_reference_and_checksum_contract(self) -> None:
        source = ROOT / "beidou-ijl15/tests/native_equipment.cpp"
        with tempfile.TemporaryDirectory() as temporary:
            executable = pathlib.Path(temporary) / "native-equipment"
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

    def test_runtime_equip_uses_one_shot_native_route(self) -> None:
        runtime = (ROOT / "shared/lua-runtime/TickRuntime.cpp").read_text()
        bridge = (ROOT / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text()
        dispatch = bridge[bridge.index("intent.kind == MapleControl::ActionKind::Equip") :]
        self.assertIn('{"equip", Equip}', runtime)
        self.assertIn("tickInput.TakeDispatch(now)", dispatch)
        native_call = "reinterpret_cast<NativeMoveItem>(0x00A0900A)"
        self.assertEqual(1, dispatch.count(native_call))
        self.assertIn("reinterpret_cast<int(__stdcall*)(int)>(0x004F5697)", dispatch)
        self.assertNotIn("click_window", dispatch)
        self.assertNotIn("SendOwnedKey", dispatch.split("intent.kind == MapleControl::ActionKind::Revive", 1)[0])

    def test_inventory_contract_has_instance_stats_and_requirements(self) -> None:
        observation = (ROOT / "beidou-ijl15/ezorsia/ObserveWorld.cpp").read_text()
        for field in (
            "remaining_upgrade_slots",
            "upgrade_count",
            "weapon_attack",
            "magic_attack",
            "weapon_defense",
            "magic_defense",
            "attack_speed",
            "expiration",
            "instance_fingerprint",
            "requirements_known",
        ):
            self.assertIn(f'{{"{field}"', observation)
        self.assertIn("An inventory item changed during instance observation", observation)
        self.assertIn("An equipped item changed during instance observation", observation)


if __name__ == "__main__":
    unittest.main()
