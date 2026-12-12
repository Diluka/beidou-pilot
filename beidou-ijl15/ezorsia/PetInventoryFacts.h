// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <map>

namespace BeiDouBridge::PetInventoryFacts {
struct Pet {
    std::uint32_t id;
    std::uint64_t serial;
    int fullness;
    std::uint64_t at;
};

// BeiDou-Server 00422c2e. The caller binds this state to one character.
// Keys are original CASH slots, not active pet indices or appearance slots.
struct State {
    std::map<int, Pet> pets;
    bool complete = false;
    // Login / shop-entry snapshot only, keyed by abs(equipped position) - 100.
    // This does not track live equipment changes or identify the active pet.
    std::map<int, std::uint32_t> worn;

    bool Load(const unsigned char* data, std::size_t size, std::uint64_t now) {
        pets.clear();
        worn.clear();
        complete = data && Inventory({data, size}, now);
        if (!complete) {
            pets.clear();
            worn.clear();
        }
        return complete;
    }

    void Observe(const unsigned char* data, std::size_t size, std::uint64_t now) {
        if (!data || size < 2 || data[0] != 0x1d || data[1] != 0) return;
        if (size < 4 || data[2] > 1 || !Apply({data + 4, size - 4}, data[3], now)) {
            pets.clear();
            complete = false;
        }
    }

private:
    struct Input {
        const unsigned char* data;
        std::size_t size;

        const unsigned char* Take(std::size_t length) {
            if (length > size) return nullptr;
            const auto* start = data;
            data += length;
            size -= length;
            return start;
        }
    };

    static std::uint64_t LittleEndian(const unsigned char* data, int width) {
        std::uint64_t value = 0;
        while (width) value = (value << 8) | data[--width];
        return value;
    }

    static constexpr std::uint64_t ZeroTime = 94354848000000000ULL;

    // PacketCreator.addInventoryInfo: worn, worn cash, EQUIP, USE, SETUP,
    // ETC, CASH. The final zero is the first byte of addSkillInfo.
    bool Inventory(Input in, std::uint64_t now) {
        const auto* limits = in.Take(13);
        if (!limits || limits[4] != 96 || LittleEndian(limits + 5, 8) != ZeroTime) return false;
        for (int i = 0; i < 4; ++i) {
            if (!limits[i] || limits[i] > 96) return false;
        }
        for (int group = -1; group <= 5; ++group) {
            const int width = group <= 1 ? 2 : 1;
            const int limit = group <= 0 ? 100 : limits[group - 1];
            bool seen[101]{};
            while (true) {
                const auto* position = in.Take(width);
                if (!position) return false;
                const int slot = static_cast<int>(LittleEndian(position, width));
                if (!slot) break;
                if (slot > limit || seen[slot]) return false;
                seen[slot] = true;
                if (!Item(in, group, slot, now)) return false;
            }
            if (group == 1) { // EQUIP ends in an int, not a short.
                const auto* padding = in.Take(2);
                if (!padding || LittleEndian(padding, 2)) return false;
            }
        }
        return true;
    }

    // PacketCreator.modifyInventory: quantity and move have no instance.
    // Never carry a pet reading across a move (which can swap occupants).
    bool Apply(Input in, int count, std::uint64_t now) {
        int movement = 0;
        for (int i = 0; i < count; ++i) {
            const auto* op = in.Take(4);
            if (!op) return false;
            const int mode = op[0], inventory = op[1];
            const int slot = static_cast<int>(LittleEndian(op + 2, 2));
            const bool cash = inventory == 5;
            if (mode > 3 || inventory < 1 || inventory > 5 || (cash && (slot < 1 || slot > 96))) return false;
            if (cash) {
                const bool lostPet = pets.erase(slot) != 0;
                if (lostPet && (mode == 1 || mode == 2)) complete = false;
            }

            if (mode == 0) { // Includes the add following Character.forceUpdateItem's removal.
                if (!Item(in, inventory, slot, now)) return false;
            } else if (mode == 3) {
                if (slot >= 0x8000) movement = 2;
            } else {
                const auto* value = in.Take(2);
                if (!value) return false;
                if (mode == 1) continue;
                const int target = static_cast<int>(LittleEndian(value, 2));
                if (cash) {
                    if (target < 1 || target > 96) return false;
                    if (pets.erase(target)) complete = false;
                }
                if (slot >= 0x8000 || target >= 0x8000) movement = slot >= 0x8000 ? 1 : 2;
            }
        }
        return movement ? in.size == 1 && in.data[0] == movement : in.size == 0;
    }

    // PacketCreator.addItemInfo after the position. Only a complete type-3
    // record is evidence; a pet ID with missing instance is not an empty slot.
    bool Item(Input& in, int group, int slot, std::uint64_t now) {
        const int inventory = group <= 0 ? 1 : group;
        const auto* header = in.Take(6);
        if (!header || header[5] > 1) return false;
        const auto id = static_cast<std::uint32_t>(LittleEndian(header + 1, 4));
        const bool cash = header[5] != 0;
        if (id / 1000000 != static_cast<unsigned>(inventory) || (inventory != 1 && cash != (inventory == 5)))
            return false;
        const auto* identity = in.Take(cash ? 16 : 8);
        if (!identity) return false;
        if (id / 1000 == 5000) {
            const auto* pet = in.Take(35); // Name[13], level, tameness, fullness, expiry, attributes and trailer.
            const auto serial = LittleEndian(identity, 8); // Positive Java int widened to long.
            if (!pet || header[0] != 3 || !serial || serial > 0x7fffffff || pet[16] > 100
                || LittleEndian(identity + 8, 8) != LittleEndian(pet + 17, 8) || LittleEndian(pet + 27, 2) != 0
                || LittleEndian(pet + 29, 4) != 18000 || LittleEndian(pet + 33, 2) != 0)
                return false;
            for (const auto& entry : pets) {
                if (entry.second.serial == serial) return false;
            }
            return pets.emplace(slot, Pet{id, serial, pet[16], now}).second;
        }

        // Skip non-pets structurally; never scan arbitrary bytes for IDs.
        const bool equip = inventory == 1;
        if (header[0] != (equip ? 1 : 2) || !in.Take(equip ? 32 : 2)) return false;
        const auto* length = in.Take(2);
        if (!length || !in.Take(static_cast<std::size_t>(LittleEndian(length, 2)) + 2)) return false; // Owner + flags.
        if (equip) {
            if (!in.Take(cash ? 10 : 18)) return false;
            const auto* end = in.Take(12);
            if (!end || LittleEndian(end, 8) != ZeroTime || LittleEndian(end + 8, 4) != 0xffffffff) return false;
            if (group == 0 && (id / 10000 == 180 || id / 10000 == 181)) worn.emplace(slot, id);
            return true;
        }
        if (id / 10000 == 207 || id / 10000 == 233) return in.Take(8) != nullptr;
        return true;
    }
};
} // namespace BeiDouBridge::PetInventoryFacts
