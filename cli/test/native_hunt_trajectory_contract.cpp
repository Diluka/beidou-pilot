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
}

Memory Fixture() {
    Memory m;
    InstallFingerprints(m);
    m.Put(kPhysicalSpaceGlobal, static_cast<std::uint32_t>(space));
    m.Put(space, static_cast<std::uint32_t>(0x00B4036C));
    m.Put(kLocalUserGlobal, static_cast<std::uint32_t>(user));
    m.Put(user, std::array<std::uint32_t, 2>{{0x00B3D20C, 0x00B3D1E8}});
    m.Put(user + 0x116C, std::array<std::int32_t, 2>{{100, 200}});
    m.Put(user + 0x11A4, static_cast<std::uint32_t>(com));
    m.Put(user + 0x1F30, static_cast<std::uint32_t>(0));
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
}
