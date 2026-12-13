// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeShopActionProtocol.h"
#include "NativeShopLifecycleProtocol.h"
#include "NativeTickInput.h"
#include "NpcTalkProtocol.h"

#include <cassert>
#include <string>
#include <vector>

static void TickShopContract() {
    using namespace BeiDouBridge;
    using namespace BeiDouBridge::NativeShopAction;
    MapleControl::Action buy;
    buy.kind = MapleControl::ActionKind::ShopTrade;
    buy.sessionId = "manager";
    buy.itemId = 2060000;
    buy.shop.windowRef = "0x123abc:0x0:0xffffffff";
    buy.shop.npc = 2100004;
    buy.shop.count = 1000;
    buy.shop.price = 1;
    buy.shop.buyTab = 1;
    Request request;
    assert(TickRequest(buy, request) && request.direction == Direction::Buy && request.target == 0);
    assert(request.window == 0x123abc && request.windowTokenA == 0 && request.windowTokenB == UINT32_MAX);
    assert(request.npc == 2100004 && request.item == 2060000 && request.count == 1000 && request.buyTab == 1);
    assert(request.price == 1 && request.workflowToken.empty());
    MapleControl::State state;
    assert(!TickInventoryMatches(request, state, 1000));
    state.inventoryKnown = true;
    assert(TickInventoryMatches(request, state, 1000) && !TickInventoryMatches(request, state, 999));
    request.price = INT32_MAX;
    assert(!TickInventoryMatches(request, state, UINT32_MAX));
    for (const auto* invalid : {"0x0:0x1:0x2", "0x100000000:0x1:0x2", "0x1:0x2:0x3 ", "0x1:0x2", "1:2:3",
                                "0x1:0x2:-0x3", "0x1:0x2:0x3:0x4"}) {
        auto malformed = buy;
        malformed.shop.windowRef = invalid;
        assert(!TickRequest(malformed, request));
    }
    for (auto item : {1000000u, 2070000u, 2330000u, 3000000u, 4000000u, 5000000u}) {
        auto unsupported = buy;
        unsupported.itemId = item;
        assert(!TickRequest(unsupported, request));
    }
    auto changed = buy;
    changed.shop.target = 4096;
    assert(!TickRequest(changed, request));
    changed = buy;
    changed.shop.buyTab = 2;
    assert(!TickRequest(changed, request));
    changed = buy;
    changed.shop.price = 0;
    assert(!TickRequest(changed, request));
    changed.shop.price = UINT32_MAX;
    assert(!TickRequest(changed, request));
    auto sale = buy;
    sale.itemId = 4000000;
    sale.shop.selling = true;
    sale.shop.buyTab = 0;
    sale.shop.count = 200;
    sale.shop.price = 600;
    assert(!TickRequest(sale, request));
    sale.shop.target = 3;
    assert(TickRequest(sale, request) && request.direction == Direction::Sell);
    state.inventory = {{4, 2, 4000000, 200, true}, {2, 3, 2000000, 1, true}, {4, 3, 4000000, 200, true}};
    assert(TickInventoryMatches(request, state, 0));
    assert(!ExceedsProceedsLimit(request, 3) && ExceedsProceedsLimit(request, 4));
    for (auto invalid : {199, 201}) {
        state.inventory.back().quantity = invalid;
        assert(!TickInventoryMatches(request, state, 0));
    }
    state.inventory.back().quantity = 200;
    state.inventory.back().quantityKnown = false;
    assert(!TickInventoryMatches(request, state, 0));
    state.inventory.back().quantityKnown = true;
    state.inventory.back().itemId = 4000001;
    assert(!TickInventoryMatches(request, state, 0));
    state.inventory.back().itemId = 4000000;
    state.inventory.push_back({4, 3, 4000000, 200, true});
    assert(!TickInventoryMatches(request, state, 0));
    sale.itemId = 1060013;
    sale.shop.count = 1;
    assert(!TickRequest(sale, request));
    sale.shop.subjectFingerprint = std::string(32, 'a');
    sale.shop.dominatorSlot = -6;
    assert(!TickRequest(sale, request));
    sale.shop.dominatorFingerprint = std::string(32, 'b');
    assert(TickRequest(sale, request) && request.EquipmentGuarded());
    assert(request.dominatorSlot == -6 && request.subjectFingerprint == sale.shop.subjectFingerprint
           && request.dominatorFingerprint == sale.shop.dominatorFingerprint);
    sale.shop.count = 2;
    assert(!TickRequest(sale, request));

    NativeTickAction input;
    assert(input.OneShot(buy.kind) && input.SetIntent(buy, 7) && input.DispatchPending());
    assert(input.TakeDispatch(1).shop == buy.shop && !input.DispatchPending());
    // A rejected intent was consumed, but the native transaction has not been invoked.
    input.result.reason = "shop_sell_proceeds_limit";
    input.result.effect = "rejected";
    assert(!input.Result().dispatched && input.Result().shopQuote == 0);
    assert(!input.SetIntent(buy, 7) && !input.DispatchPending());
    input.ReleaseAction();
    assert(input.Released() && input.SetIntent(buy, 7));
    input.TakeDispatch(2);
    input.result.shopQuote = 1;
    input.result.dispatched = true;
    assert(input.Result().dispatched && input.Result().shopQuote == 1 && input.Result().effect == "unknown");
    changed = buy;
    changed.shop.target = 1;
    assert(!input.SameIntent(buy, changed));
    changed = buy;
    changed.sessionId = "other";
    assert(!input.SetIntent(changed, 7) && input.Result().sessionId == "manager");
    input.RepeatDue(3000, {}, true);
    assert(!input.DispatchPending());
    input.ReleaseAction();
    assert(!input.Result().dispatched && input.Result().shopQuote == 0);
    assert(input.SetIntent(buy, 7) && input.DispatchPending());
    input.ReleaseAction();
    assert(!input.DispatchPending() && input.Released());
}

int main() {
    using namespace BeiDouBridge;
    TickShopContract();
    const std::string requestId = "2a06d6274c314252b87a80dc50cd058a";
    const std::string token = "0123456789abcdef0123456789abcdef";
    const std::string fields = " instance run " + requestId + " 17 7 100 11 12 1032001 0 2000000 3 2 100 0";

    NativeShopAction::Request v2;
    assert(NativeShopAction::Parse("2" + fields + " 2000", v2));
    assert(v2.workflowToken.empty());

    NativeShopAction::Request v3;
    assert(NativeShopAction::Parse("3" + fields + " - 0 - 2000", v3));
    assert(v3.workflowToken.empty());

    NativeShopAction::Request v4;
    assert(NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + token, v4));
    assert(v4.workflowToken == token);
    assert(v4.instance == v3.instance && v4.run == v3.run && v4.requestId == v3.requestId);
    assert(v4.scene == v3.scene && v4.character == v3.character && v4.window == v3.window);
    assert(v4.windowTokenA == v3.windowTokenA && v4.windowTokenB == v3.windowTokenB && v4.npc == v3.npc);
    assert(v4.direction == v3.direction && v4.item == v3.item && v4.target == v3.target && v4.count == v3.count);
    assert(v4.price == v3.price && v4.buyTab == v3.buyTab && v4.deadlineMs == v3.deadlineMs);
    assert(v4.subjectFingerprint == v3.subjectFingerprint && v4.dominatorSlot == v3.dominatorSlot);
    assert(v4.dominatorFingerprint == v3.dominatorFingerprint);
    std::vector<unsigned char> v3Payload, v4Payload;
    assert(NativeShopAction::Payload(v3, v3Payload) && NativeShopAction::Payload(v4, v4Payload));
    assert(v3Payload == v4Payload);

    NativeShopAction::Request invalid;
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000", invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + std::string(31, 'a'), invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + std::string(32, 'A'), invalid));
    assert(!NativeShopAction::Parse("4" + fields + " - 0 - 2000 " + token + " extra", invalid));
    assert(!NativeShopAction::Parse("3" + fields + " - 0 - 2000 " + token, invalid));
    assert(!NativeShopAction::Parse("2" + fields + " 2000 " + token, invalid));

    const std::string sell = " instance run " + requestId + " 17 7 100 11 12 1032001 1 1000000 3 1";
    assert(!NativeShopAction::Parse("2" + sell + " 100 0 2000", invalid));
    assert(NativeShopAction::Parse("2" + sell + " 0 0 2000", invalid));

    NativeShopAction::RequestGuard guard;
    assert(guard.Consume(v4.requestId));
    assert(!guard.Consume(v4.requestId));

    const std::string lifecycle = " instance run " + requestId + " 17 7 0 1 2 0 0 0 0 2000";
    NativeShopLifecycle::Request lifecycleRequest;
    assert(NativeShopLifecycle::Parse("2" + lifecycle + " " + token, lifecycleRequest));
    assert(lifecycleRequest.workflowToken == token);
    assert(!NativeShopLifecycle::Parse("4" + lifecycle + " " + token, lifecycleRequest));

    const std::string talk = " instance run 364 " + requestId + " 2000 17 7 1000000002 1032001 -7 -77";
    NpcTalk::Request talkRequest;
    assert(NpcTalk::Parse("2" + talk + " " + token, talkRequest));
    assert(talkRequest.workflowToken == token);
    assert(!NpcTalk::Parse("4" + talk + " " + token, talkRequest));
}
