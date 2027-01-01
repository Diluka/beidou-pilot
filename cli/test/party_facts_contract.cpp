// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeParty.h"
#include "NativePartyEvents.h"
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

Bytes Roster(unsigned char type, unsigned party, std::initializer_list<unsigned> ids, unsigned target = 0,
             bool offlineLeader = false) {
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
        for (int i = 0; i < 6; ++i) Int(packet, field == 2 && !i && offlineLeader ? 0xFFFFFFFEu : 0);
    Int(packet, *ids.begin());
    for (int i = 0; i < 6; ++i) Int(packet, 100000000);
    packet.insert(packet.end(), 16 * 6, 0);
    return packet;
}

void TestSceneEvents() {
    BeiDouBridge::NativePartyEvents::State events;
    const auto observe = [&](const Bytes& packet) {
        events.Observe(packet.data(), packet.size(), [] { return true; });
    };
    const auto effect = [](const std::string& path) {
        Bytes packet{0x8A, 0, 3, static_cast<unsigned char>(path.size()), 0};
        packet.insert(packet.end(), path.begin(), path.end());
        return packet;
    };
    const auto pickup = [](unsigned object, unsigned character) {
        Bytes packet{0x0D, 1, 2};
        Int(packet, object);
        Int(packet, character);
        return packet;
    };
    const auto clear = effect("quest/party/clear");
    const auto wrong = effect("quest/party/wrong_kor");
    const auto player = pickup(0x12345678, 0x23456789);
    auto pet = pickup(11, 12);
    pet[2] = 5;
    pet.push_back(0);
    observe(clear);
    assert(events.Snapshot().Type() == MapleControl::Value::Kind::Null);
    events.Bind(7);
    const auto empty = events.Snapshot().Dump();
    assert(empty == R"({"clear":false,"wrong":0,"pickups":[]})");
    for (const auto& packet : {clear, wrong, player, pet}) {
        events.Observe(packet.data(), packet.size(), [] { return false; });
        for (std::size_t n = 0; n < packet.size(); ++n) events.Observe(packet.data(), n, [] { return true; });
        auto extra = packet;
        extra.push_back(0);
        observe(extra);
    }
    auto sound = clear;
    sound[2] = 4;
    observe(sound);
    observe(effect("quest/party/wrong"));
    observe(effect("quest/party/clear2"));
    auto invalid = pet;
    invalid.back() = 3;
    observe(invalid);
    observe(pickup(0, 1));
    observe(pickup(1, 0));
    observe({0x0D, 1, 0, 1, 0, 0, 0});
    auto explode = player;
    explode[2] = 4;
    observe(explode);
    assert(events.Snapshot().Dump() == empty);

    observe(wrong);
    observe(wrong);
    observe(clear);
    observe(clear);
    observe(player);
    observe(pet);
    observe(player);
    events.Bind(7);
    auto view = events.Snapshot();
    assert(view["clear"].Boolean() && view["wrong"].Number() == 2);
    assert(view["pickups"].Elements().size() == 2);
    auto first = view["pickups"].Elements().front();
    assert(first["seq"].Number() == 1 && first["object_id"].Number() == 0x12345678);
    assert(first["character_id"].Number() == 0x23456789 && first["pet"].Dump() == "false");
    auto second = view["pickups"].Elements().back();
    assert(second["seq"].Number() == 2 && second["character_id"].Number() == 12 && second["pet"].Boolean());
    assert(view.Dump() == events.Snapshot().Dump());
    for (unsigned i = 3; i <= 36; ++i) observe(pickup(100 + i, 12));
    view = events.Snapshot();
    assert(view["pickups"].Elements().size() == 32);
    unsigned seq = 5;
    for (auto row : view["pickups"].Elements()) {
        assert(row["seq"].Number() == seq && row["object_id"].Number() == 100 + seq);
        ++seq;
    }
    events.Bind(8);
    assert(events.Snapshot().Dump() == empty);
    observe(player);
    auto restarted = events.Snapshot()["pickups"].Elements().front();
    assert(restarted["seq"].Number() == 1);
    events.Bind(0);
    observe(wrong);
    events.Bind(8);
    assert(events.Snapshot().Dump() == empty);
}

void TestReactors() {
    using namespace BeiDouBridge::NativePartyEvents;
    State events;
    const auto first = [] { return Scene{1, 2, 3, 922010200, 11}; };
    const auto next = [] { return Scene{4, 5, 3, 922010201, 11}; };
    const auto observe = [&](const Bytes& packet, Scene (*live)()) {
        events.ObserveReactors(packet.data(), packet.size(), live);
    };
    // PacketCreator: signed short positions; only spawn carries the template.
    Bytes spawn{0x17, 1};
    Int(spawn, 1234);
    Int(spawn, 2202003);
    spawn.insert(spawn.end(), {0, 0xFE, 0xFF, 0x23, 1, 0, 0, 0});
    const Bytes hit{0x15, 1, 0xD2, 4, 0, 0, 4, 0x23, 1, 0xFE, 0xFF, 1, 0, 0, 5};
    const Bytes leave{0x18, 1, 0xD2, 4, 0, 0, 2, 0xFF, 0xFF, 0x23, 1};
    observe(spawn, first);
    assert(events.Snapshot().Type() == MapleControl::Value::Kind::Null);
    events.Bind(10, first());
    const auto original = events.Snapshot();
    observe(spawn, first);
    auto view = events.Snapshot();
    assert(original.Dump() == view.Dump());
    assert(view["reactors"].Elements().size() == 1 && view["reactor_departures"].Dump() == "[]");
    auto row = view["reactors"].Elements().front();
    assert(row["object_id"].Number() == 1234 && row["template_id"].Number() == 2202003);
    assert(row["state"].Number() == 0 && row["x"].Number() == -2 && row["y"].Number() == 291);
    observe(leave, first);
    view = events.Snapshot();
    assert(view["reactors"].Dump() == "[]" && view["reactor_departures"].Elements().size() == 1);
    row = view["reactor_departures"].Elements().front();
    assert(row["state"].Number() == 2 && row["x"].Number() == -1);
    observe(hit, first);
    assert(events.Snapshot().Dump() == view.Dump());
    observe(spawn, first);
    assert(events.Snapshot().Dump() == original.Dump());

    // A new field can deliver its whole placement before the bridge publishes a tick.
    observe({0x7D, 0}, first);
    const auto empty = events.Snapshot().Dump();
    assert(empty.find("reactor") == std::string::npos);
    observe(spawn, next);
    observe(hit, next);
    assert(events.Snapshot().Dump() == empty);
    events.Bind(0);
    events.Bind(11, next());
    row = events.Snapshot()["reactors"].Elements().front();
    assert(row["template_id"].Number() == 2202003 && row["state"].Number() == 4);
    assert(row["x"].Number() == 291 && row["y"].Number() == -2);
    events.Bind(12, next());
    assert(events.Snapshot().Dump() == empty);
    observe(spawn, first);
    auto otherActor = first();
    ++otherActor[4];
    events.Bind(13, otherActor);
    events.Bind(14, first());
    assert(events.Snapshot().Dump() == empty);
    observe(spawn, [] { return Scene{}; });
    observe(hit, first);
    observe(leave, first);
    assert(events.Snapshot().Dump() == empty);
    auto invalid = spawn;
    invalid[15] = 1;
    observe(invalid, first);
    assert(events.Snapshot().Dump() == empty);
    for (const auto& packet : {spawn, hit, leave}) {
        for (std::size_t n = 0; n < packet.size(); ++n) {
            events.ObserveReactors(packet.data(), n, first);
            assert(events.Snapshot().Dump() == empty);
        }
        auto extra = packet;
        extra.push_back(0);
        observe(extra, first);
        assert(events.Snapshot().Dump() == empty);
    }
    observe(spawn, first);
    auto other = spawn;
    other[2]++;
    observe(other, first);
    observe(leave, first);
    view = events.Snapshot();
    assert(view["reactors"].Elements().size() == 1 && view["reactor_departures"].Elements().size() == 1);
    row = view["reactors"].Elements().front();
    assert(row["object_id"].Number() == 1235 && row["state"].Number() == 0);
}

int main() {
    TestSceneEvents();
    TestReactors();
    using BeiDouBridge::NativeParty::ManagementError;
    const auto management = [](const std::string& text) {
        std::istringstream config(text);
        const auto reason = ManagementError(config);
        return std::string(reason ? reason : "");
    };
    assert(management("") == "management_disabled");
    assert(management("manage_coordination=1\n#manage_party=1\n") == "management_disabled");
    assert(management("manage_party=1\n").empty());
    assert(management("manage_party=1\nmanage_party=0") == "management_disabled");
    assert(management("manage_party=0\r\nmanage_party=1\r\n").empty());
    assert(management("manage_party=yes\n") == "management_disabled");
    std::istringstream unreadable;
    unreadable.setstate(std::ios::failbit);
    assert(std::string(ManagementError(unreadable)) == "management_unavailable");
    unreadable.setstate(std::ios::badbit);
    assert(std::string(ManagementError(unreadable)) == "management_unavailable");

    BeiDouBridge::NativePartyFacts::State party;
    const auto observe = [&](const Bytes& packet) { party.Observe(packet.data(), packet.size()); };
    const auto status = [&]() { return party.Character(11)["status"].Text(); };
    const auto generation = [&]() { return party.Character(11)["generation"].Number(); };
    observe(Login(11));
    observe({0x3E, 0, 4, 1, 0, 0, 0, 1, 0, 'X', 0});
    observe({0xC9, 0, 10, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0});
    assert(status() == "unknown" && !party.Joined(11));
    assert(!party.CanInvite(11) && !party.TakeInvitation(11));
    observe({0x2F, 0, 1});
    assert(status() == "none" && party.CanInvite(11) && !party.CanInvite(12));
    assert(party.TakeInvitation(11) == 1 && !party.TakeInvitation(11));
    const Bytes invite{0x3E, 0, 4, 1, 0, 0, 0, 1, 0, 'X', 0};
    observe(invite);
    assert(!party.TakeInvitation(12) && party.TakeInvitation(11) == 1 && !party.TakeInvitation(11));
    assert(status() == "none"); // Sending accept does not count as joining.

    using BeiDouBridge::NativeParty::Request;
    Request request;
    const std::string prefix = "1 instance run 11 4 1 0123456789abcdef0123456789abcdef 5000 ";
    assert(!request.Parse(prefix + "invite X"));
    assert(!request.Parse(prefix + "invite 12\nleave 0"));
    assert(!request.Parse(prefix + "create 0"));
    assert(request.Parse(prefix + "invite 12\n"));
    MapleControl::State state;
    state.ready = state.characterKnown = state.playersKnown = true;
    state.sceneGeneration = 4;
    state.instanceId = "instance";
    state.character.id = 11;
    state.playersComplete = MapleControl::Fact::True;
    MapleControl::OtherPlayer player;
    player.characterIdKnown = true;
    player.characterId = 12;
    player.name = "Bob";
    state.players.push_back(player);
    const auto check = [&](std::string action, unsigned target) {
        request.action = action;
        request.target = target;
        std::string name;
        const char* error = request.Check(state, party, "run", 2800, name);
        if (!error && action == "invite") assert(name == "Bob");
        return error == nullptr;
    };
    assert(check("invite", 12) && !check("invite", 11) && !check("invite", 13));
    assert(!check("leave", 0) && !check("disband", 0));
    state.players.push_back(player);
    assert(!check("invite", 12));
    state.players.pop_back();
    state.playersComplete = MapleControl::Fact::False;
    assert(!check("invite", 12));
    state.playersComplete = MapleControl::Fact::True;
    state.sceneGeneration++;
    assert(!check("invite", 12));
    state.sceneGeneration--;
    std::string name;
    assert(request.Check(state, party, "run", 5000, name));
    assert(request.Check(state, party, "other", 2800, name));
    observe(invite);
    Bytes created{0x3E, 0, 8};
    Int(created, 1000000001);
    created.insert(created.end(), 16, 0);
    observe(created);
    assert(party.Joined(11) && party.Character(11)["member_ids"].Dump() == "[11]");
    assert(!party.TakeInvitation(11) && party.IsLeader(11) && !check("invite", 12));
    request.generation = party.Generation();
    assert(check("invite", 12) && check("disband", 0) && !check("leave", 0));
    const auto joined = Roster(15, 1000000001, {11, 10});
    observe(joined);
    assert(party.Character(11)["member_ids"].Dump() == "[10,11]");
    const auto first = generation();
    assert(first > 0 && party.Character(10)["status"].Text() == "unknown");
    observe(Roster(7, 1000000001, {10, 11}));
    request.generation = party.Generation();
    assert(party.Character(11)["leader_id"].Number() == 10 && !check("invite", 12));
    assert(check("leave", 0) && !check("disband", 0));
    observe(Roster(7, 1000000001, {10, 11}, 0, true));
    observe({0x3E, 0, 0x1B, 11, 0, 0, 0, 0});
    assert(!party.IsLeader(11) && !check("invite", 12) && !check("disband", 0) && check("leave", 0));
    observe(Roster(7, 1000000001, {10, 11}));
    observe(invite);
    assert(!party.TakeInvitation(11));
    observe({0x3E, 0, 0x1B, 11, 0, 0, 0, 0});
    assert(party.IsLeader(11) && check("invite", 12) && !check("leave", 0));
    assert(!check("invite", 10));
    Bytes warp{0x7D, 0};
    warp.insert(warp.end(), 25, 0);
    observe(warp);
    assert(generation() == first);
    observe(Roster(12, 1000000001, {11}, 10));
    assert(generation() > first && party.Character(11)["member_ids"].Dump() == "[11]");
    observe(joined);
    observe(Roster(12, 1000000001, {10}, 11));
    assert(status() == "none" && !party.Joined(11));
    assert(party.Character(11)["departure"].Text() == "expel");
    observe(joined);
    auto leave = Roster(12, 1000000001, {10}, 11);
    leave[12] = 0;
    observe(leave);
    assert(party.Character(11)["departure"].Text() == "leave");
    observe(joined);
    assert(generation() > first);
    Bytes disband{0x3E, 0, 12};
    Int(disband, 1000000001);
    Int(disband, 10);
    disband.push_back(0);
    Int(disband, 1000000001);
    observe(disband);
    assert(status() == "none");
    assert(party.Character(11)["departure"].Text() == "disband");
    observe(Roster(7, 23, {11, 20, 21, 22, 23, 24}));
    assert(party.Character(11)["id"].Number() == 23 && party.Character(11)["member_ids"].Elements().size() == 6);
    assert(!party.CanInvite(11) && party.IsLeader(11));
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
    observe({0x2F, 0, 1});
    assert(party.Joined(11));
    observe({0x3E, 0, 0x1B, 28, 0, 0, 0, 0});
    observe({0x2F, 0, 1});
    assert(status() == "unknown" && !party.CanInvite(11));
    observe(Login(12));
    assert(!party.Joined(11) && !party.Joined(12));
    observe(Roster(7, 28, {12, 14}));
    assert(party.Joined(12) && !party.Joined(11));
    observe({0x7F, 0});
    assert(!party.Joined(12));
}
