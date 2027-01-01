// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"

#include <cstdint>
#include <cstddef>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

namespace MapleControl {
class EventTransport;
struct State;
}

namespace NativeObservation {

using MapleControl::Value;

class ReadError : public std::runtime_error {
public:
    explicit ReadError(const std::string& message) : std::runtime_error(message) {}
};

void Copy(std::uintptr_t address, void* output, std::size_t size);

template <class T> T Read(std::uintptr_t address) {
    T value{};
    Copy(address, &value, sizeof(value));
    return value;
}

std::vector<unsigned char> Bytes(std::uintptr_t address, std::size_t size);
std::string Utf8(const std::string& cp936);
std::string ZxString(std::uintptr_t field, std::size_t maximum = 65536);
std::uint32_t SecureInt(std::uintptr_t address);
std::uint32_t SecureValue(std::uintptr_t address);

Value Stage();
Value Scene();
void ObserveMobTemplates(const std::string& dataRoot, std::vector<MapleControl::Monster>& monsters,
                         std::uint64_t nowMs);
// Reads the current scene's remote users; throws ReadError when the pool layout
// or a membership snapshot cannot be validated.
void Players(std::vector<MapleControl::OtherPlayer>& output);
// Uses the same verified NPC membership collector as Scene(), not another pool.
void Npcs(std::vector<MapleControl::Npc>& output);
Value Inventory();
Value EquipmentBodySlots(std::uint32_t character, std::uint32_t identifier);
std::int64_t EquipmentJobMask(std::uint32_t identifier);
void BindInventoryContext(const MapleControl::State& state, const std::string& run, const std::string& dataRoot);
std::string DropReference(const MapleControl::Item& item);
bool DropAllowed(const std::string& dataRoot, const MapleControl::Item& item);
const std::string& EquipmentDataRoot();
std::string EquipmentReference(std::uintptr_t item, std::uint32_t character, std::uint32_t inventoryType,
                               std::int32_t slot, const std::string& fingerprint);
Value Character();
bool PotionRestores(const std::string& dataRoot, std::uint32_t item, bool mp);
Value LearnedSkills(const std::string& dataRoot, const std::map<std::uint32_t, std::uint32_t>& levels,
                    const std::map<std::uint32_t, std::uint32_t>& masters);
Value Quests();
Value Hotkeys();
Value Dialog();
Value Window(std::uintptr_t address);
bool WindowActive(std::uintptr_t address, bool& known);
Value Ui();
Value StageWindows(std::uintptr_t loginStage);
Value Shop();
Value CashShop();
// 只读检查现金商城窗口（商品页、确认窗或提示窗）是否在活动窗口表中。
bool CashShopWindowPresent();
Value Notifications();
void PollNotifications(MapleControl::EventTransport& events, const MapleControl::State& state);
MapleControl::Observation Collect(const std::string& domain);

// Only this CScriptMan introduction has a verified End alongside Next. Never infer it from a button ID alone.
inline void VerifyAdvanceGuideEnd(Value& dialog) {
    if (dialog["npc_id"].Number() != 9900001 || dialog["dialog_type"].Number() != 0
        || !dialog["choices"].Elements().empty() || dialog["buttons"].Elements().size() != 2)
        return;
    std::string text;
    for (const auto& line : dialog["lines"].Elements())
        for (char c : line.Text())
            if (c != ' ' && c != '\t' && c != '\r' && c != '\n') text += c;
    static constexpr auto guide = u8"嗨，我是全职业转职官我可以帮助你快速转职哦~~！";
    if (text != reinterpret_cast<const char*>(guide)) return;
    auto buttons = dialog["buttons"].Elements();
    const auto end = buttons[0]["control_id"].Number() == 2 ? 0 : 1;
    if (buttons[end]["control_id"].Number() != 2 || buttons[1 - end]["control_id"].Number() != 8193) return;
    buttons[end]["click_validation"] = "verified-observed-case";
    dialog["buttons"] = Value::Array({buttons[0], buttons[1]});
}

// Only CLI dialog reads replace this reference, not tick samples or shop checks.
struct ScriptCenterMenu {
    std::uint64_t scene = 0, sequence = 0;
    std::string page;

    void Observe(const std::string& domain, const MapleControl::Observation& sample, std::uint64_t generation,
                 std::uint64_t seq) {
        if (domain != "dialog") return;
        *this = {};
        if (sample.status != "ok") return;
        auto dialog = sample.data;
        if (dialog["npc_id"].Number() == 9900001 && dialog["dialog_type"].Number() == 4)
            *this = {generation, seq, MapleControl::NpcClosePage(dialog)};
    }

    std::string Bind(std::uint64_t generation, std::uint64_t seq) const {
        return generation == scene && seq == sequence ? page : std::string{};
    }
};

// Local read-only world-map route query; the returned model never enters Lua.
MapleControl::Observation WorldRoute(const std::string& dataRoot, std::int64_t start, std::int64_t goal);

// Separate read-only request lane; it never replaces a running action/script request.
void Tick(const std::string& directory, const std::string& instance, const std::string& run, std::uint64_t generation,
          std::uint64_t sequence, const std::string& dataRoot, ScriptCenterMenu& menu);
}
