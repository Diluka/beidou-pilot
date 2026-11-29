// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeEquipment.h"
#include "NativeEquipAction.h"

#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <vector>

namespace {
void SecureByte(std::vector<unsigned char>& object, std::size_t offset, std::uint8_t value, unsigned char seed) {
    object[offset] = seed;
    object[offset + 1] = seed ^ value;
    const auto checksum =
        static_cast<std::uint32_t>(object[offset + 1])
        + BeiDouBridge::NativeEquipment::RotateRight5(static_cast<std::uint32_t>(object[offset]) ^ 0xBAADF00D);
    std::memcpy(object.data() + offset + 2, &checksum, sizeof(checksum));
}

void SecureWord(std::vector<unsigned char>& object, std::size_t offset, std::int16_t value, unsigned char first,
                unsigned char second) {
    std::uint16_t raw = static_cast<std::uint16_t>(value);
    object[offset] = first;
    object[offset + 1] = second;
    object[offset + 2] = first ^ static_cast<unsigned char>(raw);
    object[offset + 3] = second ^ static_cast<unsigned char>(raw >> 8);
    std::uint32_t checksum = 0xBAADF00D;
    for (std::size_t index = 0; index < 2; ++index)
        checksum = static_cast<std::uint32_t>(object[offset + index + 2])
                   + BeiDouBridge::NativeEquipment::RotateRight5(static_cast<std::uint32_t>(object[offset + index])
                                                                 ^ checksum);
    std::memcpy(object.data() + offset + 4, &checksum, sizeof(checksum));
}
}

int main() {
    constexpr std::uintptr_t base = 0x1000;
    std::vector<unsigned char> object(0xB0);
    const std::uint64_t serial = 0;
    const std::uint64_t expiration = 123456789;
    std::memcpy(object.data() + 0x18, &serial, sizeof(serial));
    std::memcpy(object.data() + 0x20, &expiration, sizeof(expiration));
    SecureByte(object, 0x28, 7, 0x31);
    SecureByte(object, 0x2E, 3, 0x42);
    const std::array<std::int16_t, 15> values{{11, 12, 13, 14, 150, 160, 17, 18, 19, 20, 21, 22, 23, -4, 25}};
    for (std::size_t index = 0; index < values.size(); ++index)
        SecureWord(object, 0x34 + index * 8, values[index], static_cast<unsigned char>(0x20 + index),
                   static_cast<unsigned char>(0x60 + index));

    BeiDouBridge::NativeEquipment::Instance item;
    const auto read = [&](std::uintptr_t address, void* output, std::size_t size) {
        if (address < base || address - base > object.size() || size > object.size() - (address - base)) return false;
        std::memcpy(output, object.data() + (address - base), size);
        return true;
    };
    assert(BeiDouBridge::NativeEquipment::Capture(base, 1302000, read, item));
    assert(item.Ordinary());
    assert(item.remainingUpgradeSlots == 7 && item.upgradeCount == 3);
    assert(item.strength == 11 && item.dexterity == 12 && item.intelligence == 13 && item.luck == 14);
    assert(item.maxHp == 150 && item.maxMp == 160);
    assert(item.weaponAttack == 17 && item.magicAttack == 18);
    assert(item.weaponDefense == 19 && item.magicDefense == 20);
    assert(item.accuracy == 21 && item.avoidability == 22 && item.hands == 23 && item.speed == -4 && item.jump == 25);
    const auto fingerprint = BeiDouBridge::NativeEquipment::Fingerprint(item);
    assert(fingerprint.size() == 32);
    auto changed = item;
    ++changed.weaponAttack;
    assert(BeiDouBridge::NativeEquipment::Fingerprint(changed) != fingerprint);
    assert(BeiDouBridge::NativeEquipment::Fingerprint(item) == fingerprint);
    auto corrupted = object;
    corrupted[0x38] ^= 1;
    const auto corruptRead = [&](std::uintptr_t address, void* output, std::size_t size) {
        if (address < base || address - base > corrupted.size() || size > corrupted.size() - (address - base))
            return false;
        std::memcpy(output, corrupted.data() + (address - base), size);
        return true;
    };
    assert(!BeiDouBridge::NativeEquipment::Capture(base, 1302000, corruptRead, item));

    BeiDouBridge::NativeEquipAction::Reference reference{"instance", "run", 7, 9, 1, 4, fingerprint, base};
    const auto encoded = BeiDouBridge::NativeEquipAction::MakeReference(reference);
    BeiDouBridge::NativeEquipAction::Reference parsed;
    assert(BeiDouBridge::NativeEquipAction::ParseReference(encoded, parsed));
    assert(parsed.instance == reference.instance && parsed.run == reference.run && parsed.character == 7
           && parsed.scene == 9 && parsed.inventoryType == 1 && parsed.slot == 4 && parsed.fingerprint == fingerprint
           && parsed.object == base);
    assert(!BeiDouBridge::NativeEquipAction::ParseReference(encoded + "|extra", parsed));
}
