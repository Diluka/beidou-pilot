// SPDX-License-Identifier: AGPL-3.0-or-later
// Exercise production shop admission through the final callback, without invoking the client.
#include "NativeShopActionProtocol.h"
#include "NativeTickInput.h"

#include <cassert>

namespace {
using BeiDouBridge::NativeShopAction::Request;
using MapleControl::Value;

MapleControl::State live;
MapleControl::Observation observation;
BeiDouBridge::NativeTickInput tickInput;
auto& transactionInput = tickInput[MapleControl::ActionSlot::Transaction];
std::uint64_t sequence = 1, sceneGeneration = 7, clockMs = 10;
const std::string instanceId = "test", runId = "run";
bool nativeShopLaneBusy = false;
int calls = 0;
enum class Change { None, Reenter, Withdraw, Expire, Reject, TakeControl } change = Change::None;

struct NativeContext {
    std::uint32_t user = 1, field = 2, stats = 3;
};

struct {
    NativeContext native;
    std::uint32_t map = 100;
} transactionIdentity;

struct {
    bool controls = true;

    bool Controlling() const { return controls; }
} tickRuntime;

struct {
    bool Released() const { return tickInput.AllReleased(); }
} tickAdapter;

namespace NativeObservation {
MapleControl::Observation Collect(const std::string& domain) {
    assert(domain == "shop");
    return observation;
}
}
enum class NativeAutoApHash { Match, Mismatch };

NativeAutoApHash NativeAutoApExecutableMatches() {
    return NativeAutoApHash::Match;
}

const char* NativeShopFingerprintMismatch() {
    return nullptr;
}

std::uint64_t UnixMilliseconds() {
    return clockMs;
}

MapleControl::State CaptureState(NativeContext&) {
    if (change == Change::TakeControl) tickRuntime.controls = true;
    return live;
}

bool SecureInteger(std::uint32_t, std::uint32_t& amount) {
    amount = 1000;
    return true;
}

bool NativeShopInputIdle(const MapleControl::State& state) {
    return state.actionIdle == MapleControl::Fact::True;
}

bool TickTransactionIdentityMatches() {
    return true;
}

bool NativeShopEquipmentGuardMatches(const Request& request, std::uint32_t, const MapleControl::Character& actor,
                                     const char*&) {
    if (!request.incompatible) return true;
    return BeiDouBridge::NativeShopAction::IncompatibleEquipment(actor, {}, 4);
}

bool NativeShopWindowMatches(const Request& request, const char*& reason, std::uint32_t& quote, std::uint32_t&,
                             bool whole) {
    assert(nativeShopLaneBusy && whole == transactionInput.HasIntent());
    if (change == Change::Reject) {
        reason = "shop_sell_proceeds_limit";
        return false;
    }
    quote = request.direction == BeiDouBridge::NativeShopAction::Direction::Buy ? request.price : 3;
    if (request.ammoGroup) quote = 20001;
    if (BeiDouBridge::NativeShopAction::ExceedsProceedsLimit(request, quote)) {
        reason = "shop_sell_proceeds_limit";
        return false;
    }
    if (change == Change::Withdraw) transactionInput.ReleaseAction();
    if (change == Change::Reenter) ++sequence;
    if (change == Change::Expire) clockMs = request.deadlineMs;
    return true;
}

template <class BeforeSend>
bool SendNativeShop(const Request&, const char*&, std::uint32_t, const BeforeSend& beforeSend) {
    if (!beforeSend()) return false;
    if (transactionInput.HasIntent()) assert(transactionInput.Result().dispatched);
    ++calls;
    return true;
}

#include "dispatch_shop.inc"
}

int main() {
    live.characterKnown = live.ready = live.inventoryKnown = true;
    live.character.id = 42;
    live.dead = MapleControl::Fact::False;
    live.actionIdle = MapleControl::Fact::True;
    live.mapId = 100;
    MapleControl::Action order;
    order.kind = MapleControl::ActionKind::ShopTrade;
    order.itemId = 2000001;
    order.sessionId = "manager";
    order.shop.windowRef = "0x100:0xa:0x0";
    order.shop.npc = 11;
    order.shop.count = 10;
    order.shop.price = 100;
    const auto row = Value::Object(
        {{"item_id", 2000001}, {"index", 0}, {"unit_price", 100}, {"raw_price", 100}, {"bundle_quantity", 1}});
    const auto shop = Value::Object({{"open", true},
                                     {"busy", false},
                                     {"npc_id", 11},
                                     {"unavailable", Value::Array()},
                                     {"window", Value::Object({{"instance_ref", order.shop.windowRef}})},
                                     {"quantity_dialog", Value{}},
                                     {"buy_items", Value::Array({row})}});
    Request request;
    const char* reason = "";
    std::uint32_t price = 0;
    const auto attempt = [&](bool expected) {
        transactionInput.ReleaseAction();
        assert(transactionInput.SetIntent(order, 1));
        transactionInput.TakeDispatch(10);
        assert(BeiDouBridge::NativeShopAction::TickRequest(order, request));
        request.instance = instanceId;
        request.run = runId;
        request.scene = 7;
        request.character = 42;
        request.deadlineMs = 2010;
        clockMs = 10;
        const int before = calls;
        assert(DispatchNativeShop(request, true, reason, price) == expected);
        assert(calls == before + (expected ? 1 : 0));
        assert(!nativeShopLaneBusy && transactionInput.Result().dispatched == expected);
        assert(transactionInput.Result().shopQuote == (expected ? price : 0));
    };
    observation.data = shop;
    attempt(true);
    observation.data["buy_items"].Add(row);
    attempt(false);
    auto discount = row;
    discount["unit_price"] = Value{};
    observation.data["buy_items"] = Value::Array({discount});
    attempt(false);
    observation.data = shop;
    observation.data["window"]["instance_ref"] = "0x100:0xb:0x0";
    attempt(false);
    observation.data = shop;
    observation.data["busy"] = true;
    attempt(false);
    observation.data = shop;
    ++live.mapId;
    attempt(false);
    --live.mapId;
    for (auto effect : {Change::Expire, Change::Reenter, Change::Withdraw}) {
        change = effect;
        attempt(false);
    }
    change = Change::None;
    order.shop.selling = true;
    order.shop.target = 4;
    order.shop.price = 500;
    live.inventory = {{2, 4, 2000001, 10, true}};
    attempt(true);
    assert(price == 3);
    change = Change::Reject;
    attempt(false);
    assert(std::string(reason) == "shop_sell_proceeds_limit");
    change = Change::None;
    transactionInput.ReleaseAction();
    assert(!DispatchNativeShop(request, false, reason, price));
    assert(std::string(reason) == "shop_action_busy_or_scene_changed");
    tickRuntime.controls = false;
    change = Change::TakeControl;
    assert(!DispatchNativeShop(request, false, reason, price));
    assert(std::string(reason) == "shop_action_state_changed");
    change = Change::None;
    tickRuntime.controls = false;
    assert(DispatchNativeShop(request, false, reason, price));
    assert(!transactionInput.Result().dispatched && calls == 3);
    tickRuntime.controls = true;
    order.itemId = 2070006;
    order.shop.ammoGroup = true;
    order.shop.count = 1200;
    order.shop.price = 20001;
    live.inventory = {{2, 4, 2070006, 1200, true}};
    attempt(true);
    assert(price == 20001);
    // Same type, same slot but more ammunition than the original request: never sell a changed group.
    live.inventory[0].quantity = 1201;
    attempt(false);
    assert(std::string(reason) == "shop_inventory_or_wallet_changed");
    live.inventory[0].quantity = 1200;
    order.shop.price = 20000;
    attempt(false);
    assert(std::string(reason) == "shop_sell_proceeds_limit");
    order.shop.ammoGroup = false;
    order.itemId = 3010019;
    order.shop.count = 1;
    live.inventory = {{3, 4, 3010019, 1, true}};
    attempt(true);
    live.inventory[0].slot = 5;
    attempt(false);
    order.itemId = 1002121;
    order.shop.subjectFingerprint = std::string(32, 'a');
    order.shop.incompatible = true;
    live.inventory = {{1, 4, 1002121, 1, true}};
    live.character.known[1] = true;
    live.character.values[1] = 411;
    attempt(true);
    live.character.values[1] = 312;
    attempt(false);
    live.character.values[1] = 411;
    live.inventory[0].itemId = 1002122;
    attempt(false);
}
