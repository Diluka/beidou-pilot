// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativePartyFacts.h"
#include <cassert>
#include <vector>

using Bytes = std::vector<unsigned char>;

void Int(Bytes& packet, unsigned n) {
    for (int i = 0; i < 4; ++i) packet.push_back(static_cast<unsigned char>(n >> (8 * i)));
}

Bytes Login(unsigned actor) {
    Bytes packet{0x7D, 0};
    Int(packet, 0);
    Int(packet, 257);
    packet.insert(packet.end(), 12, 0);
    packet.insert(packet.end(), 8, 255);
    packet.push_back(0);
    Int(packet, actor);
    packet.insert(packet.end(), 128, 0);
    return packet;
}

Bytes Roster(unsigned char type, unsigned party, std::initializer_list<unsigned> ids, unsigned target = 0) {
    Bytes packet{0x3E, 0, type};
    Int(packet, party);
    if (type == 12) {
        Int(packet, target);
        packet.insert(packet.end(), {1, 1});
    }
    if (type == 12 || type == 15) packet.insert(packet.end(), {2, 0, 0xD5, 0xC5});
    for (auto id : ids) Int(packet, id);
    for (auto i = ids.size(); i < 6; ++i) Int(packet, 0);
    packet.insert(packet.end(), 13 * 6, 0);
    for (int field = 0; field < 3; ++field)
        for (int i = 0; i < 6; ++i) Int(packet, 0);
    Int(packet, *ids.begin());
    for (int i = 0; i < 6; ++i) Int(packet, 100000000);
    packet.insert(packet.end(), 16 * 6, 0);
    return packet;
}

int main() {
    BeiDouBridge::NativePartyFacts::State party;
    const auto observe = [&](const Bytes& packet) { party.Observe(packet.data(), packet.size()); };
    const auto status = [&]() { return party.Character(11)["status"].Text(); };
    const auto generation = [&]() { return party.Character(11)["generation"].Number(); };
    observe(Login(11));
    observe({0x3E, 0, 4, 1, 0, 0, 0, 1, 0, 'X', 0});
    observe({0xC9, 0, 10, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0});
    assert(status() == "unknown" && !party.Joined(11));
    Bytes created{0x3E, 0, 8};
    Int(created, 1000000001);
    created.insert(created.end(), 16, 0);
    observe(created);
    assert(party.Joined(11) && party.Character(11)["member_ids"].Dump() == "[11]");
    const auto joined = Roster(15, 1000000001, {11, 10});
    observe(joined);
    assert(party.Character(11)["member_ids"].Dump() == "[10,11]");
    const auto first = generation();
    assert(first > 0 && party.Character(10)["status"].Text() == "unknown");
    observe(Roster(7, 1000000001, {10, 11}));
    observe({0x3E, 0, 0x1B, 11, 0, 0, 0, 0});
    Bytes warp{0x7D, 0};
    warp.insert(warp.end(), 25, 0);
    observe(warp);
    assert(generation() == first);
    observe(Roster(12, 1000000001, {11}, 10));
    assert(generation() > first && party.Character(11)["member_ids"].Dump() == "[11]");
    observe(joined);
    observe(Roster(12, 1000000001, {10}, 11));
    assert(status() == "none" && !party.Joined(11));
    observe(joined);
    assert(generation() > first);
    Bytes disband{0x3E, 0, 12};
    Int(disband, 1000000001);
    Int(disband, 10);
    disband.push_back(0);
    Int(disband, 1000000001);
    observe(disband);
    assert(status() == "none");
    observe(Roster(7, 23, {11, 20, 21, 22, 23, 24}));
    assert(party.Character(11)["id"].Number() == 23 && party.Character(11)["member_ids"].Elements().size() == 6);
    observe(Roster(7, 23, {11, 11}));
    assert(status() == "unknown");
    observe(Roster(7, 23, {10}));
    assert(status() == "unknown");
    for (std::size_t n = 2; n < joined.size(); ++n) {
        observe(joined);
        party.Observe(joined.data(), n);
        assert(status() == "unknown");
    }
    observe(joined);
    observe(Login(11));
    assert(status() == "unknown");
    observe(Roster(7, 27, {11, 15}));
    assert(party.Joined(11));
    observe(Login(12));
    assert(!party.Joined(11) && !party.Joined(12));
    observe(Roster(7, 28, {12, 14}));
    assert(party.Joined(12) && !party.Joined(11));
    observe({0x7F, 0});
    assert(!party.Joined(12));
}
