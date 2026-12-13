// SPDX-License-Identifier: AGPL-3.0-or-later
#include "Contract.h"
#include "NativeWeaponAttackProfile.h"

#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

namespace {
using namespace BeiDouBridge::NativeWeaponAttackProfile;

struct Memory {
    struct Segment {
        std::uintptr_t address;
        std::vector<unsigned char> bytes;
    };

    std::vector<Segment> segments;

    template <class T> void Put(std::uintptr_t address, const T& value) {
        Segment segment{address, std::vector<unsigned char>(sizeof(value))};
        std::memcpy(segment.bytes.data(), &value, sizeof(value));
        segments.push_back(std::move(segment));
    }

    void PutFamily(std::uintptr_t wrapper, std::uintptr_t characters, const std::string& family) {
        Put(wrapper, static_cast<std::uint32_t>(characters));
        Put(characters - 4, static_cast<std::uint32_t>(family.size() * 2));
        Segment segment{characters, std::vector<unsigned char>(family.size() * 2)};
        for (std::size_t index = 0; index < family.size(); ++index) {
            segment.bytes[index * 2] = static_cast<unsigned char>(family[index]);
            segment.bytes[index * 2 + 1] = 0;
        }
        segments.push_back(std::move(segment));
    }

    template <class T> bool Read(std::uintptr_t address, T& output) const {
        for (auto it = segments.rbegin(); it != segments.rend(); ++it)
            if (address >= it->address && address - it->address <= it->bytes.size()
                && sizeof(output) <= it->bytes.size() - (address - it->address)) {
                std::memcpy(&output, it->bytes.data() + (address - it->address), sizeof(output));
                return true;
            }
        return false;
    }
};

constexpr std::uintptr_t user = 0x00100000, wrapper = 0x00200000, characters = 0x00300000;

void InstallFingerprints(Memory& memory) {
    memory.Put(kMoveActionFingerprint, std::array<unsigned char, 9>{{0x8B, 0x83, 0x70, 0x05, 0, 0, 0x83, 0xE0, 0xFE}});
    memory.Put(kActionSetFingerprint,
               std::array<unsigned char, 13>{{0x81, 0x7D, 0x14, 0x49, 0x68, 0x40, 0, 0x8B, 0xBB, 0xF8, 4, 0, 0}});
    memory.Put(kWeaponFingerprint, std::array<unsigned char, 6>{{0x8B, 0x83, 0xEC, 4, 0, 0}});
    memory.Put(kFamilyFingerprint,
               std::array<unsigned char, 35>{{0x8D, 0x83, 8,    5,    0,    0,    0x8B, 0xCC, 0x89, 0xA5, 0x44, 0xFF,
                                              0xFF, 0xFF, 0x50, 0xE8, 0x7C, 0x41, 0xAB, 0xFF, 0xFF, 0x75, 0x0C, 0x8D,
                                              0x45, 0xC8, 0xFF, 0x75, 8,    0x50, 0xE8, 0x91, 0x5E, 0xFE, 0xFF}});
}

Memory Fixture(std::uint32_t weapon, std::uint32_t actionSet, const std::string& family, std::uint32_t moveAction) {
    Memory memory;
    InstallFingerprints(memory);
    memory.Put(kLocalUserGlobal, static_cast<std::uint32_t>(user));
    memory.Put(user, std::array<std::uint32_t, 2>{{0x00B3D20C, 0x00B3D1E8}});
    memory.Put(user + 0x4EC, weapon);
    memory.Put(user + 0x4F8, actionSet);
    memory.Put(user + 0x508, static_cast<std::uint32_t>(wrapper));
    memory.PutFamily(wrapper, characters, family);
    memory.Put(user + 0x570, moveAction);
    return memory;
}

Result Capture(const Memory& memory) {
    return BeiDouBridge::NativeWeaponAttackProfile::Capture(
        user, [&](std::uintptr_t address, auto& output) { return memory.Read(address, output); });
}
}

int main() {
    for (const auto& expected : std::array<Result, 4>{{
             {true, Reason::None, 1322005, "mace", 1, 2},
             {true, Reason::None, 1452051, "bow", 3, 4},
             {true, Reason::None, 1462003, "crossBow", 4, 8},
             {true, Reason::None, 1472061, "swordOL", 7, 6},
         }}) {
        const auto actual = Capture(
            Fixture(expected.weaponId, expected.actionSet, expected.family, expected.moveAction | std::uint32_t{1}));
        assert(actual.known && actual.reason == Reason::None && actual.weaponId == expected.weaponId
               && actual.family == expected.family && actual.actionSet == expected.actionSet
               && actual.moveAction == expected.moveAction);
    }

    unsigned crossbows = 0;
    for (std::uint32_t id = 1460000; id < 1470000; ++id)
        if (VerifiedTuple(id, 4, "crossBow")) ++crossbows;
    assert(crossbows == 64 && VerifiedTuple(1462075, 4, "crossBow"));
    assert(!VerifiedTuple(1462020, 4, "crossBow") && !VerifiedTuple(1462003, 3, "bow"));
    assert(!VerifiedTuple(1462003, 3, "crossBow") && !VerifiedTuple(1462003, 4, "crossbow"));
    assert(Capture(Fixture(1462003, 4, "crossBowX", 3)).reason == Reason::FieldUnavailable);

    auto memory = Fixture(1452051, 1, "bow", 3);
    auto result = Capture(memory);
    assert(!result.known && result.reason == Reason::UnsupportedTuple);
    memory = Fixture(1452051, 3, "mace", 3);
    result = Capture(memory);
    assert(!result.known && result.reason == Reason::UnsupportedTuple);
    memory = Fixture(1452052, 3, "bow", 3);
    result = Capture(memory);
    assert(!result.known && result.reason == Reason::UnsupportedTuple);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(kActionSetFingerprint, std::array<unsigned char, 13>{});
    result = Capture(memory);
    assert(!result.known && result.reason == Reason::FingerprintMismatch);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(kLocalUserGlobal, static_cast<std::uint32_t>(user + 4));
    result = Capture(memory);
    assert(!result.known && result.reason == Reason::UserMismatch);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(characters - 4, static_cast<std::uint32_t>(3));
    result = Capture(memory);
    assert(!result.known && result.reason == Reason::FieldUnavailable);

    MapleControl::AttackProfile profile;
    auto character = MapleControl::Value::Object();
    profile.AddTo(character);
    assert(character.Dump() == "{}");
    profile.known = true;
    profile.weaponId = 1472061;
    profile.family = "swordOL";
    profile.actionSet = 7;
    profile.moveAction = 2;
    profile.AddTo(character);
    assert(character.Dump()
           == "{\"attack_profile\":{\"weapon_id\":1472061,\"family\":\"swordOL\",\"action_set\":7,\"move_action\":2}}");
}
