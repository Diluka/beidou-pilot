"""Compile the V17 equipment contracts and guard the native no-GUI route."""

import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class NativeEquipTests(unittest.TestCase):
    def test_inventory_only_publishes_capacity_for_complete_stable_tabs(self) -> None:
        project = ROOT / "beidou-ijl15/ezorsia"
        with tempfile.TemporaryDirectory() as temporary:
            world = pathlib.Path(temporary) / "ObserveWorld.cpp"
            world.write_text((project / world.name).read_text().replace('#include "stdafx.h"', ""))
            executable = world.with_name("native-inventory")
            subprocess.run(
                [
                    "g++",
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-D__cdecl=",
                    "-ffunction-sections",
                    "-fdata-sections",
                    "-Wl,--gc-sections",
                    f"-I{project}",
                    "-Ishared/lua-runtime",
                    str(world),
                    "shared/lua-runtime/Observation.cpp",
                    "cli/test/native_inventory_contract.cpp",
                    "-o",
                    str(executable),
                ],
                cwd=ROOT,
                check=True,
            )
            subprocess.run([str(executable)], check=True)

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
        dispatch = bridge.split("bool DeliverTickTransaction(", 1)[1].split("bool DeliverTickAction(", 1)[0]
        equip = dispatch.split("} else if (kind == ActionKind::Equip) {", 1)[1].split(
            "} else if (kind == ActionKind::Revive)", 1)[0]
        self.assertIn('{"equip", Equip}', runtime)
        native_call = "reinterpret_cast<NativeMoveItem>(0x00A0900A)"
        self.assertEqual(1, bridge.count(native_call))
        validation = equip.index("ValidateNativeEquip(nativeEquipAdmission, context, reason)")
        preflight = equip.index("NativeDropAction::ReadGate(user, ReadAt<std::uint32_t>)")
        gate = equip.index("reinterpret_cast<int(__stdcall*)(int)>(0x004F5697)")
        self.assertLess(equip.index("input.TakeDispatch(now)"), validation)
        self.assertLess(equip.index("user != transactionIdentity.native.user"), preflight)
        self.assertLess(validation, preflight)
        self.assertLess(preflight, gate)
        self.assertEqual(1, equip.count("gate(1)"))
        allowed = equip.index("const bool allowed = open == MapleControl::Fact::True && gate(1) != 0;", gate)
        identity = equip.index("allowed && TickTransactionIdentityMatches()", allowed)
        check = "if (!input.CheckInventoryGate(revision, sequence == frame)) return false;"
        self.assertIn(check, equip[allowed:identity])
        self.assertEqual(1, equip.count("MoveInventoryItem("))
        move = equip.index("MoveInventoryItem(context, 1, nativeEquipAdmission.source.slot")
        self.assertIn('"equip_gate_unavailable"', equip[identity:move])
        self.assertIn('"equip_native_gate_closed"', equip[identity:move])
        dispatched = equip.index("input.result.dispatched = true;")
        self.assertIn(check, equip[identity:dispatched])
        self.assertLess(dispatched, move)
        self.assertNotIn(check, equip[dispatched:])
        self.assertIn('input.result.effect = "rejected";', equip[move:])
        self.assertNotIn("click_window", equip)
        self.assertNotIn("SendOwnedKey", equip)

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
        self.assertIn("requirements.AddWeaponTo(equipment, slots);", observation)


if __name__ == "__main__":
    unittest.main()
