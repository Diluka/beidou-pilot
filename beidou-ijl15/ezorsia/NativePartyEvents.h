// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <deque>
#include <utility>

namespace BeiDouBridge {
namespace NativePartyEvents {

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

    std::uint64_t generation = 0, sequence = 0, wrong = 0;
    bool clear = false;
    std::deque<Pickup> pickups;

public:
    Verdict CurrentVerdict() const { return {generation, wrong, clear}; }

    void Bind(std::uint64_t scene) {
        if (scene == generation) return;
        generation = scene;
        sequence = wrong = 0;
        clear = false;
        pickups.clear();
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
        return Value::Object({{"clear", clear}, {"wrong", wrong}, {"pickups", std::move(rows)}});
    }
};

void OnPacket(const unsigned char* data, std::size_t size);

} // namespace NativePartyEvents
} // namespace BeiDouBridge
