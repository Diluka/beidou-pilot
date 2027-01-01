// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeObservation.h"
#include "NativeShopLifecycleProtocol.h"
#include "NativeTickInput.h"
#include "NativeTickNpc.h"
#include "ScriptCenterProtocol.h"

#include <algorithm>
#include <cassert>
#include <map>

namespace {
using namespace BeiDouBridge::NativeTickNpc;
using HWND = int*;
int window;
HWND currentWindow = &window;
bool postOk = true;
std::uint64_t nowMs = 0, sequence = 1;
bool nativeShopLaneBusy = false;
State scene;
State& previousState = scene;
std::uint64_t sceneGeneration = 3;
BeiDouBridge::NativePartyEvents::State partyEvents;
Value page;
BeiDouBridge::NativeTickAction transactionInput;
std::vector<int> clicks;
int refs = 0, talks = 0;

struct {
    std::uintptr_t user = 10;
} currentNative;

struct NativeShopLifecycleAdmission {};

struct NativeNpcReference {};

struct NativeNpcAdmission {
    NativeNpcReference reference;
    BeiDouBridge::NativeShopLifecycle::NpcIdentity identity;
};
enum class NativeNpcLookup { Matched };
enum class NativeAutoApHash { Match };

auto GetTickCount64() {
    return nowMs;
}

auto NativeAutoApExecutableMatches() {
    return NativeAutoApHash::Match;
}

bool TickTransactionIdentityMatches(State* live) {
    *live = scene;
    return true;
}

namespace NativeObservation {
using ::NativeObservation::ScriptCenterMenu;

MapleControl::Observation Collect(const std::string& domain) {
    assert(domain == "dialog");
    return {"ok", page, {}};
}
}

HWND FindClientGameWindow() {
    return currentWindow;
}

bool PostScriptCenterClick(int x, int y, int step, HWND hwnd) {
    assert(x == 225 && y == 110 && hwnd == &window);
    clicks.push_back(step);
    return postOk;
}

namespace Center = BeiDouBridge::ScriptCenter;
Center::Result receipt;

void WriteScriptCenterResult(const Center::Request&, const Center::Result& result) {
    receipt = result;
}

std::uint64_t UnixMilliseconds() {
    return 100000;
}

bool NativeShopLifecycleInputIdle(const State& live) {
    return live.actionIdle == MapleControl::Fact::True;
}

bool NativeShopInputIdle(const State& live) {
    return live.actionIdle == MapleControl::Fact::True;
}

bool NativeShopLifecycleWindows(const BeiDouBridge::NativeShopLifecycle::Request&, NativeShopLifecycleAdmission&,
                                const char*&) {
    return true;
}

bool ReadAt(std::uintptr_t, std::uint32_t& value) {
    value = 0;
    return true;
}

NativeNpcLookup ReadUniqueNativeNpc(std::uint32_t object, std::uint32_t id, NativeNpcAdmission& npc) {
    assert(object == 7 && id == scene.npcs.front().templateId);
    npc.identity.coordinates = {750, 300};
    return NativeNpcLookup::Matched;
}

bool NativeNpcStillMatches(const NativeNpcAdmission&) {
    return true;
}

void nativeNpcAddRef(NativeNpcReference*) {
    ++refs;
}

void nativeNpcTalk(void*, NativeNpcReference);

#include "dispatch_npc.inc"

void nativeNpcTalk(void*, NativeNpcReference) {
    if (transactionInput.Intent().npcId == 2040043) return;
    // Reenter before the original function returns, exactly as a modal CUITalk would.
    ++talks;
    ++sequence;
    assert(tickNpcInvoking && transactionInput.Result().dispatched && !transactionInput.DispatchPending());
    auto reply = transactionInput.Intent();
    reply.kind = ActionKind::NpcReply;
    transactionInput.ReleaseAction();
    assert(transactionInput.Released());
    const auto closed = page;
    const auto verdict = partyEvents.CurrentVerdict();
    tickConversation.Observe(closed, nowMs, verdict);
    tickConversation.Observe({}, nowMs + 100, verdict);
    assert(tickConversation.owner == "kpq" && tickConversation.window.empty());
    const auto waiting = tickConversation;
    nowMs += 250;
    page["dialog_open"] = true;
    page["focused_talk_dialog_open"] = true;
    page["script_dialog_open"] = true;
    page["registered_talk_count"] = 0;
    page["dialog_address"] = "0xab";
    page["focused_window"] = Value::Object({{"address", "0xab"}});
    page["npc_id"] = 9020001;
    page["dialog_type"] = 0;
    page["lines"] = Value::Array({"answer"});
    auto button = Value::Object({{"control_id", 8193},
                                 {"game_x", 200},
                                 {"game_y", 100},
                                 {"width", 50},
                                 {"height", 20},
                                 {"click_validation", "verified-observed-case"}});
    page["buttons"] = Value::Array({button});
    Target target;
    assert(Resolve(reply, scene, page, waiting, target));
    tickConversation.Observe(page, nowMs, verdict);
    assert(tickConversation.window == "0xab");
    auto reopened = page;
    reopened["dialog_address"] = "0xac";
    reopened["focused_window"]["address"] = "0xac";
    assert(Resolve(reply, scene, reopened, tickConversation, target));
    auto replaced = tickConversation;
    replaced.Observe(reopened, nowMs + 1, verdict);
    assert(replaced.owner.empty());
    auto dismissed = tickConversation;
    dismissed.Observe({}, nowMs + 1, verdict);
    assert(!dismissed.owner.empty());
    dismissed.Observe(closed, nowMs + 2, verdict);
    assert(dismissed.owner.empty());
    // Even if the allocator reuses the same CUITalk address after a close.
    dismissed.Observe(page, nowMs + 3, verdict);
    assert(Resolve(reply, scene, page, dismissed, target));
    auto expired = waiting;
    expired.Observe(page, waiting.deadline, verdict);
    assert(expired.owner.empty());
    expired = tickConversation;
    expired.Observe(page, tickConversation.deadline, verdict);
    assert(expired.owner.empty());
    auto registered = page;
    registered["registered_talk_count"] = 1;
    registered["registered_talk_dialog_open"] = true;
    registered["script_dialog_open"] = false;
    assert(!Resolve(reply, scene, registered, tickConversation, target));
    registered["registered_talk_count"] = 2;
    assert(Resolve(reply, scene, registered, tickConversation, target));
    registered["registered_talk_count"] = 1;
    auto uncovered = button;
    uncovered["click_validation"] = "not-covered";
    registered["buttons"] = Value::Array({uncovered});
    assert(Resolve(reply, scene, registered, tickConversation, target));
    auto wrong = reply;
    wrong.sessionId = "other";
    assert(Resolve(wrong, scene, page, tickConversation, target));
    wrong = reply;
    wrong.npcReply = NpcReply::Yes;
    assert(Resolve(wrong, scene, page, tickConversation, target));
    auto yes = page;
    yes["dialog_type"] = 1;
    auto yesButton = button;
    yesButton["control_id"] = 6;
    yes["buttons"] = Value::Array({yesButton});
    assert(!Resolve(wrong, scene, yes, tickConversation, target));
    for (auto invalid : {"npc_id", "focused_window", "focused_talk_dialog_open", "lines", "dialog_type"}) {
        auto other = page;
        other[invalid] = {};
        assert(Resolve(reply, scene, other, tickConversation, target));
    }
    auto ambiguous = page;
    ambiguous["buttons"].Add(button);
    assert(Resolve(reply, scene, ambiguous, tickConversation, target));
    assert(!Resolve(reply, scene, page, tickConversation, tickNpcTarget));
    transactionInput.SetIntent(reply, 10);
    assert(DeliverTickNpc() && !transactionInput.Result().dispatched && clicks == std::vector<int>{0});
    page["lines"] = Value::Array({"different"});
    nowMs += 50;
    assert(DeliverTickNpc() && transactionInput.Result().effect == "rejected" && !transactionInput.Result().dispatched);
    assert(!transactionInput.DispatchPending() && clicks.size() == 1);
    transactionInput.ReleaseAction();
    tickReplyWindow = nullptr;
    assert(!Resolve(reply, scene, page, tickConversation, tickNpcTarget));
    transactionInput.SetIntent(reply, 10);
    assert(DeliverTickNpc());
    nowMs += 50;
    assert(DeliverTickNpc() && transactionInput.Result().dispatched && !transactionInput.DispatchPending());
    assert(tickReplyRelease.window == &window && clicks == std::vector<int>({0, 0, 1}));
    assert(Resolve(reply, scene, page, tickConversation, target));
}

void BlueBalloon(Action talk, Value closed, Value opened) {
    const auto effect = [](const std::string& path) {
        std::vector<unsigned char> packet{0x8A, 0, 3, static_cast<unsigned char>(path.size()), 0};
        packet.insert(packet.end(), path.begin(), path.end());
        partyEvents.Observe(packet.data(), packet.size(), [] { return true; });
    };
    partyEvents.Bind(sceneGeneration);
    Conversation kerning(talk, nowMs, partyEvents.CurrentVerdict());
    effect("quest/party/wrong_kor");
    kerning.Observe(closed, nowMs, partyEvents.CurrentVerdict());
    assert(kerning.owner == "kpq");

    talk.sessionId = "lpq";
    talk.npcId = scene.npcs.front().templateId = 2040043;
    opened["npc_id"] = 2040043;
    using ::NativeObservation::VerifiedDialogButtons;
    assert(VerifiedDialogButtons(0, talk.npcId, true) == std::vector<unsigned int>({1, 8193}));
    assert(VerifiedDialogButtons(0, 9020001, true) == std::vector<unsigned int>({8193}));
    assert(VerifiedDialogButtons(4, talk.npcId, true).empty());
    auto confirm = opened["buttons"].Elements().front();
    confirm["control_id"] = 1;
    confirm["game_x"] = 851;
    confirm["game_y"] = 437;
    confirm["width"] = 46;
    confirm["height"] = 18;
    opened["camera_viewport"]["right"] = 1280;
    opened["buttons"] = Value::Array({confirm});
    page = closed;
    assert(Resolve(talk, scene, page, {}, tickNpcTarget));
    scene.mapId = 922010800;
    tickConversation = {};
    for (const auto* path : {"quest/party/wrong_kor", "quest/party/clear"}) {
        assert(!Resolve(talk, scene, page, tickConversation, tickNpcTarget));
        transactionInput.SetIntent(talk, 10);
        assert(DeliverTickNpc() && transactionInput.Result().dispatched);
        transactionInput.ReleaseAction();
        tickConversation.Observe(page, ++nowMs, partyEvents.CurrentVerdict());
        assert(tickConversation.owner == "lpq" && Resolve(talk, scene, page, tickConversation, tickNpcTarget));
        effect(path);
        const auto verdict = partyEvents.CurrentVerdict();
        tickConversation.Observe({}, ++nowMs, verdict);
        assert(tickConversation.owner == "lpq");
        auto withPage = tickConversation;
        withPage.Observe(opened, ++nowMs, verdict);
        auto reply = talk;
        reply.kind = ActionKind::NpcReply;
        Target target;
        assert(!Resolve(reply, scene, opened, withPage, target));
        assert(target.x == 874 && target.y == 446);
        reply.sessionId = "other";
        assert(Resolve(reply, scene, opened, withPage, target));
        reply.sessionId = "lpq";
        auto yes = opened;
        yes["dialog_type"] = 1;
        auto button = opened["buttons"].Elements().front();
        button["control_id"] = 6;
        yes["buttons"] = Value::Array({button});
        reply.npcReply = NpcReply::Yes;
        assert(Resolve(reply, scene, yes, withPage, target));
        tickConversation.Observe(page, ++nowMs, verdict);
        assert(tickConversation.owner.empty());
    }
    Conversation stale(talk, nowMs, partyEvents.CurrentVerdict());
    stale.Observe(page, ++nowMs, partyEvents.CurrentVerdict());
    assert(stale.owner == "lpq");
    partyEvents.Bind(++sceneGeneration);
    for (int i = 0; i < 3; ++i) effect("quest/party/wrong_kor");
    stale.Observe(page, ++nowMs, partyEvents.CurrentVerdict());
    assert(stale.owner == "lpq");
}

void LudiTower(Action talk, Value closed, Value opened) {
    using ::NativeObservation::VerifiedDialogButtons;
    talk.sessionId = "tower";
    auto room = scene;
    Target target;
    const std::map<unsigned, unsigned> rooms{{221024500, 2040034}, {922010100, 2040036}, {922010200, 2040037},
                                             {922010300, 2040038}, {922010400, 2040039}, {922010500, 2040040},
                                             {922010700, 2040042}, {922010800, 2040043}, {922010900, 2040044},
                                             {922011100, 2040035}, {922010000, 2040047}};
    for (const auto& entry : rooms) {
        const auto npc = entry.second;
        talk.npcId = room.npcs.front().templateId = npc;
        room.mapId = entry.first;
        assert(!Resolve(talk, room, closed, {}, target));
        Conversation pending(talk, nowMs, {3, 0, false});
        pending.Observe(closed, nowMs, {3, 0, false});
        assert(pending.owner == "tower");
        auto effect = pending;
        effect.Observe(closed, nowMs, {3, 1, false});
        assert(effect.owner.empty() == (npc == 2040043));
        effect.Observe(closed, nowMs, {3, 1, true});
        assert(effect.owner.empty() == (npc == 2040043 || npc == 2040044));
        pending.Observe(closed, nowMs, {4, 0, true});
        assert(pending.owner == "tower");

        opened["npc_id"] = npc;
        pending.Observe(opened, nowMs, {3, 0, false});
        auto reply = talk;
        reply.kind = ActionKind::NpcReply;
        const bool ok = npc != 2040035 && npc != 2040047;
        const bool next = npc != 2040034;
        const auto verified = VerifiedDialogButtons(0, npc, true);
        auto button = opened["buttons"].Elements().front();
        for (const auto control : {1u, 8193u}) {
            const bool allowed = control == 1 ? ok : next;
            assert((std::find(verified.begin(), verified.end(), control) != verified.end()) == allowed);
            button["control_id"] = control;
            opened["buttons"] = Value::Array({button});
            assert(!Resolve(reply, room, opened, pending, target) == allowed);
        }
        button["control_id"] = ok ? 1 : 8193;
        opened["buttons"] = Value::Array({button});
        auto menu = opened;
        menu["dialog_type"] = 4;
        menu["choices"] = Value::Array({Value::Object({{"link_id", 0}})});
        assert(Resolve(reply, room, menu, pending, target));
        menu["dialog_type"] = 0;
        assert(Resolve(reply, room, menu, pending, target));
        auto yes = opened;
        yes["dialog_type"] = 1;
        button["control_id"] = 6;
        yes["buttons"] = Value::Array({button});
        auto confirm = reply;
        confirm.npcReply = NpcReply::Yes;
        assert(Resolve(confirm, room, yes, pending, target));
        // Even an owned page cannot be used after moving to a different room.
        for (const auto map : {922010100u, 922010201u, 922010401u, 922010506u, 922010600u, 922011000u}) {
            if (map == entry.first) continue;
            room.mapId = map;
            assert(Resolve(talk, room, closed, {}, target));
            assert(Resolve(reply, room, opened, pending, target));
        }
    }
}

void ScriptCenterClick() {
    scene.characterKnown = true;
    scene.character.id = 42;
    const auto menu = page;
    PendingScriptCenterClick initial;
    initial.active = true;
    initial.request.action = Center::Action::Close;
    initial.request.character = 42;
    initial.request.scene = sceneGeneration;
    initial.request.deadlineMs = UnixMilliseconds() + 1000;
    scriptCenterMenu.Observe("dialog", NativeObservation::Collect("dialog"), sceneGeneration, 47);
    scriptCenterMenu.Observe("shop", {}, sceneGeneration, 48);
    assert(scriptCenterMenu.Bind(sceneGeneration + 1, 47).empty()
           && scriptCenterMenu.Bind(sceneGeneration, 48).empty());
    initial.menu = scriptCenterMenu.Bind(sceneGeneration, 47);
    assert(!initial.menu.empty());
    scriptCenterMenu.Observe("dialog", {"unavailable", {}, {}}, sceneGeneration, 49);
    assert(scriptCenterMenu.Bind(sceneGeneration, 47).empty() && scriptCenterMenu.Bind(sceneGeneration, 49).empty());
    for (int change = 0; change < 3; ++change) {
        auto pending = initial;
        clicks.clear();
        pending.Advance(0);
        assert(pending.active && clicks == std::vector<int>{0});
        if (change == 0) page["dialog_address"] = page["focused_window"]["address"] = "0xbb";
        if (change == 1) page["focused_talk_dialog_open"] = false;
        if (change == 2) pending.request.deadlineMs = UnixMilliseconds();
        pending.Advance(50);
        assert(!pending.active && receipt.status == Center::Status::Rejected && clicks.size() == 1);
        page = menu;
    }
    for (int change = 0; change < 5; ++change) {
        auto pending = initial;
        if (change != 0) {
            pending.request.action = Center::Action::Click;
            pending.request.x = 225;
            pending.request.y = 110;
        }
        clicks.clear();
        pending.Advance(0);
        if (change == 0) page["lines"] = Value::Array({"updated label"});
        pending.Advance(50);
        assert(pending.active && clicks == std::vector<int>({0, 1}));
        if (change == 1) pending.request.deadlineMs = UnixMilliseconds();
        if (change == 2) currentWindow = nullptr;
        if (change == 3) postOk = false;
        pending.Advance(100);
        assert(!pending.active && clicks == std::vector<int>({0, 1, 2}));
        assert(receipt.status == (change == 0 || change == 4 ? Center::Status::Sent : Center::Status::Unknown));
        currentWindow = &window;
        postOk = true;
    }
    page = menu;
}

void CloseDialog() {
    scene.mapId = 100000000;
    auto end = Value::Object({{"control_id", 2},
                              {"game_x", 200},
                              {"game_y", 100},
                              {"width", 50},
                              {"height", 20},
                              {"click_validation", "not-covered"}});
    auto link =
        Value::Object({{"link_id", 2},
                       {"text", "reward"},
                       {"click_validation", "verified-observed-case"},
                       {"game_rect", Value::Object({{"left", 100}, {"top", 50}, {"right", 260}, {"bottom", 70}})}});
    page =
        Value::Object({{"camera_viewport", Value::Object({{"left", 0}, {"top", 0}, {"right", 800}, {"bottom", 600}})},
                       {"dialog_open", true},
                       {"focused_talk_dialog_open", true},
                       {"registered_talk_count", 0},
                       {"script_dialog_open", true},
                       {"dialog_address", "0xaa"},
                       {"npc_id", 9900001},
                       {"dialog_type", 4},
                       {"focused_window", Value::Object({{"address", "0xaa"}, {"type_name", "CUITalk"}})},
                       {"lines", Value::Array({"menu"})},
                       {"choices", Value::Array({link})},
                       {"button_layout_validation", "observed-cases-verified"},
                       {"buttons", Value::Array({end})},
                       {"game_rect", Value::Object({{"left", 10}, {"top", 10}, {"right", 390}, {"bottom", 240}})}});
    Action close;
    close.kind = ActionKind::NpcReply;
    close.sessionId = "cleanup";
    close.npcId = 9900001;
    close.npcReply = NpcReply::Close;
    close.npcClosePage = MapleControl::NpcClosePage(page);
    Target target;
    assert(!Resolve(close, scene, page, {}, target) && target.x == 225 && target.y == 110);
    auto other = close;
    other.kind = ActionKind::NpcTalk;
    assert(Resolve(other, scene, page, {}, target));
    other = close;
    for (const auto answer : {NpcReply::Next, NpcReply::Yes}) {
        other.npcReply = answer;
        assert(!transactionInput.SameIntent(close, other) && Resolve(other, scene, page, {}, target));
    }
    const auto reject = [&](Value invalid) {
        auto bound = close;
        bound.npcClosePage = MapleControl::NpcClosePage(invalid);
        assert(Resolve(bound, scene, invalid, {}, target));
    };
    // The script center has both End and Next. Link 2 is a reward, not control 2.
    auto center = page;
    center["camera_viewport"] = Value::Object({{"left", 0}, {"top", 0}, {"right", 1280}, {"bottom", 720}});
    center["game_rect"] = Value::Object({{"left", 376}, {"top", 210}, {"right", 904}, {"bottom", 510}});
    auto centerEnd = Value::Object({{"control_id", 2},
                                    {"game_x", 386},
                                    {"game_y", 485},
                                    {"width", 85},
                                    {"height", 19},
                                    {"click_validation", "not-covered"}});
    auto next = Value::Object({{"control_id", 8193},
                               {"game_x", 827},
                               {"game_y", 434},
                               {"width", 46},
                               {"height", 18},
                               {"click_validation", "not-covered"}});
    center["buttons"] = Value::Array({next, centerEnd});
    center["choices"] = Value::Array();
    for (int i = 0; i < 9; ++i) {
        auto choice = link;
        choice["link_id"] = i;
        const int x = 550 + 80 * (i % 3), y = 376 + 18 * (i / 3);
        choice["game_rect"] = Value::Object({{"left", x}, {"top", y}, {"right", x + 66}, {"bottom", y + 16}});
        center["choices"].Add(choice);
    }
    other = close;
    other.npcClosePage = MapleControl::NpcClosePage(center);
    assert(!transactionInput.SameIntent(close, other));
    assert(!Resolve(other, scene, center, {}, target) && target.x == 428 && target.y == 494);
    // The medal menu is focused, but neither CScriptMan nor the active list tracks it.
    auto medal = center;
    medal["npc_id"] = 9000040;
    medal["script_dialog_open"] = false;
    medal["game_rect"] = Value::Object({{"left", 376}, {"top", 112}, {"right", 905}, {"bottom", 608}});
    auto medalEnd = centerEnd;
    medalEnd["game_y"] = 582;
    medal["buttons"] = Value::Array({medalEnd, next});
    other.npcId = 9000040;
    other.npcClosePage = MapleControl::NpcClosePage(medal);
    assert(!Resolve(other, scene, medal, {}, target) && target.x == 428 && target.y == 591);
    medal["focused_talk_dialog_open"] = false;
    other.npcClosePage = MapleControl::NpcClosePage(medal);
    assert(Resolve(other, scene, medal, {}, target));
    medal["focused_talk_dialog_open"] = true;
    other.npcClosePage = MapleControl::NpcClosePage(medal);
    medal["script_dialog_open"] = {};
    medal["lines"] = {};
    medal["button_layout_validation"] = {};
    assert(!Resolve(other, scene, medal, {}, target));
    for (auto field : {"dialog_address", "npc_id", "focused_talk_dialog_open", "focused_window", "choices", "buttons",
                       "game_rect", "camera_viewport"}) {
        auto invalid = page;
        invalid[field] = {};
        reject(invalid);
    }
    auto invalid = page;
    invalid["focused_window"]["type_name"] = "other";
    reject(invalid);
    invalid = page;
    invalid["focused_window"]["address"] = "0xbb";
    reject(invalid);
    invalid["dialog_address"] = "0xbb";
    assert(Resolve(close, scene, invalid, {}, target));
    invalid = page;
    invalid["buttons"].Add(end);
    reject(invalid);
    invalid = page;
    invalid["game_rect"]["right"] = 225;
    reject(invalid);
    invalid = page;
    auto overlap = link;
    overlap["game_rect"]["bottom"] = 120;
    invalid["choices"] = Value::Array({overlap});
    reject(invalid);
    overlap["game_rect"] = {};
    invalid["choices"] = Value::Array({overlap});
    reject(invalid);
    for (int id : {1, 6, 7, 8193}) {
        auto wrong = end;
        wrong["control_id"] = id;
        invalid["buttons"] = Value::Array({wrong});
        invalid["choices"] = page["choices"];
        reject(invalid);
    }
    const auto original = page;
    const auto answered = tickConversation.answered;
    ScriptCenterClick();
    clicks.clear();
    assert(!Resolve(close, scene, page, tickConversation, tickNpcTarget));
    assert(transactionInput.SetIntent(close, 10));
    assert(DeliverTickNpc() && clicks == std::vector<int>{0});
    page["focused_window"]["address"] = "0xnew";
    page["dialog_address"] = "0xnew";
    nowMs += 50;
    assert(DeliverTickNpc() && !transactionInput.Result().dispatched
           && transactionInput.Result().reason == "npc_page_mismatch");
    assert(clicks.size() == 1 && !tickReplyRelease.window);
    transactionInput.ReleaseAction();
    clicks.clear();
    for (int attempt = 0; attempt < 4; ++attempt) {
        page = original;
        assert(!Resolve(close, scene, page, tickConversation, tickNpcTarget));
        tickReplyWindow = nullptr;
        assert(transactionInput.SetIntent(close, 10));
        assert(DeliverTickNpc() && !transactionInput.Result().dispatched);
        if (attempt == 0) {
            auto changed = link;
            changed["link_id"] = 71;
            page["choices"] = Value::Array({changed});
        } else if (attempt == 1) {
            auto changed = end;
            changed["width"] = 48;
            changed["game_x"] = 201; // Same center, different button bounds.
            page["buttons"] = Value::Array({changed});
        } else if (attempt == 2) {
            auto changed = link;
            changed["text"] = "new label";
            changed["click_validation"] = "not-covered";
            page["choices"] = Value::Array({changed});
        }
        nowMs += 50;
        assert(DeliverTickNpc() && !transactionInput.DispatchPending());
        assert(transactionInput.Result().dispatched == (attempt >= 2));
        transactionInput.ReleaseAction();
        nowMs += 50;
        ReleaseTickNpcButton(nowMs);
        assert(tickConversation.answered == answered);
    }
    assert(clicks == std::vector<int>({0, 0, 0, 1, 2, 0, 1, 2}));

    // A script-managed sign-in receipt has Confirm and End, both marked not-covered.
    page["dialog_type"] = 0;
    page["lines"] = Value::Array({"签到成功"});
    page["registered_talk_count"] = 2;
    page["choices"] = Value::Array();
    auto confirm = end;
    confirm["control_id"] = 1;
    confirm["game_x"] = 300;
    page["buttons"] = Value::Array({confirm, end});
    close.npcClosePage = MapleControl::NpcClosePage(page);
    assert(!Resolve(close, scene, page, {}, tickNpcTarget));
    clicks.clear();
    assert(transactionInput.SetIntent(close, 10));
    assert(DeliverTickNpc() && clicks == std::vector<int>{0});
    page["lines"] = Value::Array({"签到成功！"});
    page["registered_talk_count"] = 1;
    nowMs += 50;
    assert(DeliverTickNpc() && transactionInput.Result().dispatched);
    transactionInput.ReleaseAction();
    ReleaseTickNpcButton(nowMs + 50);
    assert(clicks == std::vector<int>({0, 1, 2}) && tickConversation.answered == answered);
    // The End button on a question must never turn into a Yes or No click.
    page["dialog_type"] = 1;
    page["lines"] = Value::Array();
    auto yes = confirm;
    yes["control_id"] = 6;
    auto no = end;
    no["control_id"] = 7;
    no["game_x"] = 120;
    page["buttons"] = Value::Array({yes, no, end});
    close.npcClosePage = MapleControl::NpcClosePage(page);
    assert(!Resolve(close, scene, page, {}, target) && target.x == 225 && target.y == 110);
    page["buttons"] = Value::Array({yes, no});
    reject(page);
    yes["game_x"] = 201;
    page["buttons"] = Value::Array({yes, no, end});
    reject(page);

    page = original;
    close.npcId = 1010000;
    page["npc_id"] = close.npcId;
    page["registered_talk_count"] = 1;
    page["script_dialog_open"] = false;
    close.npcClosePage = MapleControl::NpcClosePage(page);
    assert(!Resolve(close, scene, page, {}, target));
    page["dialog_type"] = 0;
    page["choices"] = Value::Array();
    close.npcClosePage = MapleControl::NpcClosePage(page);
    assert(!Resolve(close, scene, page, {}, target));
    end["click_validation"] = "verified-observed-case";
    confirm["game_x"] = 200;
    page["buttons"] = Value::Array({confirm, end});
    reject(page);
    confirm["game_x"] = 300;
    page["buttons"] = Value::Array({confirm, end});
    close.npcClosePage = MapleControl::NpcClosePage(page);
    assert(!Resolve(close, scene, page, {}, target) && target.x == 225 && target.y == 110);
    page["dialog_type"] = 1;
    assert(Resolve(close, scene, page, {}, target));
}
}

int main() {
    scene.ready = scene.mapKnown = scene.npcsKnown = true;
    scene.mapId = 103000801;
    scene.dead = scene.onGround = MapleControl::Fact::False;
    scene.actionIdle = MapleControl::Fact::True;
    scene.x = 50;
    scene.y = 200;
    MapleControl::Npc npc;
    npc.objectId = 7;
    npc.templateId = 9020001;
    npc.SetPosition(750, 300);
    scene.npcs = {npc};
    page =
        Value::Object({{"camera_viewport", Value::Object({{"left", 0}, {"top", 0}, {"right", 800}, {"bottom", 600}})},
                       {"focused_talk_dialog_open", false},
                       {"registered_talk_dialog_open", false},
                       {"script_dialog_open", false}});
    Action talk;
    talk.kind = ActionKind::NpcTalk;
    talk.sessionId = "kpq";
    talk.npcId = 9020001;
    auto bad = scene;
    bad.mapId = 103000000;
    assert(Resolve(talk, bad, page, {}, tickNpcTarget));
    bad = scene;
    bad.npcs.push_back(npc);
    assert(Resolve(talk, bad, page, {}, tickNpcTarget));
    bad = scene;
    bad.npcs[0].x = 800;
    assert(Resolve(talk, bad, page, {}, tickNpcTarget));
    const auto closed = page;
    assert(Resolve(talk, scene, page, {talk, nowMs, {}}, tickNpcTarget));
    assert(!Resolve(talk, scene, page, {}, tickNpcTarget));
    transactionInput.SetIntent(talk, 10);
    assert(!DeliverTickNpc());
    assert(refs == 1 && talks == 1 && !tickNpcInvoking);
    assert(transactionInput.Intent().kind == ActionKind::NpcReply && transactionInput.Result().dispatched);
    transactionInput.ReleaseAction();
    const auto opened = page;
    page = {};
    ReleaseTickNpcButton(nowMs + 49);
    assert(clicks.size() == 3);
    ReleaseTickNpcButton(nowMs + 50);
    ReleaseTickNpcButton(nowMs + 100);
    assert(!tickReplyRelease.window && clicks == std::vector<int>({0, 0, 1, 2}));
    BlueBalloon(talk, closed, opened);
    LudiTower(talk, closed, opened);
    CloseDialog();
}
