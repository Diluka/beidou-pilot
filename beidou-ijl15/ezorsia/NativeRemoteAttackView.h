// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"
#include "NativeRemoteAttacks.h"

namespace BeiDouBridge {
namespace NativeRemoteAttacks {

// Read the retained window directly: the CLI builds a much richer per-target payload.
inline MapleControl::Observation TickView(const Window& window, const MapleControl::State& state, bool installed) {
    using MapleControl::Value;
    if (!installed) return {"unsupported", {}, "remote_attack_receive_hook_unavailable"};
    if (!window.Ready()) return {"unavailable", {}, "remote_attack_scene_unavailable"};
    auto events = Value::Array();
    for (const auto& row : window.Entries()) {
        const auto now = state.observedAtMs;
        events.Add(Value::Object({{"seq", row.sequence},
                                  {"age_ms", now >= row.observedAtMs ? Value(now - row.observedAtMs) : Value{}},
                                  {"character_id", row.attack.character ? Value(row.attack.character) : Value{}},
                                  {"parsed", row.attack.parsed}}));
    }
    auto data = Value::Object({{"map_id", state.mapId},
                               {"scene_generation", state.sceneGeneration},
                               {"first_seq", window.First()},
                               {"last_seq", window.Last()}});
    data["events"] = std::move(events);
    return {"ok", std::move(data), {}};
}

} // namespace NativeRemoteAttacks
} // namespace BeiDouBridge
