// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "NativeObservation.h"
#include <array>
#include <cstdint>

namespace NativeObservation {
// V17 CharacterData::GetItem(1, -101 .. -151) selects the second array of
// equipment references. These are distinct from the ordinary body slots.
enum class CashView { Body, Pet };

template <CashView view> Value CashEquipment(std::uint32_t actor, std::uint32_t context, std::uint32_t stats) {
    if (!stats || Read<std::uint32_t>(stats) != actor) return {};
    constexpr std::size_t count = view == CashView::Body ? 11 : 51;
    using Slots = std::array<std::uint32_t, 2 * count - 1>;
    const auto slots = Read<Slots>(stats + 0x293);
    auto worn = Value::Object();
    for (std::size_t i = 0; i < slots.size(); i += 2) {
        const auto item = slots[i];
        if (!item) continue;
        if (Read<std::uint32_t>(item) != 0x00AF310C) return {};
        const auto id = SecureValue(item + 0x0C);
        if (id / 1000000 != 1) return {};
        const bool pet = id / 10000 == 180 || id / 10000 == 181;
        if (view == CashView::Body && pet) return {};
        if (view == CashView::Body || pet) worn[std::to_string(i / 2 + 1)] = id;
    }
    if (Read<Slots>(stats + 0x293) != slots || Read<std::uint32_t>(context + 0x20B8) != stats
        || Read<std::uint32_t>(0x00BE7918) != context || Read<std::uint32_t>(stats) != actor)
        return {};
    return worn;
}

inline Value PetEquipment(std::uint32_t actor) {
    const auto context = Read<std::uint32_t>(0x00BE7918);
    if (!context) return {};
    return CashEquipment<CashView::Pet>(actor, context, Read<std::uint32_t>(context + 0x20B8));
}

Value InventoryCashBody(std::uint32_t context, std::uint32_t character);

// The same CFuncKeyMappedMan fields used by the equipment panel after login.
// A zero login value can be replaced by a local default in the original client.
struct PotionColumns {
    std::uint32_t manager = 0;
    std::uint32_t hp = 0;
    std::uint32_t mp = 0;
};

inline PotionColumns PetPotions() {
    const auto manager = Read<std::uint32_t>(0x00BED5A0);
    if (!manager || Read<std::uint32_t>(manager) != 0x00AF5650) return {};
    const auto items = Read<std::array<std::uint32_t, 2>>(manager + 0x3C0);
    for (const auto item : items)
        if (item && item / 1000000 != 2) return {};
    if (Read<std::uint32_t>(0x00BED5A0) != manager) return {};
    return {manager, items[0], items[1]};
}
} // namespace NativeObservation
