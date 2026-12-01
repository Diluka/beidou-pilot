// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>

namespace BeiDouBridge {
namespace NativeHuntTrajectory {

// BeiDou.exe V17 SHA256
// 1198fa57ca5a7c489bae43ec13c69681d9cabe0f96762f3dc0357facf2e7d4df.
//
// The only executable path exposed here is the ordinary magic-bullet path.
// It invokes the original read-only CMob::GetBodyRect(false) and
// CPhysicalSpace2D::GetCrossFoothold routines. They only write outputs and
// temporary query structures, dispatch no attack, and consume no combat RNG.
// Both calls must nevertheless run on the game thread because their inputs are
// live animation and physical-space state.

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
    InvalidGeometry,
    NativeCallFailed,
    NativeReturnInvalid,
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

// Physical evidence (not an exposed evaluator): 0x95403D..0x954064 calls
// 0xA457D0 with start `(local user x, y-28)`, the selected endpoint produced by
// 0x664603, and the local user's foothold SN. That endpoint depends on the
// branch-specific world-space RECT built/transformed by 0x953DC6..0x95402A.
// Until that RECT has a proven capture contract, physical trajectory remains
// unknown rather than accepting public attack_rect or a guessed range RECT.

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
