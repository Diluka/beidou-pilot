// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeWeaponAttackProfile.h"

#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <iostream>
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

Result Capture(const Memory& memory, const std::string& root) {
    return BeiDouBridge::NativeWeaponAttackProfile::Capture(
        user, [&](std::uintptr_t address, auto& output) { return memory.Read(address, output); }, root);
}
}

int main(int argc, char** argv) {
    assert(argc >= 2);
    const std::string root = argv[1];
    if (argc == 3 && std::string(argv[2]) == "retry") {
        using NativeObservation::WeaponAttackProfile;
        const auto start = std::chrono::steady_clock::now();
        const auto first = WeaponAttackProfile(root, 1442007, start);
        assert(first.known && first.actionsPending && !first.actions);
        std::cout << first.Document().Dump() << '\n';
        const auto directory = std::filesystem::path(root) / "Character/Afterimage";
        std::filesystem::copy_file(directory / "restored.img", directory / "poleArm.img");
        for (const auto elapsed : {4999, 5000, 5001}) {
            const auto current = WeaponAttackProfile(root, 1442007, start + std::chrono::milliseconds(elapsed));
            std::cout << current.Document().Dump() << '\n';
        }
        return 0;
    }
    for (int index = 2; index < argc; ++index) {
        const auto profile = NativeObservation::WeaponAttackProfile(root, std::stoul(argv[index]));
        std::cout << (profile.known ? profile.Document().Dump() : "null") << '\n';
    }
    if (argc > 2) return 0;

    using MapleControl::Value;
    using NativeObservation::StaticEquipmentRequirements;
    const auto equipped = StaticEquipmentRequirements(root, 1442007);
    assert(equipped.known && equipped.level == 20 && equipped.job == 1 && equipped.strength == 0);
    assert(equipped.attackSpeedKnown && equipped.attackSpeed == 7);
    auto equipment = Value::Object();
    equipped.AddWeaponTo(equipment, Value::Array({-1}));
    assert(equipment.Dump() == "{}");
    const auto cap = StaticEquipmentRequirements(root, 1002000);
    assert(cap.known && cap.dexterity == 10 && cap.luck == 5 && !cap.attackSpeedKnown && !cap.actionSet);
    assert(!StaticEquipmentRequirements(root, 1002001).known);
    for (const auto id : {1472063, 1452053}) {
        const auto invalid = StaticEquipmentRequirements(root, id);
        assert(invalid.known);
        invalid.AddWeaponTo(equipment, Value::Array({-11}));
        assert(equipment.Dump() == "{}");
    }
    equipped.AddWeaponTo(equipment, Value::Array({-11}));
    assert(equipment.Dump() == "{\"action_set\":2,\"after_image\":\"poleArm\"}");

    auto memory = Fixture(1442007, 2, "poleArm", 3);
    auto result = Capture(memory, root);
    assert(result.profile.known && result.reason == Reason::None && result.profile.weaponId == 1442007
           && result.profile.family == "poleArm" && result.profile.actionSet == 2 && result.profile.moveAction == 2);
    auto output = MapleControl::Value::Object();
    result.profile.AddTo(output);
    std::cout << output.Dump() << '\n';
    const auto moved = Capture(Fixture(1442007, 2, "poleArm", 4), root);
    assert(moved.profile.moveAction == 4 && moved.profile.actions == result.profile.actions);
    const auto swapped = Capture(Fixture(1442009, 2, "poleArm", 5), root);
    assert(swapped.profile.known && swapped.profile.weaponId == 1442009 && swapped.profile.actions
           && swapped.profile.actions == result.profile.actions);
    assert(Capture(Fixture(1442007, 1, "poleArm", 3), root).reason == Reason::UnsupportedTuple);
    assert(Capture(Fixture(1442007, 2, "spear", 3), root).reason == Reason::UnsupportedTuple);
    assert(Capture(Fixture(1442008, 2, "poleArm", 3), root).reason == Reason::UnsupportedTuple);
    assert(Capture(Fixture(1462003, 4, "crossBowX", 3), root).reason == Reason::FieldUnavailable);
    assert(!Capture(memory, "").profile.known);
    assert(!Capture(memory, root + "/other").profile.known);
    const auto reloaded = Capture(memory, root);
    assert(reloaded.profile.known && reloaded.profile.actions && reloaded.profile.actions != result.profile.actions);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(kActionSetFingerprint, std::array<unsigned char, 13>{});
    result = Capture(memory, root);
    assert(!result.profile.known && result.reason == Reason::FingerprintMismatch);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(kLocalUserGlobal, static_cast<std::uint32_t>(user + 4));
    result = Capture(memory, root);
    assert(!result.profile.known && result.reason == Reason::UserMismatch);

    memory = Fixture(1322005, 1, "mace", 2);
    memory.Put(characters - 4, static_cast<std::uint32_t>(3));
    result = Capture(memory, root);
    assert(!result.profile.known && result.reason == Reason::FieldUnavailable);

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
