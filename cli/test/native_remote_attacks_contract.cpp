// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeRemoteAttacks.h"

#include <cassert>

using namespace BeiDouBridge::NativeRemoteAttacks;

int main() {
    // Ordinary melee, two display hits on one monster, no skill ID on the wire.
    const unsigned char melee[] = {0xBA, 0x00, 0x34, 0x12, 0x00, 0x00, 0x12, 0x5B, 0, 7, 1,    0x31, 6, 0x0A, 0, 0,
                                   0,    0,    0x78, 0x56, 0x34, 0x12, 0,    0x64, 0, 0, 0x80, 0,    0, 0,    0};
    const auto m = Parse(melee, sizeof(melee));
    assert(m.parsed && m.kind == Kind::Melee && m.character == 0x1234 && m.skill == 0 && m.level == 0);
    assert(m.display == 7 && m.direction == 1 && m.stance == 0x31 && m.speed == 6 && m.projectile == 0);
    assert(m.targets.size() == 1 && m.targets[0].object == 0x12345678);
    assert((m.targets[0].hits == std::vector<std::uint32_t>{0x80000064, 0}));
    for (std::size_t size = 0; size < sizeof(melee); ++size) assert(!Parse(melee, size).parsed);

    // Ranged skill with projectile metadata and the required four-byte zero suffix.
    const unsigned char ranged[] = {0xBB, 0,    4,    0, 0, 0, 0x11, 0x5B, 3, 0x61, 0x0D, 0x2E, 0, 0, 1, 0x41, 5, 0x0A,
                                    0x40, 0x40, 0x1F, 0, 1, 0, 0,    0,    0, 0xFF, 0,    0,    0, 0, 0, 0,    0};
    const auto r = Parse(ranged, sizeof(ranged));
    assert(r.parsed && r.kind == Kind::Ranged && r.character == 4 && r.skill == 3018081 && r.level == 3);
    assert(r.projectile == 2048064 && r.targets[0].hits[0] == 255);
    for (std::size_t size = 2; size < sizeof(ranged); ++size) assert(!Parse(ranged, size).parsed);
    auto bad = std::vector<unsigned char>(ranged, ranged + sizeof(ranged));
    bad.back() = 1;
    assert(!Parse(bad.data(), bad.size()).parsed);
    bad.back() = 0;
    bad.push_back(0);
    assert(!Parse(bad.data(), bad.size()).parsed);

    // Big Bang's charge is optional; the same suffix on any unlisted skill is not decoded.
    unsigned char magic[] = {0xBC, 0, 1, 0, 0,    0, 0, 0x5B, 1, 0x29, 0x5D, 0x20, 0,
                             0,    0, 1, 5, 0x0A, 0, 0, 0,    0, 0xE8, 3,    0,    0};
    const auto charged = Parse(magic, sizeof(magic));
    assert(charged.parsed && charged.kind == Kind::Magic && charged.targets.empty());
    assert(charged.skill == 2121001 && charged.hasCharge && charged.charge == 1000);
    const auto noCharge = Parse(magic, sizeof(magic) - 4);
    assert(noCharge.parsed && !noCharge.hasCharge);
    magic[9] = 0x28;
    assert(!Parse(magic, sizeof(magic)).parsed);

    // Meso Explosion uses a dedicated count in each target, not the common low nibble.
    const unsigned char explosion[] = {0xBA, 0,    1, 0, 0, 0, 0x20, 0x5B, 1, 0x3E, 0x41, 0x40, 0, 0, 0, 1,
                                       5,    0x0A, 0, 0, 0, 0, 1,    0,    0, 0,    0,    1,    3, 0, 0, 0,
                                       2,    0,    0, 0, 0, 2, 5,    0,    0, 0,    6,    0,    0, 0};
    const auto e = Parse(explosion, sizeof(explosion));
    assert(e.parsed && e.skill == 4211006 && e.targets.size() == 2);
    assert((e.targets[0].hits == std::vector<std::uint32_t>{3}));
    assert((e.targets[1].hits == std::vector<std::uint32_t>{5, 6}));

    Window entries;
    assert(!entries.Ready() && entries.First() == 1 && entries.Last() == 0);
    entries.Record(m, 1);
    assert(entries.Last() == 0);
    entries.Bind(1);
    for (std::uint64_t stamp = 1; stamp <= Window::Capacity + 3; ++stamp) entries.Record(m, stamp);
    const auto unsupportedLayout = Parse(ranged, 9);
    assert(unsupportedLayout.kind == Kind::Ranged && unsupportedLayout.character == 4 && !unsupportedLayout.parsed);
    entries.Record(unsupportedLayout, 1000);
    assert(entries.First() == 5 && entries.Last() == Window::Capacity + 4);
    assert(entries.Entries().back().observedAtMs == 1000 && !entries.Entries().back().attack.parsed);
    entries.Bind(2);
    assert(entries.Ready() && entries.Entries().empty() && entries.First() == entries.Last() + 1);
    entries.Record(m, 1010);
    assert(entries.First() == Window::Capacity + 5 && entries.Last() == entries.First());
    entries.Bind(0);
    assert(!entries.Ready() && entries.Entries().empty());
}
