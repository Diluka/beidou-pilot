// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <utility>

namespace BeiDouBridge {
namespace NativePartyFacts {

// BeiDou 1.12 PacketCreator.getCharInfo, partyCreated, updateParty and addPartyStatus.
// Never infer membership from HP, a pending invitation or a successfully sent command.
class State {
    using Slots = std::array<std::uint32_t, 6>;
    std::uint32_t actor = 0;
    std::uint32_t party = 0;
    std::uint32_t leader = 0;
    std::uint32_t invitation = 0;
    std::uint64_t generation = 0;
    bool known = false;
    bool awaitingRoster = false;
    bool leaderOffline = false;
    const char* departure = nullptr;
    Slots members{};

    static std::uint32_t Read(const unsigned char* data) {
        std::uint32_t result;
        std::memcpy(&result, data, sizeof(result));
        return result;
    }

    void Update(bool confirmed, std::uint32_t id = 0, Slots slots = {}, std::uint32_t captain = 0) {
        awaitingRoster = false;
        if (id || !confirmed || known) invitation = 0;
        leader = captain;
        leaderOffline = false;
        departure = nullptr;
        if (known == confirmed && party == id && members == slots) return;
        known = confirmed;
        party = id;
        members = slots;
        ++generation;
    }

public:
    void Observe(const unsigned char* data, std::size_t size) {
        if (size < 2 || data[1] != 0) return;
        const unsigned code = data[0];
        data += 2;
        size -= 2;
        // The first roster on login may arrive before the next game tick. Bind to SET_FIELD's
        // character, not to the previous frame's actor. Ordinary map warps keep the same login.
        if (code == 0x7D && (size == 25 || size == 33) && !Read(data + 4) && data[8] == 0) return;
        if (code == 0x00 || code == 0x0B || code == 0x10 || code == 0x7D || code == 0x7E || code == 0x7F) {
            Update(false);
            actor = 0;
            if (code == 0x7D && size >= 33 && Read(data + 4) == 0x101 && Read(data + 20) == UINT32_MAX
                && Read(data + 24) == UINT32_MAX && data[28] == 0) {
                actor = Read(data + 29);
                awaitingRoster = actor != 0;
            }
            return;
        }
        // In 1.12 PlayerLoggedinHandler sends the LOG_ONOFF roster of a returning member
        // before enableReport. Only close this initial window; never repair a bad roster by absence.
        if (code == 0x2F && size == 1 && data[0] == 1 && awaitingRoster) {
            Update(true);
            return;
        }
        if (!actor || code != 0x3E) return;
        if (!size) return Update(false);
        const auto op = data[0];
        if (op == 4) {
            if ((known || awaitingRoster) && !party && size > 8 && size == 8u + data[5] + (data[6] << 8)
                && !data[size - 1]) {
                const auto id = Read(data + 1);
                if (id && id <= INT32_MAX) invitation = id;
            }
            return;
        }
        if (op == 0x1B && party) {
            // 1.12 broadcasts CHANGE_LEADER even when World.updateParty could not
            // transfer authority after logout. The next full roster remains authoritative.
            if (leaderOffline) return;
            const auto next = size == 6 ? Read(data + 1) : 0;
            if (!next || !Contains(next)) return Update(false);
            leader = next;
            return;
        }
        if (op != 8 && op != 7 && op != 15 && op != 12) return;
        if (size < 5) return Update(false);
        const auto id = Read(data + 1);
        if (!id || id > INT32_MAX) return Update(false);
        if (op == 8) {
            if (size != 21) return Update(false);
            return Update(true, id, Slots{{actor}}, actor);
        }
        std::size_t offset = 5;
        if (op == 12) {
            if (size < 10) return Update(false);
            if (data[9] == 0) {
                if (size != 14 || Read(data + 10) != id) return Update(false);
                Update(true);
                departure = "disband";
                return;
            }
            if (data[9] != 1 || size < 11 || data[10] > 1) return Update(false);
            offset = 11;
        }
        if (op == 12 || op == 15) {
            if (size < offset + 2) return Update(false);
            offset += 2 + data[offset] + (data[offset + 1] << 8);
        }
        // Six IDs, fixed names, jobs/levels/channels, leader, maps, and door locations.
        constexpr std::size_t rosterBytes = 6 * (4 + 13 + 3 * 4 + 4 + 16) + 4;
        if (size != offset + rosterBytes) return Update(false);
        constexpr std::size_t channels = 6 * (4 + 13 + 2 * 4);
        const auto captain = Read(data + offset + channels + 6 * 4);
        bool offline = false;
        Slots slots{};
        std::size_t count = 0;
        for (unsigned i = 0; i < slots.size(); ++i) {
            const auto cid = Read(data + offset + i * 4);
            if (!cid) continue;
            if (cid == captain) offline = Read(data + offset + channels + i * 4) == 0xFFFFFFFEu;
            if (cid > INT32_MAX || std::find(slots.begin(), slots.end(), cid) != slots.end()) return Update(false);
            slots[count++] = cid;
        }
        if (op == 12 && Read(data + 5) == actor) {
            Update(true);
            departure = data[10] ? "expel" : "leave";
            return;
        }
        if (std::find(slots.begin(), slots.end(), actor) == slots.end()) return Update(false);
        std::sort(slots.begin(), slots.begin() + count);
        if (!captain || std::find(slots.begin(), slots.end(), captain) == slots.end()) return Update(false);
        Update(true, id, slots, captain);
        leaderOffline = offline;
    }

    bool Joined(std::uint32_t cid) const { return cid == actor && party != 0; }

    bool Contains(std::uint32_t cid) const { return std::find(members.begin(), members.end(), cid) != members.end(); }

    bool CanInvite(std::uint32_t cid) const {
        return known && actor == cid && (party == 0 || (leader == cid && !members.back()));
    }

    bool IsLeader(std::uint32_t cid) const { return Joined(cid) && cid == leader; }

    std::uint64_t Generation() const { return generation; }

    std::uint32_t TakeInvitation(std::uint32_t cid) {
        if (cid != actor || !known) return 0;
        return std::exchange(invitation, 0);
    }

    MapleControl::Value Character(std::uint32_t cid) const {
        using MapleControl::Value;
        if (!known || !cid || cid != actor) return Value::Object({{"status", "unknown"}});
        auto result = Value::Object({{"status", party ? "joined" : "none"}, {"generation", generation}});
        if (departure) result["departure"] = departure;
        if (party) {
            result["id"] = party;
            result["leader_id"] = leader;
            auto ids = Value::Array();
            for (auto member : members)
                if (member) ids.Add(member);
            result["member_ids"] = std::move(ids);
        }
        return result;
    }
};
} // namespace NativePartyFacts
} // namespace BeiDouBridge
