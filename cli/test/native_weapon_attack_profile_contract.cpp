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

// Check the whole prefix against the gaps in V17 Character/Weapon, including IDs outside the item span.
void CheckWeapons(std::uint32_t prefix, std::uint32_t actionSet, const std::string& family, std::uint32_t last,
                  const std::vector<std::uint32_t>& gaps) {
    auto nextGap = gaps.begin();
    for (std::uint32_t suffix = 0; suffix < 10000; ++suffix) {
        const auto id = prefix * 10000 + suffix;
        const bool gap = nextGap != gaps.end() && suffix == *nextGap;
        if (gap) ++nextGap;
        assert(VerifiedTuple(id, actionSet, family) == (suffix >= 2000 && suffix <= last && !gap));
        assert(!VerifiedTuple(id, actionSet + 1, family));
        assert(!VerifiedTuple(id, actionSet, "mace"));
    }
    assert(nextGap == gaps.end());
}
}

int main() {
    for (const auto& expected : std::array<Result, 10>{{
             {true, Reason::None, 1322005, "mace", 1, 2},
             {true, Reason::None, 1332007, "swordOS", 1, 4},
             {true, Reason::None, 1402002, "swordTL", 5, 2},
             {true, Reason::None, 1432000, "spear", 2, 2},
             {true, Reason::None, 1452000, "bow", 3, 4},
             {true, Reason::None, 1452051, "bow", 3, 4},
             {true, Reason::None, 1462003, "crossBow", 4, 8},
             {true, Reason::None, 1472000, "swordOL", 7, 6},
             {true, Reason::None, 1472061, "swordOL", 7, 6},
             {true, Reason::None, 1492000, "gun", 9, 4},
         }}) {
        const auto actual = Capture(
            Fixture(expected.weaponId, expected.actionSet, expected.family, expected.moveAction | std::uint32_t{1}));
        assert(actual.known && actual.reason == Reason::None && actual.weaponId == expected.weaponId
               && actual.family == expected.family && actual.actionSet == expected.actionSet
               && actual.moveAction == expected.moveAction);
    }

    CheckWeapons(133, 1, "swordOS", 2099,
                 {2000, 2001, 2002, 2003, 2004, 2009, 2023, 2028, 2031, 2034, 2037, 2039, 2042, 2044, 2047,
                  2048, 2050, 2052, 2053, 2058, 2062, 2064, 2065, 2067, 2068, 2069, 2070, 2071, 2072, 2074,
                  2076, 2077, 2078, 2079, 2080, 2082, 2083, 2085, 2089, 2090, 2091, 2092, 2096, 2097, 2098});
    assert(!VerifiedTuple(1332007, 1, "swordOL") && !VerifiedTuple(1332000, 1, "swordOL"));
    CheckWeapons(140, 5, "swordTL", 2068, {2000, 2001, 2006, 2007, 2008, 2009, 2010, 2013, 2014, 2038,
                                           2052, 2054, 2055, 2060, 2062, 2063, 2064, 2065, 2066, 2067});
    CheckWeapons(143, 2, "spear", 2061, {2036, 2037, 2051, 2052, 2053, 2060});
    CheckWeapons(145, 3, "bow", 2085, {2024, 2043, 2047, 2049, 2050, 2052, 2053, 2054, 2055, 2056, 2058,
                                       2061, 2063, 2064, 2065, 2072, 2074, 2075, 2076, 2080, 2081, 2082});
    CheckWeapons(147, 7, "swordOL", 2100, {2050, 2057, 2063, 2070, 2076, 2078, 2079, 2080, 2081, 2082,
                                           2085, 2087, 2088, 2090, 2091, 2092, 2096, 2097, 2098, 2099});
    CheckWeapons(149, 9, "gun", 2048, {2024, 2027, 2028, 2029, 2031, 2033, 2034, 2039, 2040, 2041, 2045, 2046, 2047});
    assert(!VerifiedTuple(1402002, 2, "spear") && !VerifiedTuple(1432000, 5, "swordTL"));
    assert(!VerifiedTuple(1452000, 7, "swordOL") && !VerifiedTuple(1472000, 3, "bow"));
    assert(!VerifiedTuple(1322006, 1, "mace"));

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
