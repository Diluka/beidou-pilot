// SPDX-License-Identifier: AGPL-3.0-or-later
// BeiDou-Server 00422c2e PacketCreator: getCharInfo, openCashShop, addCharStats,
// sendAutoHpPot, sendAutoMpPot, showPet and petStatUpdate. No game actions here.
#include "NativePetFacts.h"
#include "CashLockerFacts.h"
#include "PetInventoryFacts.h"

#include <algorithm>
#include <array>
#include <mutex>
#include <string>

namespace BeiDouBridge::NativePetFacts {
namespace {
using MapleControl::Value;

// All callers check the whole fixed part before reading it. V17 integers are little-endian.
std::uint16_t U16(const unsigned char* p) {
    return p[0] | (p[1] << 8);
}

std::uint32_t U32(const unsigned char* p) {
    return U16(p) | (std::uint32_t(U16(p + 2)) << 16);
}

std::uint64_t U64(const unsigned char* p) {
    return U32(p) | (std::uint64_t(U32(p + 4)) << 32);
}

struct Session {
    std::uint32_t actor = 0;
    bool shop = false;
    bool activeKnown = false;
    bool equipmentSnapshot = false;
    std::array<std::uint64_t, 3> active{};
    std::array<int, 2> potions{{-1, -1}};
    PetInventoryFacts::State inventory;
    CashLockerFacts::State locker;

    void Active(const unsigned char* slots) {
        activeKnown = false;
        for (std::size_t i = 0; i < active.size(); ++i) {
            active[i] = U64(slots + i * 8);
            if (active[i] && std::find(active.begin(), active.begin() + i, active[i]) != active.begin() + i) return;
        }
        activeKnown = true;
    }

    void Load(const unsigned char* info, std::size_t length, std::uint64_t now) {
        // addCharacterInfo header followed by addCharStats. Only consume the fixed SP format.
        if (length < 9 + 99 || U64(info) != UINT64_MAX || info[8] != 0) return;
        const auto* stats = info + 9;
        length -= 9;
        if (!U32(stats) || !stats[51]) return;
        actor = U32(stats);
        Active(stats + 27);
        const auto job = U16(stats + 52);
        if (job == 2001 || job / 100 == 22 || U32(stats + 89) != 0 || stats[94] > 1) return;
        std::size_t position = 95; // buddy capacity, then optional linked name
        if (stats[94]) position += 2 + U16(stats + position);
        position += 4; // mesos
        if (position < length) equipmentSnapshot = inventory.Load(stats + position, length - position, now);
    }
};

std::mutex guard;
Session session;
std::uint64_t generation = 0;
} // namespace

void Observe(const unsigned char* data, std::size_t size, std::uint64_t now) {
    if (!data || size < 2) return;
    const auto type = U16(data);
    switch (type) {
    case 0x00:
    case 0x0B:
    case 0x10:
    case 0x7D:
    case 0x7E:
    case 0x7F:
    case 0x1D:
    case 0x1F:
    case 0xA8:
    case 0x145:
    case 0x14D:
    case 0x150:
    case 0x151:
        break;
    default:
        return;
    }
    const auto* p = data + 2;
    const auto n = size - 2;
    std::lock_guard<std::mutex> lock(guard);
    if (type == 0x7D && (n == 25 || n == 33) && U32(p + 4) == 0 && p[8] == 0 && !session.shop) {
        // Ordinary map changes do not contain character or inventory data.
        return;
    }
    if (type == 0x7D || type == 0x7F || type == 0x7E || type == 0x00 || type == 0x0B || type == 0x10) {
        session = {};
        ++generation;
        if (type == 0x7D && n > 20 && U32(p + 4) == 0x101) session.Load(p + 20, n - 20, now);
        if (type == 0x7F) {
            session.shop = true;
            session.Load(p, n, now);
        }
        return;
    }
    if (!session.actor) return;
    if (session.shop) {
        if (type == 0x145 || type == 0x14D) session.locker.Observe(data, size);
        return;
    }
    if (type == 0x150 || type == 0x151) {
        auto& potion = session.potions[type - 0x150];
        potion = -1;
        if (n == 4 && (!U32(p) || U32(p) / 1000000 == 2)) potion = static_cast<int>(U32(p));
    } else if (type == 0x1D) {
        session.inventory.Observe(data, size, now);
    } else if (type == 0x1F && n >= 5 && U32(p + 1) == 0x180008) {
        session.activeKnown = false;
        if (n == 30 && !p[0] && !p[29]) session.Active(p + 5);
    } else if (type == 0xA8 && n >= 4 && U32(p) == session.actor) {
        // A remove or lead-pet change can reorder every slot. Wait for the local three-slot update.
        if (n < 13 || p[4] >= 3 || p[5] != 1 || p[6] != 0 || U32(p + 7) / 10000 != 500 || n != 30u + U16(p + 11)
            || U64(p + 13 + U16(p + 11)) != session.active[p[4]])
            session.activeKnown = false;
    }
}

bool HasActivePet(std::uint32_t actor) {
    std::lock_guard<std::mutex> lock(guard);
    if (!actor || session.actor != actor || session.shop || !session.activeKnown || !session.inventory.complete)
        return false;
    for (const auto& entry : session.inventory.pets) {
        const auto serial = entry.second.serial;
        if (serial && std::find(session.active.begin(), session.active.end(), serial) != session.active.end())
            return true;
    }
    return false;
}

MapleControl::Value Character(std::uint32_t actor, std::uint64_t now) {
    std::lock_guard<std::mutex> lock(guard);
    if (!actor || session.actor != actor || session.shop) return {};
    auto pets = Value::Array();
    for (const auto& [slot, pet] : session.inventory.pets) {
        if (pet.at > now) return {};
        const auto active = std::find(session.active.begin(), session.active.end(), pet.serial);
        pets.Add(Value::Object({{"slot", slot},
                                {"item_id", pet.id},
                                {"instance", std::to_string(pet.serial)},
                                {"active", session.activeKnown ? Value(active != session.active.end()) : Value{}},
                                {"fullness", pet.fullness},
                                {"age_ms", now - pet.at}}));
    }
    auto worn = session.equipmentSnapshot ? Value::Object() : Value{};
    for (const auto& [slot, id] : session.inventory.worn) worn[std::to_string(slot)] = id;
    const auto count =
        std::count_if(session.active.begin(), session.active.end(), [](std::uint64_t id) { return id != 0; });
    return Value::Object({{"character_id", actor},
                          {"generation", generation},
                          {"active_count", session.activeKnown ? Value(count) : Value{}},
                          {"inventory_complete", session.inventory.complete},
                          {"pets", pets},
                          {"login_equipment", worn},
                          {"login_hp_item", session.potions[0] >= 0 ? Value(session.potions[0]) : Value{}},
                          {"login_mp_item", session.potions[1] >= 0 ? Value(session.potions[1]) : Value{}}});
}

MapleControl::Value Locker() {
    std::lock_guard<std::mutex> lock(guard);
    if (!session.shop || !session.actor) return {};
    auto items = Value::Array();
    if (session.locker.complete) {
        for (const auto& item : session.locker.items)
            items.Add(Value::Object({{"item_id", item.id},
                                     {"sn", item.sn},
                                     {"quantity", item.quantity},
                                     {"instance", std::to_string(item.serial)}}));
    }
    const auto& delivered = session.locker.lastWithdrawal;
    Value withdrawal;
    if (session.locker.complete && session.locker.destination)
        withdrawal = Value::Object({{"item_id", delivered.id},
                                    {"sn", delivered.sn},
                                    {"instance", std::to_string(delivered.serial)},
                                    {"slot", session.locker.destination}});
    return Value::Object({{"character_id", session.actor},
                          {"last_withdrawal", std::move(withdrawal)},
                          {"generation", generation},
                          {"complete", session.locker.complete},
                          {"items", items}});
}
} // namespace BeiDouBridge::NativePetFacts
