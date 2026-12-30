// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeDropAction.h"
#include "NativeObservation.h"
#include "NativeTickInput.h"

#include <cassert>
#include <string>

int main(int argc, char** argv) {
    using namespace BeiDouBridge::NativeDropAction;
    using MapleControl::Fact;
    assert(argc == 2);
    const std::string root = argv[1];
    std::uint32_t busy = 1, pose = 4;
    const auto read = [&](std::uintptr_t address, std::uint32_t& value) {
        if (address == 0x156C)
            value = busy;
        else if (address == 0x1570)
            value = pose;
        else
            return false;
        return true;
    };
    assert(ReadGate(0, read) == Fact::Unknown && ReadGate(0x2000, read) == Fact::Unknown);
    assert(ReadGate(0x1000, read) == Fact::False);
    busy = 0;
    assert(ReadGate(0x1000, read) == Fact::True);
    for (auto direction : {0u, 1u}) {
        pose = 0x12 | direction;
        assert(ReadGate(0x1000, read) == Fact::False);
        pose = 4 | direction;
        assert(ReadGate(0x1000, read) == Fact::True);
    }
    busy = UINT32_MAX; // Signed comparison in the original gate.
    assert(ReadGate(0x1000, read) == Fact::True);

    const Item pass{4, 2, 4001008, 1, true, 304};
    const Item potion{2, 2, 2000002, 8, true, 305};
    assert(NativeObservation::DropAllowed(root, pass));
    assert(NativeObservation::DropAllowed(root, potion));
    assert(!NativeObservation::DropAllowed("", pass));
    for (unsigned id = 4002000; id <= 4002006; ++id)
        assert(!NativeObservation::DropAllowed(root, {4, 2, id, 1, true, 307}));
    for (auto item :
         {Item{1, 1, 1302008, 1, true, 300}, Item{5, 1, 5000001, 1, true, 301}, Item{2, 1, 2070000, 3, true, 302},
          Item{2, 1, 2330000, 5, true, 303}, Item{2, 1, 4001008, 1, true, 306}, Item{4, -1, 4001008, 1, true, 307},
          Item{4, 1, 4001008, 1, false, 308}, Item{4, 1, 4001008, 1, true, 0}})
        assert(Reference("client", "run", 42, 7, 9, item).empty());

    State state;
    state.instanceId = "client";
    state.characterKnown = state.ready = state.inventoryKnown = state.character.known[6] = true;
    state.character.values[6] = 500;
    state.character.id = 42;
    state.sceneGeneration = 7;
    state.sequence = 9;
    state.onGround = state.actionIdle = Fact::True;
    state.inventory = {pass, potion, {2, 3, 2000002, 7, true, 311}};
    MapleControl::Action action;
    action.kind = MapleControl::ActionKind::DropItem;
    action.sessionId = "first";
    action.dropReference = Reference("client", "run", 42, 7, 9, potion);
    Request request;
    for (const auto count : {0u, 9u, UINT32_MAX}) {
        action.dropCount = count;
        assert(Admit(state, "run", action, 1, request));
    }
    action.dropCount = 3;
    assert(Admit(state, "another", action, 1, request));
    auto stale = state;
    ++stale.sequence;
    assert(Admit(stale, "run", action, 1, request));
    stale = state;
    ++stale.sceneGeneration;
    assert(Admit(stale, "run", action, 1, request));
    stale = state;
    ++stale.character.id;
    assert(Admit(stale, "run", action, 1, request));
    assert(!Admit(state, "run", action, 1, request));
    assert(request.source.stackObject == potion.stackObject && request.count == 3);
    Pending pending;
    const auto reject = [&](const State& changed) {
        assert(pending.Prepare(changed, request, 2));
        assert(!pending.character);
    };
    assert(pending.Prepare(state, request, request.deadlineMs));
    stale = state;
    stale.onGround = Fact::Unknown;
    reject(stale);
    stale = state;
    stale.actionIdle = Fact::False;
    reject(stale);
    stale = state;
    stale.inventoryKnown = false;
    reject(stale);
    stale = state;
    ++stale.inventory[1].stackObject;
    reject(stale);
    stale = state;
    --stale.inventory[1].quantity;
    reject(stale);
    stale = state;
    ++stale.inventory[1].itemId;
    reject(stale);

    // Reentry during the gate or the subsequent identity refresh retires only this attempt.
    for (const bool gateReturnedInFrame : {false, true}) {
        BeiDouBridge::NativeTickAction interrupted;
        assert(interrupted.SetIntent(action, 1));
        const auto revision = interrupted.IntentRevision();
        assert(!interrupted.CheckDropGate(revision, false));
        assert(interrupted.DispatchPending() && interrupted.Result().reason == "native_input_held");
        interrupted.TakeDispatch(2);
        if (gateReturnedInFrame) assert(interrupted.CheckDropGate(revision, true));
        assert(!interrupted.CheckDropGate(revision, false));
        const auto receipt = interrupted.Result();
        assert(receipt.sessionId == action.sessionId && !receipt.dispatched && receipt.effect == "rejected"
               && receipt.reason == "drop_gate_interrupted");
        assert(!interrupted.DispatchPending() && !interrupted.CheckDropGate(revision, true));
        assert(!interrupted.SetIntent(action, 1) && !interrupted.DispatchPending());
    }

    BeiDouBridge::NativeTickAction other;
    MapleControl::Action talk;
    talk.kind = MapleControl::ActionKind::NpcTalk;
    assert(other.SetIntent(talk, 1));
    other.TakeDispatch(1);
    assert(!other.CheckDropGate(other.IntentRevision(), false) && other.Result().reason == "native_input_held");

    BeiDouBridge::NativeTickAction input;
    assert(input.SetIntent(action, 1));
    const auto retired = input.IntentRevision();
    input.TakeDispatch(1);
    input.ReleaseAction();
    assert(!input.CheckDropGate(retired, false) && input.Result().reason == "native_input_cleared");
    assert(input.SetIntent(action, 1)); // Even the same session and slot now have a different revision.
    input.TakeDispatch(2);
    assert(!input.CheckDropGate(retired, false) && input.Result().reason == "native_input_held");
    assert(input.CheckDropGate(input.IntentRevision(), true));
    assert(!input.Result().dispatched); // A consumed intent can still fail the native gate.
    assert(!pending.Prepare(state, request, 2));
    input.result.dispatched = true;
    input.result.reason = "drop_item_dispatched";
    assert(!input.CheckDropGate(input.IntentRevision(), false));
    assert(input.Result().dispatched && input.Result().effect == "unknown"
           && input.Result().reason == "drop_item_dispatched");
    input.ReleaseAction();
    pending.Observe(state);
    assert(pending.Prepare(state, request, 3)); // Cancellation did not undo the dispatched move.
    stale = state;
    stale.inventory[1].quantity = 5;
    stale.inventory[2].quantity = 10;
    pending.Observe(stale); // Same total, moved to another stack.
    assert(pending.character == 42);
    state.inventory[1].quantity = 5;
    pending.Observe(state);
    assert(!pending.character);
    assert(Admit(state, "run", action, 4, request));

    action.dropReference = Reference("client", "run", 42, 7, 9, pass);
    action.dropCount = 1;
    assert(!Admit(state, "run", action, 5, request));
    assert(!pending.Prepare(state, request, 6));
    state.inventory.erase(state.inventory.begin());
    state.inventoryKnown = false;
    pending.Observe(state);
    assert(pending.character == 42);
    state.inventoryKnown = true;
    pending.Observe(state);
    assert(!pending.character);
}
