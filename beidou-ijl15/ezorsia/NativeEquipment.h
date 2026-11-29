// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <array>
#include <cstdint>
#include <cstring>
#include <iomanip>
#include <sstream>
#include <string>

namespace BeiDouBridge {
namespace NativeEquipment {

constexpr std::uint32_t Vtable = 0x00AF310C;

struct Instance {
    std::uint32_t itemId = 0;
    std::uint64_t serial = 0;
    std::uint64_t expiration = 0;
    std::uint8_t remainingUpgradeSlots = 0;
    std::uint8_t upgradeCount = 0;
    std::int16_t strength = 0;
    std::int16_t dexterity = 0;
    std::int16_t intelligence = 0;
    std::int16_t luck = 0;
    std::int16_t maxHp = 0;
    std::int16_t maxMp = 0;
    std::int16_t weaponAttack = 0;
    std::int16_t magicAttack = 0;
    std::int16_t weaponDefense = 0;
    std::int16_t magicDefense = 0;
    std::int16_t accuracy = 0;
    std::int16_t avoidability = 0;
    std::int16_t hands = 0;
    std::int16_t speed = 0;
    std::int16_t jump = 0;

    bool Ordinary() const { return serial == 0; }
};

inline std::uint32_t RotateRight5(std::uint32_t value) {
    return (value >> 5) | (value << 27);
}

inline bool DecodeByte(const std::array<unsigned char, 6>& encoded, std::uint8_t& value) {
    std::uint32_t expected = 0;
    std::memcpy(&expected, encoded.data() + 2, sizeof(expected));
    const auto checksum =
        static_cast<std::uint32_t>(encoded[1]) + RotateRight5(static_cast<std::uint32_t>(encoded[0]) ^ 0xBAADF00D);
    if (checksum != expected) return false;
    value = encoded[0] ^ encoded[1];
    return true;
}

inline bool DecodeWord(const std::array<unsigned char, 8>& encoded, std::int16_t& value) {
    std::uint32_t checksum = 0xBAADF00D;
    std::array<unsigned char, 2> plain{};
    for (std::size_t index = 0; index < plain.size(); ++index) {
        plain[index] = encoded[index] ^ encoded[index + 2];
        checksum = static_cast<std::uint32_t>(encoded[index + 2])
                   + RotateRight5(static_cast<std::uint32_t>(encoded[index]) ^ checksum);
    }
    std::uint32_t expected = 0;
    std::memcpy(&expected, encoded.data() + 4, sizeof(expected));
    if (checksum != expected) return false;
    std::uint16_t raw = 0;
    std::memcpy(&raw, plain.data(), sizeof(raw));
    value = static_cast<std::int16_t>(raw);
    return true;
}

template <class ReadBytes>
bool Capture(std::uintptr_t item, std::uint32_t itemId, const ReadBytes& read, Instance& output) {
    if (item == 0 || itemId == 0) return false;
    Instance captured;
    captured.itemId = itemId;
    if (!read(item + 0x18, &captured.serial, sizeof(captured.serial))
        || !read(item + 0x20, &captured.expiration, sizeof(captured.expiration)))
        return false;
    std::array<unsigned char, 6> secureByte{};
    if (!read(item + 0x28, secureByte.data(), secureByte.size())
        || !DecodeByte(secureByte, captured.remainingUpgradeSlots)
        || !read(item + 0x2E, secureByte.data(), secureByte.size()) || !DecodeByte(secureByte, captured.upgradeCount))
        return false;
    std::int16_t* fields[]{&captured.strength,     &captured.dexterity,   &captured.intelligence,
                           &captured.luck,         &captured.maxHp,       &captured.maxMp,
                           &captured.weaponAttack, &captured.magicAttack, &captured.weaponDefense,
                           &captured.magicDefense, &captured.accuracy,    &captured.avoidability,
                           &captured.hands,        &captured.speed,       &captured.jump};
    std::array<unsigned char, 8> secureWord{};
    std::uintptr_t address = item + 0x34;
    for (auto* field : fields) {
        if (!read(address, secureWord.data(), secureWord.size()) || !DecodeWord(secureWord, *field)) return false;
        address += 8;
    }
    output = captured;
    return true;
}

inline std::string Fingerprint(const Instance& item) {
    std::uint64_t first = 1469598103934665603ULL;
    std::uint64_t second = 1099511628211ULL;
    const auto mix = [&](const void* data, std::size_t size) {
        const auto* bytes = static_cast<const unsigned char*>(data);
        for (std::size_t index = 0; index < size; ++index) {
            first = (first ^ bytes[index]) * 1099511628211ULL;
            second = (second ^ bytes[index]) * 0x100000001B3ULL + 0x9E3779B97F4A7C15ULL;
        }
    };
    mix(&item.itemId, sizeof(item.itemId));
    mix(&item.serial, sizeof(item.serial));
    mix(&item.expiration, sizeof(item.expiration));
    mix(&item.remainingUpgradeSlots, sizeof(item.remainingUpgradeSlots));
    mix(&item.upgradeCount, sizeof(item.upgradeCount));
    const std::int16_t fields[]{item.strength,      item.dexterity,    item.intelligence, item.luck,
                                item.maxHp,         item.maxMp,        item.weaponAttack, item.magicAttack,
                                item.weaponDefense, item.magicDefense, item.accuracy,     item.avoidability,
                                item.hands,         item.speed,        item.jump};
    mix(fields, sizeof(fields));
    std::ostringstream value;
    value << std::hex << std::setfill('0') << std::setw(16) << first << std::setw(16) << second;
    return value.str();
}

}
}
