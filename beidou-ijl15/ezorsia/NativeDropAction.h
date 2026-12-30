// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"

namespace BeiDouBridge {
namespace NativeDropAction {
using MapleControl::Item;
using MapleControl::State;

// V17 0x4F5697(1) opens a blocking notice before returning false at either
// check (0x4F56AA, 0x4F56C3). Neither is the one-time action at user+0x574.
// Only predict when it is safe to ask; the original gate still decides.
template <class Read> MapleControl::Fact ReadGate(std::uintptr_t user, const Read& read) {
    using MapleControl::Fact;
    std::uint32_t busy = 0, pose = 0;
    if (!user || !read(user + 0x56C, busy) || !read(user + 0x570, pose)) return Fact::Unknown;
    return static_cast<std::int32_t>(busy) > 0 || (pose & ~1u) == 0x12 ? Fact::False : Fact::True;
}

// Only ordinary potion/food and material stacks. In particular, rechargeable
// ammunition can drop the whole stack even when the requested count is smaller.
inline bool Supported(const Item& item) {
    const auto group = item.itemId / 10000;
    return item.slot > 0 && item.quantityKnown && item.quantity > 0 && item.quantity <= INT16_MAX && item.stackObject
           && ((item.inventoryType == 2 && group >= 200 && group <= 202)
               || (item.inventoryType == 4 && group >= 400 && group <= 402));
}

// Only a reference from this observation can be admitted. Never deserialize
// Lua-supplied addresses. The actual object stays private to the update thread.
inline std::string Reference(const std::string& instance, const std::string& run, std::uint32_t character,
                             std::uint64_t scene, std::uint64_t sequence, const Item& item) {
    if (!Supported(item) || instance.empty() || run.empty() || !character || !scene || !sequence) return {};
    return "drop1|" + instance + '|' + run + '|' + std::to_string(character) + '|' + std::to_string(scene) + '|'
           + std::to_string(sequence) + '|' + std::to_string(item.inventoryType) + '|' + std::to_string(item.slot) + '|'
           + std::to_string(item.itemId) + '|' + std::to_string(item.quantity);
}

struct Request {
    Item source;
    int count = 0;
    std::uint64_t deadlineMs = 0;
};

inline const char* Admit(const State& state, const std::string& run, const MapleControl::Action& action,
                         std::uint64_t now, Request& request) {
    if (!state.inventoryKnown || action.dropReference.empty()) return "drop_reference_invalid";
    for (const auto& item : state.inventory) {
        if (action.dropReference
            != Reference(state.instanceId, run, state.character.id, state.sceneGeneration, state.sequence, item))
            continue;
        if (!action.dropCount || action.dropCount > static_cast<std::uint32_t>(item.quantity))
            return "drop_quantity_invalid";
        request = {item, static_cast<int>(action.dropCount), now + 5000};
        return nullptr;
    }
    return "drop_reference_invalid";
}

// An input release (including script cancellation) is not an inventory receipt.
// Retain the guard until a fresh inventory shows both expected decrements.
struct Pending {
    std::uint32_t character = 0;
    Item source;
    int remaining = 0;
    int totalRemaining = 0;

    const char* Prepare(const State& state, const Request& request, std::uint64_t now) {
        if (character) return "drop_confirmation_pending";
        if (now >= request.deadlineMs) return "drop_request_expired";
        if (!state.ready || !state.characterKnown || !state.character.known[6] || state.character.values[6] == 0
            || state.onGround != MapleControl::Fact::True || state.actionIdle != MapleControl::Fact::True
            || !state.inventoryKnown)
            return "drop_state_unavailable";
        const auto& expected = request.source;
        int total = 0;
        bool matched = false;
        for (const auto& item : state.inventory) {
            if (item.inventoryType != expected.inventoryType || item.itemId != expected.itemId) continue;
            if (!Supported(item)) return "drop_inventory_unavailable";
            total += item.quantity;
            if (item.slot == expected.slot && item.quantity == expected.quantity
                && item.stackObject == expected.stackObject)
                matched = true;
        }
        if (!matched) return "drop_source_changed";
        character = state.character.id;
        source = expected;
        remaining = expected.quantity - request.count;
        totalRemaining = total - request.count;
        return nullptr;
    }

    void Observe(const State& state) {
        if (!character || !state.ready || !state.characterKnown || state.character.id != character
            || !state.inventoryKnown)
            return;
        int slot = 0, total = 0;
        for (const auto& item : state.inventory) {
            if (item.inventoryType != source.inventoryType) continue;
            if (item.slot == source.slot && item.itemId != source.itemId) return;
            if (item.itemId != source.itemId) continue;
            if (!Supported(item)) return;
            if (item.slot == source.slot) slot = item.quantity;
            total += item.quantity;
        }
        if (slot == remaining && total == totalRemaining) *this = {};
    }
};
}
}
