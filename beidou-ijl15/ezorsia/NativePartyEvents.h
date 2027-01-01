// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <deque>
#include <map>
#include <utility>

namespace BeiDouBridge {
namespace NativePartyEvents {

// Field, local user, character data, map ID and character ID at receipt.
using Scene = std::array<std::uint32_t, 5>;

struct Verdict {
    std::uint64_t generation = 0, wrong = 0;
    bool clear = false;

    bool NewSince(const Verdict& before) const {
        return generation && generation == before.generation && (wrong > before.wrong || (clear && !before.clear));
    }
};

class State {
    struct Pickup {
        std::uint64_t sequence;
        std::uint32_t object, character;
        bool pet;
    };

    struct Reactor {
        std::uint32_t templateId;
        std::int16_t x, y;
        unsigned char state;
        bool departed;
    };

    std::uint64_t generation = 0, sequence = 0, wrong = 0;
    bool clear = false;
    std::deque<Pickup> pickups;
    Scene boundScene{}, reactorScene{};
    std::map<std::uint32_t, Reactor> reactors;

public:
    Verdict CurrentVerdict() const { return {generation, wrong, clear}; }

    void Bind(std::uint64_t scene, Scene identity = {}) {
        if (scene == generation) return;
        // Initial placement can precede the first ready tick. Only carry unpublished
        // observations forward, and only to the exact native scene that received them.
        if ((generation && reactorScene == boundScene) || (scene && reactorScene != identity)) reactors.clear();
        boundScene = identity;
        generation = scene;
        sequence = wrong = 0;
        clear = false;
        pickups.clear();
    }

    // PacketCreator.spawnReactor / triggerReactor / destroyReactor. A departure
    // also occurs on leaving visibility range; preserve its state, not a verdict.
    void ObserveReactors(const unsigned char* data, std::size_t size, Scene (*liveScene)()) {
        if (size < 2) return;
        if (data[0] == 0x7D && data[1] == 0) { // SET_FIELD, even when a map is re-entered between ticks
            reactors.clear();
            return;
        }
        const bool spawn = data[0] == 0x17, hit = data[0] == 0x15;
        if (data[1] != 1 || (!spawn && !hit && data[0] != 0x18)) return;
        const auto live = liveScene();
        if (live != reactorScene) {
            reactors.clear();
            reactorScene = live;
        }
        if (!live[0]) return;
        if (size != (spawn ? 18u : hit ? 15u : 11u)) {
            reactors.clear();
            return;
        }
        std::uint32_t object;
        std::memcpy(&object, data + 2, sizeof(object));
        if (!object || object > 0x7fffffff) return;
        if (spawn) {
            std::uint32_t id;
            std::memcpy(&id, data + 6, sizeof(id));
            if (!id || id > 0x7fffffff || data[15] || data[16] || data[17]) {
                reactors.erase(object);
                return;
            }
            reactors[object] = {id, 0, 0, 0, false};
        }
        const auto entry = reactors.find(object);
        if (entry == reactors.end()) return; // Only a spawn identifies the template.
        auto& row = entry->second;
        if (hit && row.departed) return;
        const auto* state = data + (spawn ? 10 : 6);
        row.state = *state;
        std::memcpy(&row.x, state + 1, sizeof(row.x));
        std::memcpy(&row.y, state + 3, sizeof(row.y));
        row.departed = !spawn && !hit;
    }

    // BeiDou 1.12 PacketCreator.showEffect and Character.pickupItem. Check live
    // identity only for relevant packets, before retaining any scene facts.
    void Observe(const unsigned char* data, std::size_t size, bool (*sameScene)()) {
        if (!generation || size < 5) return;
        if (data[0] == 0x8A && data[1] == 0 && data[2] == 3) {
            if (data[4] != 0 || size != 5u + data[3] || !sameScene()) return;
            const auto matches = [data](const char* path) {
                return std::strlen(path) == data[3] && std::memcmp(data + 5, path, data[3]) == 0;
            };
            if (matches("quest/party/clear")) clear = true;
            // Distinct checks can produce byte-identical wrong effects.
            if (matches("quest/party/wrong_kor")) ++wrong;
            return;
        }
        if (data[0] != 0x0D || data[1] != 1) return;
        const bool pet = data[2] == 5;
        if (pet) {
            if (size != 12 || data[11] >= 3) return;
        } else if (data[2] != 2 || size != 11) {
            return;
        }
        std::uint32_t object, character;
        std::memcpy(&object, data + 3, sizeof(object));
        std::memcpy(&character, data + 7, sizeof(character));
        if (!object || object > 0x7fffffff || !character || character > 0x7fffffff || !sameScene()) return;
        for (const auto& pickup : pickups)
            if (pickup.object == object) return;
        if (pickups.size() == 32) pickups.pop_front();
        pickups.push_back({++sequence, object, character, pet});
    }

    MapleControl::Value Snapshot() const {
        using MapleControl::Value;
        if (!generation) return {};
        auto rows = Value::Array();
        for (const auto& pickup : pickups)
            rows.Add(Value::Object({{"seq", pickup.sequence},
                                    {"object_id", pickup.object},
                                    {"character_id", pickup.character},
                                    {"pet", pickup.pet}}));
        auto result = Value::Object({{"clear", clear}, {"wrong", wrong}, {"pickups", std::move(rows)}});
        if (!reactors.empty() && reactorScene == boundScene) {
            auto visible = Value::Array(), departures = Value::Array();
            for (const auto& entry : reactors) {
                const auto& row = entry.second;
                (row.departed ? departures : visible)
                    .Add(Value::Object({{"object_id", entry.first},
                                        {"template_id", row.templateId},
                                        {"x", row.x},
                                        {"y", row.y},
                                        {"state", row.state}}));
            }
            result["reactors"] = std::move(visible);
            result["reactor_departures"] = std::move(departures);
        }
        return result;
    }
};

void OnPacket(const unsigned char* data, std::size_t size);

} // namespace NativePartyEvents
} // namespace BeiDouBridge
