// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeShopActionProtocol.h"
#include "NativeTickInput.h"

#include <cassert>
#include <string>
#include <vector>

static void IncompatibleEquipmentContract() {
    using BeiDouBridge::NativeShopAction::IncompatibleEquipment;
    MapleControl::Character actor;
    BeiDouBridge::NativeEquipment::Instance gear;
    actor.values[1] = 411;
    assert(!IncompatibleEquipment(actor, gear, 4));
    actor.known[1] = true;
    assert(IncompatibleEquipment(actor, gear, 4));
    for (auto mask : {-1, 0, 8, 9, 31, 32, 255}) assert(!IncompatibleEquipment(actor, gear, mask));
    for (auto job : {0, 101, 199, 523, 1000, 1100, 2100}) {
        actor.values[1] = job;
        assert(!IncompatibleEquipment(actor, gear, 4));
    }
    for (auto job : {100, 232, 312, 422, 522}) {
        actor.values[1] = job;
        const auto mask = 1 << (job / 100 - 1);
        assert(!IncompatibleEquipment(actor, gear, mask));
        assert(IncompatibleEquipment(actor, gear, 31 ^ mask));
    }
    gear.serial = 1;
    assert(!IncompatibleEquipment(actor, gear, 4));
    gear.serial = 0;
    gear.upgradeCount = 1;
    assert(!IncompatibleEquipment(actor, gear, 4));
}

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
    assert(request.price == 1);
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
    for (auto item : {1000000u, 2070000u, 2330000u, 3000000u, 3010019u, 4000000u, 5000000u}) {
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
    sale.itemId = 3010019;
    assert(!TickRequest(sale, request));
    sale.shop.count = 1;
    assert(TickRequest(sale, request));
    state.inventory = {{3, 3, 3010019, 1, true}};
    assert(TickInventoryMatches(request, state, 0));
    state.inventory[0].quantity = 2;
    assert(!TickInventoryMatches(request, state, 0));
    sale.itemId = 3990019;
    assert(!TickRequest(sale, request));
    sale.itemId = 1060013;
    assert(!TickRequest(sale, request));
    sale.shop.subjectFingerprint = std::string(32, 'a');
    assert(!TickRequest(sale, request));
    auto incompatible = sale;
    incompatible.shop.incompatible = true;
    assert(!(sale.shop == incompatible.shop));
    assert(TickRequest(incompatible, request) && request.EquipmentGuarded() && request.incompatible);
    std::vector<unsigned char> payload;
    assert(Payload(request, payload));
    const auto capture = [&](std::int32_t slot, std::uint32_t& item, std::string& fingerprint) {
        assert(slot == 3);
        item = sale.itemId;
        fingerprint = sale.shop.subjectFingerprint;
        return true;
    };
    assert(MatchEquipmentGuard(request, capture) == EquipmentGuardResult::Match);
    request.subjectFingerprint[0] = 'b';
    assert(MatchEquipmentGuard(request, capture) == EquipmentGuardResult::SubjectChanged);
    incompatible.shop.subjectFingerprint.clear();
    assert(!TickRequest(incompatible, request));
    sale.shop.dominatorSlot = -6;
    assert(!TickRequest(sale, request));
    sale.shop.dominatorFingerprint = std::string(32, 'b');
    assert(TickRequest(sale, request) && request.EquipmentGuarded());
    assert(request.dominatorSlot == -6 && request.subjectFingerprint == sale.shop.subjectFingerprint
           && request.dominatorFingerprint == sale.shop.dominatorFingerprint);
    incompatible = sale;
    incompatible.shop.incompatible = true;
    assert(!TickRequest(incompatible, request));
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
    IncompatibleEquipmentContract();
    const std::string requestId = "2a06d6274c314252b87a80dc50cd058a";
    const std::string fields = " instance run " + requestId + " 17 7 100 11 12 1032001 0 2000000 3 2 100 0";

    NativeShopAction::Request v2;
    assert(NativeShopAction::Parse("2" + fields + " 2000", v2));

    NativeShopAction::Request v3;
    assert(NativeShopAction::Parse("3" + fields + " - 0 - 2000", v3));
    assert(v3.instance == "instance" && v3.run == "run" && v3.requestId == requestId);
    assert(v3.scene == 17 && v3.character == 7 && v3.window == 100);
    assert(v3.windowTokenA == 11 && v3.windowTokenB == 12 && v3.npc == 1032001);
    assert(v3.direction == NativeShopAction::Direction::Buy && v3.item == 2000000 && v3.target == 3 && v3.count == 2);
    assert(v3.price == 100 && v3.buyTab == 0 && v3.deadlineMs == 2000 && !v3.EquipmentGuarded());
    std::vector<unsigned char> v2Payload, v3Payload;
    assert(NativeShopAction::Payload(v2, v2Payload) && NativeShopAction::Payload(v3, v3Payload));
    assert(v2Payload == v3Payload);

    NativeShopAction::Request invalid;
    assert(!NativeShopAction::Parse("3" + fields + " - 0 - 2000 extra", invalid));
    assert(!NativeShopAction::Parse("2" + fields + " 2000 extra", invalid));

    const std::string sell = " instance run " + requestId + " 17 7 100 11 12 1032001 1 1000000 3 1";
    assert(!NativeShopAction::Parse("3" + sell + " 100 0 " + std::string(32, 'a') + " 0 - 2000", invalid));
    assert(!NativeShopAction::Parse("2" + sell + " 100 0 2000", invalid));
    assert(NativeShopAction::Parse("2" + sell + " 0 0 2000", invalid));

    NativeShopAction::RequestGuard guard;
    assert(guard.Consume(v3.requestId));
    assert(!guard.Consume(v2.requestId));
}
