// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "../../shared/lua-runtime/Contract.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>

namespace BeiDouBridge {
namespace NativeHuntTrajectory {

// BeiDou.exe V17 SHA256
// 1198fa57ca5a7c489bae43ec13c69681d9cabe0f96762f3dc0357facf2e7d4df.
//
// The executable paths exposed here are the ordinary magic-bullet ray and the
// validated physical-projectile ray. They invoke the original read-only
// CMob::GetBodyRect(false) and CPhysicalSpace2D::GetCrossFoothold routines.
// Those calls only write outputs and temporary query structures, dispatch no
// attack, and consume no combat RNG. Both must nevertheless run on the game
// thread because their inputs are live animation and physical-space state.

constexpr std::uintptr_t kPhysicalSpaceGlobal = 0x00BEBFA0;
constexpr std::uintptr_t kLocalUserGlobal = 0x00BEBF98;
constexpr std::uintptr_t kMobPoolGlobal = 0x00BEBFA4;
constexpr std::uintptr_t kTrajectoryAddress = 0x00A457D0;
constexpr std::uintptr_t kCurrentMobRectAddress = 0x00664559;

struct Point {
    std::int32_t x = 0;
    std::int32_t y = 0;

    bool operator==(const Point& other) const { return x == other.x && y == other.y; }

    bool operator!=(const Point& other) const { return !(*this == other); }
};

// Win32 RECT semantics: right and bottom are exclusive.
struct Rect {
    std::int32_t left = 0;
    std::int32_t top = 0;
    std::int32_t right = 0;
    std::int32_t bottom = 0;
};

static_assert(sizeof(Point) == 8, "V17 POINT ABI mismatch");
static_assert(sizeof(Rect) == 16, "V17 RECT ABI mismatch");

enum class Direction { Unknown, Left, Right };
enum class Status { Unknown, Clear, Blocked };
enum class Reason {
    None,
    ExecutableMismatch,
    WrongThread,
    FingerprintMismatch,
    SceneUnavailable,
    UserMismatch,
    TargetMismatch,
    AlternateMagicOrigin,
    CurrentRectUnavailable,
    UnsupportedPhysicalProfile,
    InvalidFarDistance,
    InvalidGeometry,
    NativeCallFailed,
    NativeReturnInvalid,
    RayDisagreement,
    SnapshotChanged,
};

struct Context {
    // The caller owns the full executable SHA-256 check. Local byte
    // fingerprints additionally bind the exact V17 derivation and ABI.
    bool executableMatched = false;
    bool gameThread = false;
};

struct Result {
    Status status = Status::Unknown;
    Reason reason = Reason::None;
    Point start{};
    Point requestedEnd{};
    Point resolvedEnd{};
    std::int32_t footholdSn = 0;
    bool requestedEndKnown = false;
    bool endpointKnown = false;
};

struct PhysicalRayResult {
    Status status = Status::Unknown;
    std::int32_t nearDistance = 0;
    Rect selection{};
    Point requestedEnd{};
    Point resolvedEnd{};
    bool requestedEndKnown = false;
    bool endpointKnown = false;
};

constexpr unsigned kMaxPhysicalRays = 3;

struct PhysicalResult {
    Status status = Status::Unknown;
    Reason reason = Reason::None;
    Point start{};
    std::int32_t footholdSn = 0;
    std::array<PhysicalRayResult, kMaxPhysicalRays> rays{};
    std::uint32_t rayCount = 0;
};

inline bool Valid(const Rect& value) {
    return value.left < value.right && value.top < value.bottom;
}

template <class Read> bool MagicFingerprints(const Read& read) {
    const std::array<unsigned char, 16> trajectory{
        {0xB8, 0x88, 0xE9, 0xAE, 0x00, 0xE8, 0xBE, 0xB3, 0x01, 0x00, 0x83, 0xEC, 0x4C, 0x8B, 0x45, 0x10}};
    const std::array<unsigned char, 42> origin{{
        0x8B, 0x06, 0x8B, 0xCE, 0xFF, 0x50, 0x10, 0x8B, 0x00, 0x89, 0x45, 0xB8, 0x8B, 0x06,
        0x8B, 0xCE, 0xFF, 0x50, 0x10, 0x8B, 0x70, 0x04, 0x8B, 0x87, 0x30, 0x1F, 0x00, 0x00,
        0x83, 0xEE, 0x1C, 0x85, 0xC0, 0x89, 0x75, 0xBC, 0x74, 0x24, 0x8D, 0x48, 0x04, 0x8B,
    }};
    // 0x955E54 creates the same horizontal RECT copied at 0x955EA4 into
    // 0x664603. This binds the endpoint to the full [near,far] row, not a
    // guessed target foot point or an individual search band.
    const std::array<unsigned char, 45> selection{{
        0x8D, 0x56, 0x01, 0x52, 0x51, 0x56, 0x50, 0x8D, 0x45, 0xA8, 0x50, 0xFF, 0x15, 0x0C, 0x04,
        0xBF, 0x00, 0x8B, 0x0D, 0xA4, 0xBF, 0xBE, 0x00, 0x6A, 0x01, 0x6A, 0x04, 0x56, 0xFF, 0x75,
        0x94, 0x53, 0xFF, 0x75, 0xB8, 0xE8, 0x71, 0x2B, 0xD2, 0xFF, 0x85, 0xC0, 0x89, 0x45, 0xF0,
    }};
    const std::array<unsigned char, 43> aimCall{{
        0x8B, 0x4D, 0xF0, 0x83, 0xEC, 0x10, 0x8B, 0xFC, 0x8D, 0x75, 0xA8, 0xA5, 0xA5, 0xA5, 0x8D,
        0x85, 0x60, 0xFF, 0xFF, 0xFF, 0x50, 0xA5, 0xE8, 0x44, 0xE7, 0xD0, 0xFF, 0x83, 0x7D, 0xF0,
        0x00, 0x8B, 0x08, 0x89, 0x4D, 0x94, 0x8B, 0x40, 0x04, 0x89, 0x45, 0x98, 0x0F,
    }};
    const std::array<unsigned char, 40> caller{{
        0x8B, 0x45, 0xE4, 0x8B, 0x35, 0xA0, 0xBF, 0xBE, 0x00, 0x8D, 0x48, 0x04, 0x8B, 0x01,
        0xFF, 0x50, 0x18, 0x50, 0x8D, 0x45, 0x98, 0x50, 0x8D, 0x45, 0x94, 0x50, 0xFF, 0x75,
        0xBC, 0x8B, 0xCE, 0xFF, 0x75, 0xB8, 0xE8, 0x5A, 0xF6, 0x0E, 0x00, 0x85,
    }};
    const std::array<unsigned char, 16> currentRect{
        {0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x14, 0x53, 0x56, 0x8B, 0xD9, 0x8D, 0xB3, 0x0C, 0x04, 0x00, 0x00}};
    // Includes push 0 and the call to 0x664559, binding the current-frame FALSE
    // rectangle. Public attack_rect uses TRUE and a two-position union.
    const std::array<unsigned char, 36> aimPoint{{
        0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x20, 0x56, 0x57, 0x33, 0xFF, 0x57, 0x8D, 0x45, 0xF0, 0x50, 0x33, 0xF6, 0xE8,
        0x40, 0xFF, 0xFF, 0xFF, 0x85, 0xC0, 0x75, 0x0A, 0x8B, 0x45, 0x08, 0x89, 0x30, 0x89, 0x78, 0x04, 0xEB, 0x6C,
    }};
    std::array<unsigned char, 16> actual16{};
    std::array<unsigned char, 36> actual36{};
    std::array<unsigned char, 40> actual40{};
    std::array<unsigned char, 42> actual42{};
    std::array<unsigned char, 43> actual43{};
    std::array<unsigned char, 45> actual45{};
    return read(kTrajectoryAddress, actual16) && actual16 == trajectory && read(0x00955CAD, actual42)
           && actual42 == origin && read(0x00955E54, actual45) && actual45 == selection && read(0x00955EA4, actual43)
           && actual43 == aimCall && read(0x0095614F, actual40) && actual40 == caller
           && read(kCurrentMobRectAddress, actual16) && actual16 == currentRect && read(0x00664603, actual36)
           && actual36 == aimPoint;
}

template <class Read> bool PhysicalFingerprints(const Read& read) {
    const std::array<unsigned char, 16> trajectory{
        {0xB8, 0x88, 0xE9, 0xAE, 0x00, 0xE8, 0xBE, 0xB3, 0x01, 0x00, 0x83, 0xEC, 0x4C, 0x8B, 0x45, 0x10}};
    // 0x953D8A obtains the local user's current x/y and subtracts 28 from y.
    // Unlike the magic path it never follows the alternate +0x1F30 origin.
    const std::array<unsigned char, 25> origin{{
        0x8B, 0x07, 0x8B, 0xCF, 0xFF, 0x50, 0x10, 0x8B, 0x00, 0x89, 0x45, 0xC8, 0x8B,
        0x07, 0x8B, 0xCF, 0xFF, 0x50, 0x10, 0x8B, 0x70, 0x04, 0x83, 0xEE, 0x1C,
    }};
    // 0x953DC6 binds the direction-bit comparison consumed by 0x953DCD;
    // 0x953DCA..0x953E1C mirrors near/far, orders both X endpoints, and makes
    // the one-pixel-high horizontal RECT at y-28.
    const std::array<unsigned char, 92> selection{{
        0x83, 0x7D, 0xC4, 0x00, 0x8B, 0x4D, 0x10, 0x74, 0x02, 0xF7, 0xD9, 0x83, 0x7D, 0xC4, 0x00, 0x8D, 0x14, 0x01,
        0x8B, 0x8D, 0x38, 0xFF, 0xFF, 0xFF, 0x89, 0x95, 0x00, 0xFF, 0xFF, 0xFF, 0x74, 0x02,
        0xF7, 0xD9, 0x03, 0xC1, 0x3B, 0xD0, 0x89, 0x45, 0x9C, 0x89, 0x75, 0xA0, 0x89, 0x95,
        0x40, 0xFF, 0xFF, 0xFF, 0x7C, 0x06, 0x89, 0x85, 0x40, 0xFF, 0xFF, 0xFF, 0x3B, 0xC2,
        0x89, 0xB5, 0x44, 0xFF, 0xFF, 0xFF, 0x89, 0x95, 0x48, 0xFF, 0xFF, 0xFF, 0x7C, 0x06,
        0x89, 0x85, 0x48, 0xFF, 0xFF, 0xFF, 0xFF, 0x75, 0xF0, 0x8D, 0x46, 0x01, 0x89, 0x85,
        0x4C, 0xFF, 0xFF, 0xFF,
    }};
    // Copies that exact RECT into 0x664603; the target is the selected mob.
    const std::array<unsigned char, 26> aimCall{{
        0x83, 0xEC, 0x10, 0x8B, 0xFC, 0x8D, 0xB5, 0x40, 0xFF, 0xFF, 0xFF, 0xA5, 0xA5,
        0xA5, 0x8D, 0x45, 0xAC, 0x50, 0xA5, 0xE8, 0xD4, 0x05, 0xD1, 0xFF, 0x8B, 0x08,
    }};
    // 0x95403D..0x954064 passes `(x,y-28)`, the endpoint, and the local
    // user's foothold SN to the same directed trajectory routine as magic.
    const std::array<unsigned char, 41> caller{{
        0xA1, 0xA0, 0xBF, 0xBE, 0x00, 0x8D, 0x7B, 0x04, 0x89, 0x45, 0xEC, 0x8B, 0x07,
        0x8B, 0xCF, 0xFF, 0x50, 0x18, 0x8B, 0x4D, 0xEC, 0x50, 0x8D, 0x45, 0xA0, 0x50,
        0x8D, 0x45, 0x9C, 0x50, 0x56, 0xFF, 0x75, 0xC8, 0xE8, 0x6C, 0x17, 0x0F, 0x00, 0x85, 0xC0,
    }};
    const std::array<unsigned char, 16> currentRect{
        {0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x14, 0x53, 0x56, 0x8B, 0xD9, 0x8D, 0xB3, 0x0C, 0x04, 0x00, 0x00}};
    const std::array<unsigned char, 36> aimPoint{{
        0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x20, 0x56, 0x57, 0x33, 0xFF, 0x57, 0x8D, 0x45, 0xF0, 0x50, 0x33, 0xF6, 0xE8,
        0x40, 0xFF, 0xFF, 0xFF, 0x85, 0xC0, 0x75, 0x0A, 0x8B, 0x45, 0x08, 0x89, 0x30, 0x89, 0x78, 0x04, 0xEB, 0x6C,
    }};
    std::array<unsigned char, 16> actual16{};
    std::array<unsigned char, 25> actual25{};
    std::array<unsigned char, 26> actual26{};
    std::array<unsigned char, 36> actual36{};
    std::array<unsigned char, 41> actual41{};
    std::array<unsigned char, 92> actual92{};
    return read(kTrajectoryAddress, actual16) && actual16 == trajectory && read(0x00953D8A, actual25)
           && actual25 == origin && read(0x00953DC6, actual92) && actual92 == selection
           && read(0x00954017, actual26) && actual26 == aimCall && read(0x0095403D, actual41)
           && actual41 == caller && read(kCurrentMobRectAddress, actual16) && actual16 == currentRect
           && read(0x00664603, actual36) && actual36 == aimPoint;
}

template <class Read> bool LocalUser(const Read& read, std::uintptr_t user) {
    std::uint32_t current = 0;
    std::array<std::uint32_t, 2> tables{};
    return user != 0 && read(kLocalUserGlobal, current) && current == user && read(user, tables)
           && tables == std::array<std::uint32_t, 2>{{0x00B3D20C, 0x00B3D1E8}};
}

// `membershipPosition` is the MobPool list position captured for `target` by
// the same complete game-thread snapshot. Rechecking its object slot avoids a
// second pool traversal while rejecting a stale/reused target pointer.
template <class Read> bool CurrentMob(const Read& read, std::uintptr_t target, std::uintptr_t membershipPosition) {
    std::uint32_t pool = 0, poolTable = 0, object = 0;
    std::array<std::uint32_t, 3> tables{};
    return target != 0 && membershipPosition >= 12 && read(target, tables)
           && tables == std::array<std::uint32_t, 3>{{0x00AF8270, 0x00AF824C, 0x00AF8248}} && read(kMobPoolGlobal, pool)
           && pool != 0 && read(pool, poolTable) && poolTable == 0x00AF8378 && read(membershipPosition + 4, object)
           && object == target;
}

template <class Read>
bool UserShotOriginAndFoothold(const Read& read, std::uintptr_t user, Point& origin, std::int32_t& footholdSn) {
    std::uint32_t alternate = 0, com = 0, vectorTable = 0, comTable = 0;
    std::array<std::int32_t, 2> position{};
    if (!LocalUser(read, user) || !read(user + 0x1F30, alternate) || alternate != 0 || !read(user + 0x116C, position)
        || !read(user + 0x11A4, com) || com <= 0xC)
        return false;
    const auto vector = static_cast<std::uintptr_t>(com - 0xC);
    return read(vector, vectorTable) && vectorTable == 0x00B3EAA8 && read(com, comTable) && comTable == 0x00B3E9F8
           && read(vector + 0x134, footholdSn) && position[1] >= (std::numeric_limits<std::int32_t>::min)() + 28
           && ((origin = {position[0], static_cast<std::int32_t>(position[1] - 28)}), true);
}

// The ordinary physical projectile branch uses the same current position and
// foothold fields but never reads the alternate magic-origin pointer.
template <class Read>
bool UserPhysicalOriginAndFoothold(const Read& read, std::uintptr_t user, Point& origin, std::int32_t& footholdSn) {
    std::uint32_t com = 0, vectorTable = 0, comTable = 0;
    std::array<std::int32_t, 2> position{};
    if (!LocalUser(read, user) || !read(user + 0x116C, position) || !read(user + 0x11A4, com) || com <= 0xC)
        return false;
    const auto vector = static_cast<std::uintptr_t>(com - 0xC);
    return read(vector, vectorTable) && vectorTable == 0x00B3EAA8 && read(com, comTable) && comTable == 0x00B3E9F8
           && read(vector + 0x134, footholdSn) && position[1] >= (std::numeric_limits<std::int32_t>::min)() + 28
           && ((origin = {position[0], static_cast<std::int32_t>(position[1] - 28)}), true);
}

// Reconstruct 0x664603 from an exact GetBodyRect(false) result.
inline bool AimPoint(Rect selection, const Rect& currentTarget, Point& output) {
    if (!Valid(selection) || !Valid(currentTarget)) return false;
    if (selection.left >= currentTarget.right)
        selection.left = currentTarget.right - 1;
    else if (selection.right <= currentTarget.left)
        selection.right = currentTarget.left + 1;
    if (selection.top >= currentTarget.bottom)
        selection.top = currentTarget.bottom - 1;
    else if (selection.bottom <= currentTarget.top)
        selection.bottom = currentTarget.top + 1;
    const Rect intersection{
        (std::max)(selection.left, currentTarget.left), (std::max)(selection.top, currentTarget.top),
        (std::min)(selection.right, currentTarget.right), (std::min)(selection.bottom, currentTarget.bottom)};
    if (!Valid(intersection)) return false;
    output.x = static_cast<std::int32_t>((static_cast<std::int64_t>(intersection.left) + intersection.right) / 2);
    output.y = static_cast<std::int32_t>((static_cast<std::int64_t>(intersection.top) + intersection.bottom) / 2);
    return true;
}

inline bool MagicSelection(const Point& origin, Direction direction, Rect& output) {
    if (direction == Direction::Unknown || origin.x < (std::numeric_limits<std::int32_t>::min)() + 300
        || origin.x > (std::numeric_limits<std::int32_t>::max)() - 300
        || origin.y == (std::numeric_limits<std::int32_t>::max)())
        return false;
    output = direction == Direction::Left ? Rect{origin.x - 300, origin.y, origin.x - 50, origin.y + 1}
                                          : Rect{origin.x + 50, origin.y, origin.x + 300, origin.y + 1};
    return true;
}

inline bool MagicBulletSkill(std::uint32_t skillId, std::int32_t farDistance) {
    return (skillId == 2001004 || skillId == 2301005) && farDistance == 0;
}

// Only the resource-verified live profile may select a calibrated ray family.
inline bool ArrowSkill(const MapleControl::AttackProfile& profile, std::uint32_t skillId) {
    if (!profile.known) return false;
    const bool bow = profile.weaponId / 10000 == 145 && profile.actionSet == 3 && profile.family == "bow";
    if (skillId == 3111006) return bow;
    const bool crossbow = profile.weaponId / 10000 == 146 && profile.actionSet == 4 && profile.family == "crossBow";
    return (skillId == 0 || skillId == 3001004 || skillId == 3001005) && (bow || crossbow);
}

inline bool ClawSkill(const MapleControl::AttackProfile& profile, std::uint32_t skillId) {
    return profile.known && profile.weaponId / 10000 == 147 && profile.weaponId != 1472063 && profile.actionSet == 7
           && profile.family == "swordOL" && (skillId == 0 || skillId == 4001344);
}

inline bool GunSkill(const MapleControl::AttackProfile& profile, std::uint32_t skillId) {
    return profile.known && profile.weaponId / 10000 == 149 && profile.actionSet == 9 && profile.family == "gun"
           && (skillId == 0 || skillId == 5001003);
}

// For an already verified ground attack profile, 0x950921 starts at
// 65 and replaces it with the action-RECT result when available. Every verified
// bow/crossbow action yields 30; its pre-RECT exits retain 65. Every verified claw action
// and pre-RECT exit yields 65. Gun group 9 uses swingT1 (63) or swingT2 (61).
inline bool PhysicalNearCandidates(const MapleControl::AttackProfile& profile, std::uint32_t skillId,
                                   std::array<std::int32_t, kMaxPhysicalRays>& output, std::uint32_t& count) {
    if (ArrowSkill(profile, skillId)) {
        output = {{30, 65}};
        count = 2;
        return true;
    }
    if (ClawSkill(profile, skillId)) {
        output = {{65, 0}};
        count = 1;
        return true;
    }
    if (GunSkill(profile, skillId)) {
        output = {{61, 63, 65}};
        count = 3;
        return true;
    }
    output = {};
    count = 0;
    return false;
}

// Bow/crossbow and claw use passive levels 0..8. Double Fire instead uses
// its own level's range (215..350 in ten pairs of levels), unlike a plain gun shot.
inline bool ValidPhysicalFarDistance(const MapleControl::AttackProfile& profile, std::uint32_t skillId,
                                     std::int32_t farDistance) {
    if (ArrowSkill(profile, skillId)) return farDistance >= 300 && farDistance <= 420 && (farDistance - 300) % 15 == 0;
    if (ClawSkill(profile, skillId)) return farDistance >= 200 && farDistance <= 400 && (farDistance - 200) % 25 == 0;
    if (GunSkill(profile, skillId)) {
        if (skillId == 0) return farDistance == 200;
        return farDistance >= 215 && farDistance <= 350 && (farDistance - 215) % 15 == 0;
    }
    return false;
}

inline bool PhysicalSelection(const Point& origin, Direction direction, std::int32_t nearDistance,
                              std::int32_t farDistance, Rect& output) {
    if (direction == Direction::Unknown || nearDistance <= 0 || farDistance <= nearDistance
        || origin.y == (std::numeric_limits<std::int32_t>::max)())
        return false;
    const std::int64_t sign = direction == Direction::Left ? -1 : 1;
    const std::int64_t nearX = static_cast<std::int64_t>(origin.x) + sign * nearDistance;
    const std::int64_t farX = static_cast<std::int64_t>(origin.x) + sign * farDistance;
    const std::int64_t left = (std::min)(nearX, farX);
    const std::int64_t right = (std::max)(nearX, farX);
    if (left < (std::numeric_limits<std::int32_t>::min)()
        || right > (std::numeric_limits<std::int32_t>::max)())
        return false;
    output = {static_cast<std::int32_t>(left), origin.y, static_cast<std::int32_t>(right), origin.y + 1};
    return true;
}

template <class Read> bool PhysicalSpace(const Read& read, std::uintptr_t& space) {
    std::uint32_t value = 0, table = 0;
    return read(kPhysicalSpaceGlobal, value) && value != 0 && read(value, table) && table == 0x00B4036C
           && ((space = value), true);
}

template <class Read, class CurrentRect, class Invoke>
Result EvaluateMagicBullet(const Context& context, std::uintptr_t user, std::uintptr_t target,
                           std::uintptr_t membershipPosition, Direction direction, const Read& read,
                           const CurrentRect& currentRect, const Invoke& invoke) {
    Result result;
    if (!context.executableMatched) {
        result.reason = Reason::ExecutableMismatch;
        return result;
    }
    if (!context.gameThread) {
        result.reason = Reason::WrongThread;
        return result;
    }
    if (!MagicFingerprints(read)) {
        result.reason = Reason::FingerprintMismatch;
        return result;
    }
    std::uintptr_t space = 0;
    if (!PhysicalSpace(read, space)) {
        result.reason = Reason::SceneUnavailable;
        return result;
    }
    if (!LocalUser(read, user)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    if (!CurrentMob(read, target, membershipPosition)) {
        result.reason = Reason::TargetMismatch;
        return result;
    }
    std::uint32_t alternate = 0;
    if (!read(user + 0x1F30, alternate)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    if (alternate != 0) {
        result.reason = Reason::AlternateMagicOrigin;
        return result;
    }
    if (!UserShotOriginAndFoothold(read, user, result.start, result.footholdSn)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    Rect selection{}, targetRect{};
    if (!MagicSelection(result.start, direction, selection)) {
        result.reason = Reason::InvalidGeometry;
        return result;
    }
    if (!currentRect(target, targetRect) || !Valid(targetRect)) {
        result.reason = Reason::CurrentRectUnavailable;
        return result;
    }
    if (!AimPoint(selection, targetRect, result.requestedEnd)) {
        result.reason = Reason::InvalidGeometry;
        return result;
    }
    result.requestedEndKnown = true;
    result.resolvedEnd = result.requestedEnd;
    std::int32_t nativeReturn = -1;
    if (!invoke(space, result.start.x, result.start.y, result.resolvedEnd.x, result.resolvedEnd.y, result.footholdSn,
                nativeReturn)) {
        result.resolvedEnd = {};
        result.reason = Reason::NativeCallFailed;
        return result;
    }
    std::uintptr_t currentSpace = 0;
    if (!PhysicalSpace(read, currentSpace) || currentSpace != space || !LocalUser(read, user)
        || !CurrentMob(read, target, membershipPosition)) {
        result.resolvedEnd = {};
        result.reason = Reason::SnapshotChanged;
        return result;
    }
    if (nativeReturn == 1)
        result.status = Status::Clear;
    else if (nativeReturn == 0)
        result.status = Status::Blocked;
    else {
        result.resolvedEnd = {};
        result.reason = Reason::NativeReturnInvalid;
        return result;
    }
    result.endpointKnown = true;
    return result;
}

// The caller must already have verified the exact equipment attack profile and
// ground contact. This function deliberately does not decide whether
// the original client would switch to a melee action or choose this target.
// It only evaluates every statically possible directed physical ray for the
// validated skill/equipment/range tuple. Callers must gate solely on the top-
// level status; per-ray fields remain diagnostic when that status is Unknown.
template <class Read, class CurrentRect, class Invoke>
PhysicalResult EvaluatePhysicalProjectile(const Context& context, std::uintptr_t user, std::uintptr_t target,
                                          std::uintptr_t membershipPosition, const MapleControl::AttackProfile& profile,
                                          std::uint32_t skillId, std::int32_t farDistance, Direction direction,
                                          const Read& read, const CurrentRect& currentRect, const Invoke& invoke) {
    PhysicalResult result;
    if (!context.executableMatched) {
        result.reason = Reason::ExecutableMismatch;
        return result;
    }
    if (!context.gameThread) {
        result.reason = Reason::WrongThread;
        return result;
    }
    if (!PhysicalFingerprints(read)) {
        result.reason = Reason::FingerprintMismatch;
        return result;
    }
    std::array<std::int32_t, kMaxPhysicalRays> nearDistances{};
    if (!PhysicalNearCandidates(profile, skillId, nearDistances, result.rayCount)) {
        result.reason = Reason::UnsupportedPhysicalProfile;
        return result;
    }
    if (!ValidPhysicalFarDistance(profile, skillId, farDistance)) {
        result.rayCount = 0;
        result.reason = Reason::InvalidFarDistance;
        return result;
    }
    std::uintptr_t space = 0;
    if (!PhysicalSpace(read, space)) {
        result.reason = Reason::SceneUnavailable;
        return result;
    }
    if (!LocalUser(read, user)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    if (!CurrentMob(read, target, membershipPosition)) {
        result.reason = Reason::TargetMismatch;
        return result;
    }
    if (!UserPhysicalOriginAndFoothold(read, user, result.start, result.footholdSn)) {
        result.reason = Reason::UserMismatch;
        return result;
    }
    Rect targetRect{};
    if (!currentRect(target, targetRect) || !Valid(targetRect)) {
        result.reason = Reason::CurrentRectUnavailable;
        return result;
    }
    for (std::uint32_t index = 0; index < result.rayCount; ++index) {
        auto& ray = result.rays[index];
        ray.nearDistance = nearDistances[index];
        if (!PhysicalSelection(result.start, direction, ray.nearDistance, farDistance, ray.selection)
            || !AimPoint(ray.selection, targetRect, ray.requestedEnd)) {
            result.reason = Reason::InvalidGeometry;
            return result;
        }
        ray.requestedEndKnown = true;
        ray.resolvedEnd = ray.requestedEnd;
    }
    for (std::uint32_t index = 0; index < result.rayCount; ++index) {
        auto& ray = result.rays[index];
        std::int32_t nativeReturn = -1;
        if (!invoke(space, result.start.x, result.start.y, ray.resolvedEnd.x, ray.resolvedEnd.y, result.footholdSn,
                    nativeReturn)) {
            ray.resolvedEnd = {};
            result.reason = Reason::NativeCallFailed;
            return result;
        }
        std::uintptr_t currentSpace = 0;
        if (!PhysicalSpace(read, currentSpace) || currentSpace != space || !LocalUser(read, user)
            || !CurrentMob(read, target, membershipPosition)) {
            ray.resolvedEnd = {};
            result.reason = Reason::SnapshotChanged;
            return result;
        }
        if (nativeReturn == 1)
            ray.status = Status::Clear;
        else if (nativeReturn == 0)
            ray.status = Status::Blocked;
        else {
            ray.resolvedEnd = {};
            result.reason = Reason::NativeReturnInvalid;
            return result;
        }
        ray.endpointKnown = true;
    }
    result.status = result.rays[0].status;
    for (std::uint32_t index = 1; index < result.rayCount; ++index)
        if (result.rays[index].status != result.status) {
            result.status = Status::Unknown;
            result.reason = Reason::RayDisagreement;
            return result;
        }
    return result;
}

#if defined(_MSC_VER) && defined(_M_IX86)
inline bool ReadCurrentMobRect(std::uintptr_t target, Rect& output) {
    __try {
        using Function = int(__thiscall*)(void*, Rect*, int);
        return reinterpret_cast<Function>(kCurrentMobRectAddress)(reinterpret_cast<void*>(target), &output, 0) == 1;
    } __except (1) {
        return false;
    }
}

inline bool InvokeOriginal(std::uintptr_t space, std::int32_t startX, std::int32_t startY, std::int32_t& endX,
                           std::int32_t& endY, std::int32_t footholdSn, std::int32_t& nativeReturn) {
    __try {
        using Function = int(__thiscall*)(void*, int, int, int*, int*, int);
        nativeReturn = reinterpret_cast<Function>(kTrajectoryAddress)(reinterpret_cast<void*>(space), startX, startY,
                                                                      &endX, &endY, footholdSn);
        return true;
    } __except (1) {
        return false;
    }
}
#endif

}
}
