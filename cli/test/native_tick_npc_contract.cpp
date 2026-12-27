// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeShopLifecycleProtocol.h"
#include "NativeTickInput.h"
#include "NativeTickNpc.h"

#include <cassert>

namespace {
using namespace BeiDouBridge::NativeTickNpc;
using HWND = int*;
int window;
std::uint64_t nowMs = 0, sequence = 1;
bool nativeShopLaneBusy = false;
State scene;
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
MapleControl::Observation Collect(const std::string& domain) {
    assert(domain == "dialog");
    return {"ok", page, {}};
}
}

HWND FindClientGameWindow() {
    return &window;
}

bool PostScriptCenterClick(int x, int y, int step, HWND hwnd) {
    assert(x == 225 && y == 110 && hwnd == &window);
    clicks.push_back(step);
    return true;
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
    assert(object == 7 && id == 9020001);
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
    // Reenter before the original function returns, exactly as a modal CUITalk would.
    ++talks;
    ++sequence;
    assert(tickNpcInvoking && transactionInput.Result().dispatched && !transactionInput.DispatchPending());
    auto reply = transactionInput.Intent();
    reply.kind = ActionKind::NpcReply;
    transactionInput.ReleaseAction();
    assert(transactionInput.Released());
    const auto closed = page;
    tickConversation.Observe(closed, nowMs);
    tickConversation.Observe({}, nowMs + 100);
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
    tickConversation.Observe(page, nowMs);
    assert(tickConversation.window == "0xab");
    auto reopened = page;
    reopened["dialog_address"] = "0xac";
    reopened["focused_window"]["address"] = "0xac";
    assert(Resolve(reply, scene, reopened, tickConversation, target));
    auto replaced = tickConversation;
    replaced.Observe(reopened, nowMs + 1);
    assert(replaced.owner.empty());
    auto dismissed = tickConversation;
    dismissed.Observe({}, nowMs + 1);
    assert(!dismissed.owner.empty());
    dismissed.Observe(closed, nowMs + 2);
    assert(dismissed.owner.empty());
    // Even if the allocator reuses the same CUITalk address after a close.
    dismissed.Observe(page, nowMs + 3);
    assert(Resolve(reply, scene, page, dismissed, target));
    auto expired = waiting;
    expired.Observe(page, waiting.deadline);
    assert(expired.owner.empty());
    expired = tickConversation;
    expired.Observe(page, tickConversation.deadline);
    assert(expired.owner.empty());
    auto registered = page;
    registered["registered_talk_count"] = 1;
    registered["registered_talk_dialog_open"] = true;
    registered["script_dialog_open"] = false;
    assert(!Resolve(reply, scene, registered, tickConversation, target));
    auto wrong = reply;
    wrong.sessionId = "other";
    assert(Resolve(wrong, scene, page, tickConversation, target));
    wrong = reply;
    wrong.npcYes = true;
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
    assert(Resolve(talk, scene, page, {talk, nowMs}, tickNpcTarget));
    assert(!Resolve(talk, scene, page, {}, tickNpcTarget));
    transactionInput.SetIntent(talk, 10);
    assert(!DeliverTickNpc());
    assert(refs == 1 && talks == 1 && !tickNpcInvoking);
    assert(transactionInput.Intent().kind == ActionKind::NpcReply && transactionInput.Result().dispatched);
    transactionInput.ReleaseAction();
    page = {};
    ReleaseTickNpcButton(nowMs + 49);
    assert(clicks.size() == 3);
    ReleaseTickNpcButton(nowMs + 50);
    ReleaseTickNpcButton(nowMs + 100);
    assert(!tickReplyRelease.window && clicks == std::vector<int>({0, 0, 1, 2}));
}
