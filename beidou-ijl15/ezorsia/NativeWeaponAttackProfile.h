// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <array>
#include <cstdint>
#include <string>

namespace BeiDouBridge {
namespace NativeWeaponAttackProfile {

// BeiDou.exe V17 SHA256
// 1198fa57ca5a7c489bae43ec13c69681d9cabe0f96762f3dc0357facf2e7d4df.
//
// This is a read-only projection of fields consumed by the original attack
// selector. It does not resolve resources or call any original-client routine.
constexpr std::uintptr_t kLocalUserGlobal = 0x00BEBF98;
constexpr std::uintptr_t kMoveActionFingerprint = 0x00950ADA;
constexpr std::uintptr_t kActionSetFingerprint = 0x00950DC4;
constexpr std::uintptr_t kWeaponFingerprint = 0x0095103A;
constexpr std::uintptr_t kFamilyFingerprint = 0x00951080;

enum class Reason { None, FingerprintMismatch, UserMismatch, FieldUnavailable, UnsupportedTuple };

struct Result {
    bool known = false;
    Reason reason = Reason::None;
    std::uint32_t weaponId = 0;
    std::string family;
    std::uint32_t actionSet = 0;
    std::uint32_t moveAction = 0;
};

template <class Read> bool Fingerprints(const Read& read) {
    const std::array<unsigned char, 9> moveAction{{0x8B, 0x83, 0x70, 0x05, 0x00, 0x00, 0x83, 0xE0, 0xFE}};
    const std::array<unsigned char, 13> actionSet{
        {0x81, 0x7D, 0x14, 0x49, 0x68, 0x40, 0x00, 0x8B, 0xBB, 0xF8, 0x04, 0x00, 0x00}};
    const std::array<unsigned char, 6> weapon{{0x8B, 0x83, 0xEC, 0x04, 0x00, 0x00}};
    const std::array<unsigned char, 35> family{{
        0x8D, 0x83, 0x08, 0x05, 0x00, 0x00, 0x8B, 0xCC, 0x89, 0xA5, 0x44, 0xFF, 0xFF, 0xFF, 0x50, 0xE8, 0x7C, 0x41,
        0xAB, 0xFF, 0xFF, 0x75, 0x0C, 0x8D, 0x45, 0xC8, 0xFF, 0x75, 0x08, 0x50, 0xE8, 0x91, 0x5E, 0xFE, 0xFF,
    }};
    std::array<unsigned char, 6> actual6{};
    std::array<unsigned char, 9> actual9{};
    std::array<unsigned char, 13> actual13{};
    std::array<unsigned char, 35> actual35{};
    return read(kMoveActionFingerprint, actual9) && actual9 == moveAction && read(kActionSetFingerprint, actual13)
           && actual13 == actionSet && read(kWeaponFingerprint, actual6) && actual6 == weapon
           && read(kFamilyFingerprint, actual35) && actual35 == family;
}

template <class Read> bool LocalUser(const Read& read, std::uintptr_t user) {
    std::uint32_t current = 0;
    std::array<std::uint32_t, 2> tables{};
    return user != 0 && read(kLocalUserGlobal, current) && current == user && read(user, tables)
           && tables == std::array<std::uint32_t, 2>{{0x00B3D20C, 0x00B3D1E8}};
}

template <class Read> bool Family(const Read& read, std::uintptr_t user, std::string& output) {
    std::uint32_t wrapper = 0, characters = 0, byteLength = 0;
    if (!read(user + 0x508, wrapper) || wrapper == 0 || !read(wrapper, characters) || characters < 4
        || !read(characters - 4, byteLength) || byteLength == 0 || (byteLength & 1) != 0 || byteLength > 16)
        return false;
    output.clear();
    output.reserve(byteLength / 2);
    for (std::uint32_t offset = 0; offset < byteLength; offset += 2) {
        std::uint16_t character = 0;
        if (!read(characters + offset, character) || character < 'A' || character > 'z'
            || (character > 'Z' && character < 'a'))
            return false;
        output.push_back(static_cast<char>(character));
    }
    return true;
}

// The 64 V17 Character/Weapon entries with attack=4 and afterImage=crossBow.
inline bool VerifiedCrossbow(std::uint32_t id) {
    return (id >= 1462000 && id <= 1462019) || (id >= 1462021 && id <= 1462037)
           || (id >= 1462039 && id <= 1462041) || (id >= 1462043 && id <= 1462056)
           || (id >= 1462059 && id <= 1462063) || id == 1462066 || (id >= 1462069 && id <= 1462071) || id == 1462075;
}

inline bool VerifiedTuple(std::uint32_t weaponId, std::uint32_t actionSet, const std::string& family) {
    return (weaponId == 1322005 && actionSet == 1 && family == "mace")
           || (weaponId == 1452051 && actionSet == 3 && family == "bow")
           || (actionSet == 4 && family == "crossBow" && VerifiedCrossbow(weaponId))
           || (weaponId == 1472061 && actionSet == 7 && family == "swordOL");
}

template <class Read> Result Capture(std::uintptr_t user, const Read& read) {
    Result result;
    if (!Fingerprints(read)) {
        result.reason = Reason::FingerprintMismatch;
        return result;
    }
    if (!LocalUser(read, user)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    std::uint32_t moveAction = 0;
    if (!read(user + 0x4EC, result.weaponId) || !read(user + 0x4F8, result.actionSet) || !read(user + 0x570, moveAction)
        || !Family(read, user, result.family)) {
        result.reason = Reason::FieldUnavailable;
        return result;
    }
    result.moveAction = moveAction & ~std::uint32_t{1};
    if (!VerifiedTuple(result.weaponId, result.actionSet, result.family)) {
        result.reason = Reason::UnsupportedTuple;
        return result;
    }
    result.known = true;
    return result;
}

}
}
