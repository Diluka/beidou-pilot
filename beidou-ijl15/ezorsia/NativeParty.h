// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"
#include "NativePartyFacts.h"
#include <sstream>

namespace BeiDouBridge {
namespace NativeParty {

// Match bot/lib/config.lua: missing keys default on; the last exact key wins.
inline const char* ManagementError(std::istream& config) {
    bool enabled = true;
    for (std::string line; std::getline(config, line);) {
        if (line.rfind("manage_party=", 0) != 0) continue;
        if (line.back() == '\r') line.pop_back();
        enabled = line == "manage_party=1";
    }
    if (config.bad() || !config.eof()) return "management_unavailable";
    return enabled ? nullptr : "management_disabled";
}

// Resolve a CID again at dispatch. The Web/CLI request never contains a player name.
struct Request {
    std::string instance, run, requestId, action;
    std::uint32_t character = 0, target = 0;
    std::uint64_t scene = 0, generation = 0, deadline = 0;

    bool Parse(const std::string& text) {
        std::istringstream input(text);
        std::string version, extra;
        return (input >> version >> instance >> run >> character >> scene >> generation >> requestId >> deadline
                >> action >> target)
               && !(input >> extra) && version == "1" && requestId.size() == 32
               && requestId.find_first_not_of("0123456789abcdef") == std::string::npos
               && (action == "invite" || action == "leave" || action == "disband");
    }

    const char* Check(const MapleControl::State& state, const NativePartyFacts::State& party,
                      const std::string& currentRun, std::uint64_t now, std::string& name) const {
        if (now >= deadline || deadline - now > 3000) return "expired";
        if (!state.ready || !state.characterKnown || !character || state.character.id != character
            || state.instanceId != instance || currentRun != run || state.sceneGeneration != scene
            || party.Generation() != generation)
            return "identity_changed";
        if (action != "invite") {
            if (target || !party.Joined(character) || (action == "disband") != party.IsLeader(character))
                return "party_role_changed";
            return nullptr;
        }
        if (!party.CanInvite(character)) return "invite_forbidden";
        if (!state.playersKnown || state.playersComplete != MapleControl::Fact::True || !target || target == character
            || party.Contains(target))
            return "target_unavailable";
        for (const auto& player : state.players) {
            if (!player.characterIdKnown || player.characterId != target) continue;
            if (!name.empty() || player.name.empty()) return "target_unavailable";
            name = player.name;
        }
        return name.empty() ? "target_unavailable" : nullptr;
    }
};

void OnPacket(const unsigned char* data, std::size_t size);
void Tick(const MapleControl::State& state, const std::string& directory, const std::string& run, std::uint64_t now);
MapleControl::Value Character(std::uint32_t cid);
std::uint64_t Generation();
const MapleControl::Value& Receipt();

} // namespace NativeParty
} // namespace BeiDouBridge
