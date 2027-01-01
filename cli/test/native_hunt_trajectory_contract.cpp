// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeHuntTrajectory.h"

#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

namespace {
using namespace BeiDouBridge::NativeHuntTrajectory;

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

constexpr std::uintptr_t user = 0x00100000, target = 0x00200000, space = 0x00300000;
constexpr std::uintptr_t vector = 0x00400000, com = vector + 0xC, pool = 0x00500000, position = 0x00500100;

void InstallFingerprints(Memory& m) {
    m.Put(kTrajectoryAddress, std::array<unsigned char, 16>{{0xB8, 0x88, 0xE9, 0xAE, 0, 0xE8, 0xBE, 0xB3, 1, 0, 0x83,
                                                             0xEC, 0x4C, 0x8B, 0x45, 0x10}});
    m.Put(0x00955CAD, std::array<unsigned char, 42>{{0x8B, 0x06, 0x8B, 0xCE, 0xFF, 0x50, 0x10, 0x8B, 0,    0x89, 0x45,
                                                     0xB8, 0x8B, 0x06, 0x8B, 0xCE, 0xFF, 0x50, 0x10, 0x8B, 0x70, 0x04,
                                                     0x8B, 0x87, 0x30, 0x1F, 0,    0,    0x83, 0xEE, 0x1C, 0x85, 0xC0,
                                                     0x89, 0x75, 0xBC, 0x74, 0x24, 0x8D, 0x48, 0x04, 0x8B}});
    m.Put(0x00955E54, std::array<unsigned char, 45>{
                          {0x8D, 0x56, 1,    0x52, 0x51, 0x56, 0x50, 0x8D, 0x45, 0xA8, 0x50, 0xFF, 0x15, 0x0C, 0x04,
                           0xBF, 0,    0x8B, 0x0D, 0xA4, 0xBF, 0xBE, 0,    0x6A, 1,    0x6A, 4,    0x56, 0xFF, 0x75,
                           0x94, 0x53, 0xFF, 0x75, 0xB8, 0xE8, 0x71, 0x2B, 0xD2, 0xFF, 0x85, 0xC0, 0x89, 0x45, 0xF0}});
    m.Put(0x00955EA4, std::array<unsigned char, 43>{{0x8B, 0x4D, 0xF0, 0x83, 0xEC, 0x10, 0x8B, 0xFC, 0x8D, 0x75, 0xA8,
                                                     0xA5, 0xA5, 0xA5, 0x8D, 0x85, 0x60, 0xFF, 0xFF, 0xFF, 0x50, 0xA5,
                                                     0xE8, 0x44, 0xE7, 0xD0, 0xFF, 0x83, 0x7D, 0xF0, 0,    0x8B, 0x08,
                                                     0x89, 0x4D, 0x94, 0x8B, 0x40, 4,    0x89, 0x45, 0x98, 0x0F}});
    m.Put(0x0095614F, std::array<unsigned char, 40>{{0x8B, 0x45, 0xE4, 0x8B, 0x35, 0xA0, 0xBF, 0xBE, 0,    0x8D,
                                                     0x48, 4,    0x8B, 1,    0xFF, 0x50, 0x18, 0x50, 0x8D, 0x45,
                                                     0x98, 0x50, 0x8D, 0x45, 0x94, 0x50, 0xFF, 0x75, 0xBC, 0x8B,
                                                     0xCE, 0xFF, 0x75, 0xB8, 0xE8, 0x5A, 0xF6, 0x0E, 0,    0x85}});
    m.Put(kCurrentMobRectAddress, std::array<unsigned char, 16>{{0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x14, 0x53, 0x56, 0x8B,
                                                                 0xD9, 0x8D, 0xB3, 0x0C, 4, 0, 0}});
    m.Put(0x00664603,
          std::array<unsigned char, 36>{{0x55, 0x8B, 0xEC, 0x83, 0xEC, 0x20, 0x56, 0x57, 0x33, 0xFF, 0x57, 0x8D,
                                         0x45, 0xF0, 0x50, 0x33, 0xF6, 0xE8, 0x40, 0xFF, 0xFF, 0xFF, 0x85, 0xC0,
                                         0x75, 0x0A, 0x8B, 0x45, 8,    0x89, 0x30, 0x89, 0x78, 4,    0xEB, 0x6C}});
    m.Put(0x00953D8A,
          std::array<unsigned char, 25>{{0x8B, 0x07, 0x8B, 0xCF, 0xFF, 0x50, 0x10, 0x8B, 0x00, 0x89, 0x45, 0xC8, 0x8B,
                                         0x07, 0x8B, 0xCF, 0xFF, 0x50, 0x10, 0x8B, 0x70, 0x04, 0x83, 0xEE, 0x1C}});
    m.Put(0x00953DC6,
          std::array<unsigned char, 92>{{
              0x83, 0x7D, 0xC4, 0x00, 0x8B, 0x4D, 0x10, 0x74, 0x02, 0xF7, 0xD9, 0x83, 0x7D, 0xC4, 0x00, 0x8D,
              0x14, 0x01, 0x8B, 0x8D, 0x38, 0xFF, 0xFF, 0xFF, 0x89, 0x95, 0x00, 0xFF, 0xFF, 0xFF, 0x74, 0x02,
              0xF7, 0xD9, 0x03, 0xC1, 0x3B, 0xD0, 0x89, 0x45, 0x9C, 0x89, 0x75, 0xA0, 0x89, 0x95, 0x40, 0xFF,
              0xFF, 0xFF, 0x7C, 0x06, 0x89, 0x85, 0x40, 0xFF, 0xFF, 0xFF, 0x3B, 0xC2, 0x89, 0xB5, 0x44, 0xFF,
              0xFF, 0xFF, 0x89, 0x95, 0x48, 0xFF, 0xFF, 0xFF, 0x7C, 0x06, 0x89, 0x85, 0x48, 0xFF, 0xFF, 0xFF,
              0xFF, 0x75, 0xF0, 0x8D, 0x46, 0x01, 0x89, 0x85, 0x4C, 0xFF, 0xFF, 0xFF,
          }});
    m.Put(0x00954017, std::array<unsigned char, 26>{{0x83, 0xEC, 0x10, 0x8B, 0xFC, 0x8D, 0xB5, 0x40, 0xFF,
                                                     0xFF, 0xFF, 0xA5, 0xA5, 0xA5, 0x8D, 0x45, 0xAC, 0x50,
                                                     0xA5, 0xE8, 0xD4, 0x05, 0xD1, 0xFF, 0x8B, 0x08}});
    m.Put(0x0095403D, std::array<unsigned char, 41>{{0xA1, 0xA0, 0xBF, 0xBE, 0x00, 0x8D, 0x7B, 0x04, 0x89, 0x45, 0xEC,
                                                     0x8B, 0x07, 0x8B, 0xCF, 0xFF, 0x50, 0x18, 0x8B, 0x4D, 0xEC, 0x50,
                                                     0x8D, 0x45, 0xA0, 0x50, 0x8D, 0x45, 0x9C, 0x50, 0x56, 0xFF, 0x75,
                                                     0xC8, 0xE8, 0x6C, 0x17, 0x0F, 0x00, 0x85, 0xC0}});
}

Memory Fixture(bool includeAlternate = true) {
    Memory m;
    InstallFingerprints(m);
    m.Put(kPhysicalSpaceGlobal, static_cast<std::uint32_t>(space));
    m.Put(space, static_cast<std::uint32_t>(0x00B4036C));
    m.Put(kLocalUserGlobal, static_cast<std::uint32_t>(user));
    m.Put(user, std::array<std::uint32_t, 2>{{0x00B3D20C, 0x00B3D1E8}});
    m.Put(user + 0x116C, std::array<std::int32_t, 2>{{100, 200}});
    m.Put(user + 0x11A4, static_cast<std::uint32_t>(com));
    if (includeAlternate) m.Put(user + 0x1F30, static_cast<std::uint32_t>(0));
    m.Put(vector, static_cast<std::uint32_t>(0x00B3EAA8));
    m.Put(com, static_cast<std::uint32_t>(0x00B3E9F8));
    m.Put(vector + 0x134, static_cast<std::int32_t>(42));
    m.Put(target, std::array<std::uint32_t, 3>{{0x00AF8270, 0x00AF824C, 0x00AF8248}});
    m.Put(kMobPoolGlobal, static_cast<std::uint32_t>(pool));
    m.Put(pool, static_cast<std::uint32_t>(0x00AF8378));
    m.Put(pool + 0x24, std::array<std::uint32_t, 3>{{1, static_cast<std::uint32_t>(position), 0}});
    m.Put(position + 4, static_cast<std::uint32_t>(target));
    m.Put(position - 12, static_cast<std::uint32_t>(0));
    return m;
}
}

int main() {
    using namespace BeiDouBridge::NativeHuntTrajectory;
    Point point{};
    assert(AimPoint({150, 172, 400, 173}, {180, 140, 220, 230}, point));
    assert((point == Point{200, 172}));
    Rect row{};
    assert(MagicBulletSkill(2001004, 0) && MagicBulletSkill(2301005, 0));
    assert(!MagicBulletSkill(2301005, 300) && !MagicBulletSkill(3111006, 0) && !MagicBulletSkill(2301004, 0));
    assert(MagicSelection({100, 172}, Direction::Right, row));
    assert(row.left == 150 && row.right == 400);
    auto memory = Fixture();
    const auto read = [&](std::uintptr_t a, auto& out) { return memory.Read(a, out); };
    int rectCalls = 0, callCount = 0;
    const auto currentRect = [&](std::uintptr_t object, Rect& out) {
        ++rectCalls;
        assert(object == target);
        out = {180, 140, 220, 230};
        return true;
    };
    const auto clear = [&](std::uintptr_t object, std::int32_t sx, std::int32_t sy, std::int32_t& ex, std::int32_t& ey,
                           std::int32_t filter, std::int32_t& ret) {
        ++callCount;
        assert(object == space && sx == 100 && sy == 172 && ex == 200 && ey == 172 && filter == 42);
        ret = 1;
        return true;
    };
    auto result = EvaluateMagicBullet({true, true}, user, target, position, Direction::Right, read, currentRect, clear);
    assert(result.status == Status::Clear && result.requestedEndKnown && result.endpointKnown
           && result.reason == Reason::None);
    assert((result.start == Point{100, 172} && result.requestedEnd == Point{200, 172}
            && result.resolvedEnd == Point{200, 172}));
    assert(rectCalls == 1 && callCount == 1);
    const auto blocked = [](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t& ex, std::int32_t& ey,
                            std::int32_t, std::int32_t& ret) {
        ex = 160;
        ey = 170;
        ret = 0;
        return true;
    };
    result = EvaluateMagicBullet({true, true}, user, target, position, Direction::Right, read, currentRect, blocked);
    assert(result.status == Status::Blocked && result.endpointKnown && result.resolvedEnd.x == 160
           && result.resolvedEnd.y == 170);
    const auto bad = [](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t& ex, std::int32_t&, std::int32_t,
                        std::int32_t& ret) {
        ex = 999;
        ret = 2;
        return true;
    };
    result = EvaluateMagicBullet({true, true}, user, target, position, Direction::Right, read, currentRect, bad);
    assert(result.status == Status::Unknown && result.reason == Reason::NativeReturnInvalid && result.requestedEndKnown
           && !result.endpointKnown);
    assert((result.resolvedEnd == Point{}));
    int forbidden = 0;
    const auto noRect = [&](std::uintptr_t, Rect&) {
        ++forbidden;
        return false;
    };
    const auto noCall = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t&, std::int32_t&, std::int32_t,
                            std::int32_t&) {
        ++forbidden;
        return false;
    };
    result = EvaluateMagicBullet({false, true}, user, target, position, Direction::Right, read, noRect, noCall);
    assert(result.reason == Reason::ExecutableMismatch && forbidden == 0);
    auto stale = Fixture();
    stale.Put(kLocalUserGlobal, static_cast<std::uint32_t>(0xDEAD));
    const auto staleRead = [&](std::uintptr_t a, auto& out) { return stale.Read(a, out); };
    result = EvaluateMagicBullet({true, true}, user, target, position, Direction::Right, staleRead, noRect, noCall);
    assert(result.reason == Reason::UserMismatch && forbidden == 0);
    auto removed = Fixture();
    removed.Put(position + 4, static_cast<std::uint32_t>(0));
    const auto removedRead = [&](std::uintptr_t a, auto& out) { return removed.Read(a, out); };
    result = EvaluateMagicBullet({true, true}, user, target, position, Direction::Right, removedRead, noRect, noCall);
    assert(result.reason == Reason::TargetMismatch && forbidden == 0);

    std::array<std::int32_t, kMaxPhysicalRays> nearDistances{};
    std::uint32_t nearCount = 0;
    for (std::uint32_t id = 1450000; id < 1500000; ++id) {
        using BeiDouBridge::NativeWeaponAttackProfile::VerifiedTuple;
        const bool bow = VerifiedTuple(id, 3, "bow");
        assert(PhysicalNearCandidates(id, 3111006, nearDistances, nearCount) == bow);
        assert(ValidPhysicalFarDistance(id, 3111006, 420) == bow);
        const bool arrow = bow || VerifiedTuple(id, 4, "crossBow");
        for (auto skill : {3001004, 3001005}) {
            assert(PhysicalNearCandidates(id, skill, nearDistances, nearCount) == arrow);
            assert(ValidPhysicalFarDistance(id, skill, 420) == arrow);
        }
        const bool claw = VerifiedTuple(id, 7, "swordOL");
        assert(PhysicalNearCandidates(id, 4001344, nearDistances, nearCount) == claw);
        assert(ValidPhysicalFarDistance(id, 4001344, 400) == claw);
        const bool gun = VerifiedTuple(id, 9, "gun");
        assert(PhysicalNearCandidates(id, 5001003, nearDistances, nearCount) == gun);
        assert(ValidPhysicalFarDistance(id, 5001003, 215) == gun);
        assert(PhysicalNearCandidates(id, 0, nearDistances, nearCount) == (arrow || claw || gun));
        if (arrow) assert(nearCount == 2 && nearDistances[0] == 30 && nearDistances[1] == 65);
        if (claw) assert(nearCount == 1 && nearDistances[0] == 65);
        if (gun) assert(nearCount == 3 && nearDistances[0] == 61 && nearDistances[1] == 63 && nearDistances[2] == 65);
        assert(ValidPhysicalFarDistance(id, 0, 200) == (claw || gun));
        assert(ValidPhysicalFarDistance(id, 0, 420) == arrow);
    }
    assert(PhysicalNearCandidates(1452051, 3001004, nearDistances, nearCount));
    assert(nearCount == 2 && nearDistances[0] == 30 && nearDistances[1] == 65);
    assert(PhysicalNearCandidates(1462003, 3001005, nearDistances, nearCount));
    assert(nearCount == 2 && nearDistances[0] == 30 && nearDistances[1] == 65);
    assert(!PhysicalNearCandidates(1462003, 4001344, nearDistances, nearCount));
    assert(!PhysicalNearCandidates(1462020, 3001004, nearDistances, nearCount));
    assert(PhysicalNearCandidates(1472061, 4001344, nearDistances, nearCount));
    assert(nearCount == 1 && nearDistances[0] == 65);
    assert(PhysicalNearCandidates(1492000, 5001003, nearDistances, nearCount));
    assert(nearCount == 3 && nearDistances[0] == 61 && nearDistances[1] == 63 && nearDistances[2] == 65);
    for (auto far : {215, 230, 245, 260, 275, 290, 305, 320, 335, 350})
        assert(ValidPhysicalFarDistance(1492000, 5001003, far));
    for (auto far : {200, 214, 216, 349, 351, 365}) assert(!ValidPhysicalFarDistance(1492000, 5001003, far));
    assert(!PhysicalNearCandidates(1332007, 0, nearDistances, nearCount) && nearCount == 0);
    assert(!ValidPhysicalFarDistance(1492000, 0, 215) && !ValidPhysicalFarDistance(1492000, 0, 350));
    assert(!ValidPhysicalFarDistance(1452051, 0, 0) && !ValidPhysicalFarDistance(1472063, 0, 200));
    for (std::int32_t level = 0; level <= 8; ++level) {
        assert(ValidPhysicalFarDistance(1452051, 0, 300 + level * 15));
        assert(ValidPhysicalFarDistance(1462003, 0, 300 + level * 15));
        assert(ValidPhysicalFarDistance(1472061, 0, 200 + level * 25));
        assert(ValidPhysicalFarDistance(1452051, 3001005, 300 + level * 15));
        assert(ValidPhysicalFarDistance(1452051, 3111006, 300 + level * 15));
        assert(ValidPhysicalFarDistance(1462003, 3001004, 300 + level * 15));
        assert(ValidPhysicalFarDistance(1472061, 4001344, 200 + level * 25));
    }
    assert(!ValidPhysicalFarDistance(1452051, 3001005, 299));
    assert(!ValidPhysicalFarDistance(1452051, 3001005, 301));
    assert(!ValidPhysicalFarDistance(1452051, 3001005, 435));
    assert(!ValidPhysicalFarDistance(1452051, 3111006, 301));
    assert(!ValidPhysicalFarDistance(1462003, 3001005, 421));
    assert(!ValidPhysicalFarDistance(1472061, 4001344, 199));
    assert(!ValidPhysicalFarDistance(1472061, 4001344, 210));
    assert(!ValidPhysicalFarDistance(1472061, 4001344, 425));
    Rect physicalRow{};
    assert(PhysicalSelection({100, 172}, Direction::Right, 30, 300, physicalRow));
    assert(physicalRow.left == 130 && physicalRow.top == 172 && physicalRow.right == 400 && physicalRow.bottom == 173);
    assert(PhysicalSelection({100, 172}, Direction::Left, 30, 300, physicalRow));
    assert(physicalRow.left == -200 && physicalRow.right == 70);

    // No +0x1F30 segment exists: the physical origin must not consume the
    // alternate magic pointer.
    auto physicalMemory = Fixture(false);
    const auto physicalRead = [&](std::uintptr_t a, auto& out) { return physicalMemory.Read(a, out); };
    int physicalRectCalls = 0, physicalCalls = 0;
    const auto physicalRect = [&](std::uintptr_t object, Rect& out) {
        ++physicalRectCalls;
        assert(object == target);
        out = {135, 140, 155, 230};
        return true;
    };
    const auto allClear = [&](std::uintptr_t object, std::int32_t sx, std::int32_t sy, std::int32_t& ex,
                              std::int32_t& ey, std::int32_t filter, std::int32_t& ret) {
        ++physicalCalls;
        assert(object == space && sx == 100 && sy == 172 && ey == 172 && filter == 42);
        assert((physicalCalls == 1 && ex == 145) || (physicalCalls == 2 && ex == 154));
        ret = 1;
        return true;
    };
    auto physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452000, 3001004, 300,
                                               Direction::Right, physicalRead, physicalRect, allClear);
    assert(physical.status == Status::Clear && physical.reason == Reason::None && physical.rayCount == 2);
    assert((physical.start == Point{100, 172}) && physical.footholdSn == 42);
    assert(physical.rays[0].nearDistance == 30 && physical.rays[0].requestedEnd.x == 145
           && physical.rays[0].endpointKnown && physical.rays[0].status == Status::Clear);
    assert(physical.rays[1].nearDistance == 65 && physical.rays[1].requestedEnd.x == 154
           && physical.rays[1].endpointKnown && physical.rays[1].status == Status::Clear);
    assert(physicalRectCalls == 1 && physicalCalls == 2);

    physicalCalls = 0;
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1462003, 3001005, 420, Direction::Right,
                                          physicalRead, physicalRect, allClear);
    assert(physical.status == Status::Clear && physical.rayCount == 2 && physicalCalls == 2 && physicalRectCalls == 2);

    physicalCalls = 0;
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, 3111006, 420, Direction::Right,
                                          physicalRead, physicalRect, allClear);
    assert(physical.status == Status::Clear && physical.rayCount == 2 && physicalCalls == 2 && physicalRectCalls == 3);

    const auto mixed = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t& ex, std::int32_t&, std::int32_t,
                           std::int32_t& ret) {
        ++physicalCalls;
        if (physicalCalls == 1)
            ret = 1;
        else {
            ex = 150;
            ret = 0;
        }
        return true;
    };
    for (auto skill : {3001005, 3111006}) {
        physicalCalls = 0;
        physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, skill, 420,
                                              Direction::Right, physicalRead, physicalRect, mixed);
        assert(physical.status == Status::Unknown && physical.reason == Reason::RayDisagreement
               && physical.rayCount == 2 && physicalCalls == 2);
        assert(physical.rays[0].nearDistance == 30 && physical.rays[1].nearDistance == 65);
        assert(physical.rays[0].status == Status::Clear && physical.rays[0].endpointKnown);
        assert(physical.rays[1].status == Status::Blocked && physical.rays[1].endpointKnown
               && physical.rays[1].resolvedEnd.x == 150);
    }

    physicalCalls = 0;
    const auto allBlocked = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t& ex, std::int32_t&,
                                std::int32_t, std::int32_t& ret) {
        ++physicalCalls;
        ex -= 5;
        ret = 0;
        return true;
    };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, 3001004, 300, Direction::Right,
                                          physicalRead, physicalRect, allBlocked);
    assert(physical.status == Status::Blocked && physical.reason == Reason::None && physicalCalls == 2
           && physical.rays[0].status == Status::Blocked && physical.rays[1].status == Status::Blocked);

    physicalCalls = 0;
    const auto secondInvalid = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t&, std::int32_t&,
                                   std::int32_t, std::int32_t& ret) {
        ++physicalCalls;
        ret = physicalCalls == 1 ? 1 : 2;
        return true;
    };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, 3001004, 300, Direction::Right,
                                          physicalRead, physicalRect, secondInvalid);
    assert(physical.status == Status::Unknown && physical.reason == Reason::NativeReturnInvalid && physicalCalls == 2
           && physical.rays[0].endpointKnown && !physical.rays[1].endpointKnown);

    physicalCalls = 0;
    const auto clawRect = [](std::uintptr_t, Rect& out) {
        out = {180, 140, 220, 230};
        return true;
    };
    const auto clawClear = [&](std::uintptr_t object, std::int32_t sx, std::int32_t sy, std::int32_t& ex,
                               std::int32_t& ey, std::int32_t filter, std::int32_t& ret) {
        ++physicalCalls;
        assert(object == space && sx == 100 && sy == 172 && ex == 200 && ey == 172 && filter == 42);
        ret = 1;
        return true;
    };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1472000, 4001344, 400, Direction::Right,
                                          physicalRead, clawRect, clawClear);
    assert(physical.status == Status::Clear && physical.reason == Reason::None && physical.rayCount == 1
           && physicalCalls == 1 && physical.rays[0].nearDistance == 65 && physical.rays[0].requestedEnd.x == 200);

    physicalCalls = 0;
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1492000, 5001003, 215, Direction::Right,
                                          physicalRead, clawRect, clawClear);
    assert(physical.status == Status::Clear && physical.rayCount == 3 && physicalCalls == 3);
    assert(physical.rays[0].selection.left == 161 && physical.rays[1].selection.left == 163
           && physical.rays[2].selection.left == 165 && physical.rays[2].selection.right == 315);
    physicalCalls = 0;
    const auto leftRect = [](std::uintptr_t, Rect& out) {
        out = {1, 140, 41, 230};
        return true;
    };
    const auto thirdBlocked = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t& ex, std::int32_t&,
                                  std::int32_t, std::int32_t& ret) {
        assert(ex == 20 - physicalCalls);
        ++physicalCalls;
        ret = ex == 18 ? 0 : 1;
        return true;
    };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1492048, 5001003, 350, Direction::Left,
                                          physicalRead, leftRect, thirdBlocked);
    assert(physical.status == Status::Unknown && physical.reason == Reason::RayDisagreement && physicalCalls == 3);
    assert(physical.rays[2].selection.left == -250 && physical.rays[2].selection.right == 35);

    int physicalForbidden = 0;
    const auto forbiddenRect = [&](std::uintptr_t, Rect&) {
        ++physicalForbidden;
        return false;
    };
    const auto forbiddenCall = [&](std::uintptr_t, std::int32_t, std::int32_t, std::int32_t&, std::int32_t&,
                                   std::int32_t, std::int32_t&) {
        ++physicalForbidden;
        return false;
    };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, 3001004, 301, Direction::Right,
                                          physicalRead, forbiddenRect, forbiddenCall);
    assert(physical.reason == Reason::InvalidFarDistance && physical.rayCount == 0 && physicalForbidden == 0);
    physicalCalls = 0;
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1492000, 0, 200, Direction::Right,
                                          physicalRead, clawRect, clawClear);
    assert(physical.status == Status::Clear && physicalCalls == 3 && physical.rays[2].selection.right == 300);
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1492000, 0, 215, Direction::Right,
                                          physicalRead, forbiddenRect, forbiddenCall);
    assert(physical.reason == Reason::InvalidFarDistance && physical.rayCount == 0 && physicalForbidden == 0);
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1332007, 0, 300, Direction::Right,
                                          physicalRead, forbiddenRect, forbiddenCall);
    assert(physical.reason == Reason::UnsupportedPhysicalProfile && physical.rayCount == 0 && physicalForbidden == 0);
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1462003, 3111006, 420, Direction::Right,
                                          physicalRead, forbiddenRect, forbiddenCall);
    assert(physical.reason == Reason::UnsupportedPhysicalProfile && physical.rayCount == 0 && physicalForbidden == 0);

    auto badFingerprint = Fixture(false);
    for (auto& segment : badFingerprint.segments)
        if (segment.address == 0x00953DC6) segment.bytes[0] ^= 1;
    const auto badFingerprintRead = [&](std::uintptr_t a, auto& out) { return badFingerprint.Read(a, out); };
    physical = EvaluatePhysicalProjectile({true, true}, user, target, position, 1452051, 3001004, 300, Direction::Right,
                                          badFingerprintRead, forbiddenRect, forbiddenCall);
    assert(physical.reason == Reason::FingerprintMismatch && physicalForbidden == 0);
}
