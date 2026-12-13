// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace BeiDouBridge::CashLockerFacts {

struct Item {
    std::uint32_t id;
    std::uint32_t sn; // May be zero after reloading a persisted item.
    std::uint16_t quantity;
    std::uint64_t serial; // Pet, ring or cash instance, not the catalog SN.
};

// BeiDou-Server 00422c2e: PacketCreator.showCashInventory / addCashItemInformation.
// The caller owns the current shop session and passes one whole message, including its opcode.
struct State {
    bool complete = false;
    std::vector<Item> items; // Only authoritative when complete, including for an empty list.
    Item lastWithdrawal{};
    std::uint16_t destination = 0;

    void Observe(const unsigned char* data, std::size_t size) {
        if (!data || size < 2) {
            *this = {};
            return;
        }
        const auto opcode = U16(data);
        // CashShopSurprise can replace a box with a reward outside CASHSHOP_OPERATION.
        if (opcode == 0x14D || (opcode == 0x145 && (size < 3 || !Apply(data[2], data + 3, size - 3)))) *this = {};
    }

private:
    bool awaitingGifts = false;
    static constexpr std::size_t RowSize = 55;
    static constexpr std::size_t Limit = 1000; // CashShop.MAX_CASH_INVENTORY_SAFE: a capped list may omit rows.

    static std::uint16_t U16(const unsigned char* p) { return static_cast<std::uint16_t>(p[0] | (p[1] << 8)); }

    static std::uint32_t U32(const unsigned char* p) { return U16(p) | (std::uint32_t{U16(p + 2)} << 16); }

    static std::uint64_t U64(const unsigned char* p) { return U32(p) | (std::uint64_t{U32(p + 4)} << 32); }

    bool Append(const unsigned char* row) {
        const Item item{U32(row + 16), U32(row + 20), U16(row + 24), U64(row)};
        if (U32(row + 12) != 0 || U64(row + 47) != 0 || item.id < 1000000 || item.id >= 6000000 || item.serial == 0
            || item.serial > INT64_MAX || item.sn > INT32_MAX || item.quantity == 0 || item.quantity > INT16_MAX
            || ((item.id / 1000 == 5000 || item.id < 2000000) && item.quantity != 1))
            return false;
        for (const auto& existing : items)
            if (existing.serial == item.serial) return false;
        items.push_back(item);
        return true;
    }

    // takeFromCashInventory writes the destination slot and addItemInfo(..., true), not another locker row.
    static bool MatchesWithdrawal(const Item& item, const unsigned char* p, std::size_t size) {
        // Slot, type, item ID, cash marker, instance and expiry.
        if (size < 24 || U16(p) == 0 || U16(p) > INT8_MAX || U32(p + 3) != item.id || p[7] != 1
            || U64(p + 8) != item.serial)
            return false;
        const auto* body = p + 24;
        const auto length = size - 24;
        if (item.id / 1000 == 5000) {
            return p[2] == 3 && length == 35 && body[16] <= 100 && U64(body + 17) == U64(p + 16) && U16(body + 27) == 0
                   && U32(body + 29) == 18000 && U16(body + 33) == 0;
        }
        if (item.id < 2000000) {
            if (p[2] != 1 || length < 58 || length != 58u + U16(body + 32)) return false;
            const auto* footer = body + length - 22;
            for (int i = 0; i < 10; ++i)
                if (footer[i] != 0x40) return false;
            return U64(footer + 10) == 94354848000000000ULL && U32(footer + 18) == UINT32_MAX;
        }
        if (p[2] != 2 || length < 6 || U16(body) != item.quantity) return false;
        const auto base = 6u + U16(body + 2); // Quantity, length-prefixed owner and flags.
        if (item.id / 10000 == 207 || item.id / 10000 == 233)
            return length == base + 8 && U32(body + base) == 2 && U32(body + base + 4) == 0x34000054;
        return length == base;
    }

    bool Apply(unsigned char operation, const unsigned char* p, std::size_t size) {
        switch (operation) {
        case 0x4B: {
            if (size < 6) return false;
            const auto count = U16(p);
            if (count >= Limit || size != 2 + count * RowSize + 4) return false;
            const auto storageSlots = U16(p + size - 4);
            const auto characterSlots = U16(p + size - 2);
            if (!storageSlots || storageSlots > INT8_MAX || !characterSlots || characterSlots > INT8_MAX) return false;
            complete = false;
            lastWithdrawal = {};
            destination = 0;
            items.clear();
            items.reserve(count);
            for (std::size_t i = 0; i < count; ++i)
                if (!Append(p + 2 + i * RowSize)) return false;
            awaitingGifts = true;
            return true;
        }
        case 0x4D: // loadGifts runs after the list and can expand a gift into multiple items.
            if (!awaitingGifts || size != 2 || U16(p) != 0) return false;
            awaitingGifts = false;
            complete = true;
            return true;
        case 0x4F: // Initial wish list
        case 0x55: // Updated wish list
            return size == 40;
        case 0x57: // Single purchase
        case 0x6A: // Return from inventory
            return complete && size == RowSize && items.size() + 1 < Limit && (operation != 0x57 || U32(p + 20) != 0)
                   && Append(p);
        case 0x68:
            if (!complete) return false;
            for (auto it = items.begin(); it != items.end(); ++it) {
                if (!MatchesWithdrawal(*it, p, size)) continue;
                lastWithdrawal = *it;
                destination = U16(p);
                items.erase(it);
                return true;
            }
            return false;
        default:
            return false;
        }
    }
};

} // namespace BeiDouBridge::CashLockerFacts
