"""有效 HP/MP 上限的原生采集合同；内存夹具不代表实机验收。"""

from pathlib import Path
import subprocess
import tempfile
import unittest


class EffectiveHpContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.bridge = (Path(__file__).resolve().parents[2] / "beidou-ijl15/ezorsia/AgentBridge.cpp").read_text(
            encoding="utf-8"
        )

    def test_capture_overrides_base_maxima_with_authenticated_basic_stat(self) -> None:
        capture = self.bridge.split("MapleControl::State CaptureState", 1)[1].split(
            "bool NativeShopLifecycleInputIdle", 1
        )[0]
        base_hp = "state.character.values[field] = value;"
        effective_hp = "SecureInteger(context + 0x20BC + 0x60, effectiveMaxHp)"
        effective_mp = "SecureInteger(context + 0x20BC + 0x6C, effectiveMaxMp)"
        self.assertIn(effective_hp, capture)
        self.assertIn(effective_mp, capture)
        self.assertIn("state.character.values[7] = effectiveMaxHp;", capture)
        self.assertIn("state.character.values[9] = effectiveMaxMp;", capture)
        self.assertLess(capture.index(base_hp), capture.index(effective_hp))
        failure = capture.split(effective_hp, 1)[1].split("} else {", 1)[0]
        self.assertIn("state.characterKnown = false;", failure)

    def test_production_secure_integer_decoder_rejects_bad_checksum(self) -> None:
        function = "bool SecureInteger" + self.bridge.split("bool SecureInteger", 1)[1].split("\n}\n\n", 1)[0] + "\n}"
        with tempfile.TemporaryDirectory(prefix="effective-hp-contract-") as temporary:
            root = Path(temporary)
            source = root / "effective-hp-contract.cpp"
            executable = root / "effective-hp-contract"
            source.write_text(
                """
#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>

std::array<std::uint32_t, 3> words{};
bool readable = true;

template <typename T> bool ReadAt(std::uintptr_t, T& value) {
    if (!readable || sizeof(value) != sizeof(words)) return false;
    std::memcpy(&value, words.data(), sizeof(value));
    return true;
}
"""
                + function
                + """

void Encode(std::uint32_t value) {
    const std::uint32_t encrypted = 0x12345678;
    const std::uint32_t rotated = (encrypted << 5) | (encrypted >> 27);
    const std::uint32_t key = value ^ rotated;
    const std::uint32_t mixed = key ^ 0xBAADF00D;
    words = {key, encrypted, encrypted + ((mixed >> 5) | (mixed << 27))};
}

int main() {
    std::uint32_t value = 0;
    Encode(1550);
    assert(SecureInteger(0x211C, value));
    assert(value == 1550);
    words[2] ^= 1;
    assert(!SecureInteger(0x211C, value));
    readable = false;
    assert(!SecureInteger(0x211C, value));
}
""",
                encoding="utf-8",
            )
            subprocess.run(
                ["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(executable)],
                check=True,
            )
            subprocess.run([str(executable)], check=True, timeout=10)

    def test_native_character_helpers_reuse_the_effective_snapshot(self) -> None:
        current = self.bridge.split("AgentBridge::CharacterStats AgentBridge::CurrentCharacterStats()", 1)[1]
        self.assertIn("stats.maxHp = character.values[7];", current)
        self.assertIn("stats.maxMp = character.values[9];", current)


if __name__ == "__main__":
    unittest.main()
