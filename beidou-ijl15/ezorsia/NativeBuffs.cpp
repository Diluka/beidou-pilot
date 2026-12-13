// SPDX-License-Identifier: AGPL-3.0-or-later

#include "stdafx.h"
#include "NativeBuffs.h"
#include "BuffFacts.h"

#include <mutex>
#include <vector>

namespace BeiDouBridge {
namespace NativeBuffs {
namespace {

std::mutex cacheMutex;
std::vector<BuffEntry> cachedBuffs;

std::uint64_t NowMilliseconds() {
    FILETIME time{};
    GetSystemTimeAsFileTime(&time);
    const auto ticks = (static_cast<std::uint64_t>(time.dwHighDateTime) << 32) | time.dwLowDateTime;
    return (ticks - 116444736000000000ULL) / 10000;
}

} // namespace

void OnPacket(const unsigned char* data, std::size_t size) {
    if (size < 2 || (data[0] != kGiveBuffOpcode && data[0] != kCancelBuffOpcode)) return;
    std::lock_guard<std::mutex> lock(cacheMutex);
    Observe(cachedBuffs, data, size, NowMilliseconds());
}

MapleControl::Value Snapshot() {
    const std::uint64_t now = NowMilliseconds();
    std::lock_guard<std::mutex> lock(cacheMutex);
    auto result = MapleControl::Value::Array();
    for (auto iterator = cachedBuffs.begin(); iterator != cachedBuffs.end();) {
        const std::uint64_t elapsed = now > iterator->startedAt ? now - iterator->startedAt : 0;
        if (iterator->durationMs != 0 && elapsed >= iterator->durationMs) {
            iterator = cachedBuffs.erase(iterator);
            continue;
        }
        const std::uint64_t remaining = iterator->durationMs != 0 ? iterator->durationMs - elapsed : 0;
        auto entry = MapleControl::Value::Object();
        entry["stat"] = iterator->name;
        entry["label"] = iterator->label;
        entry["value"] = iterator->value;
        entry["disease"] = iterator->disease;
        entry["buff_id"] = iterator->buffId;
        entry["duration_ms"] = iterator->durationMs;
        entry["remaining_ms"] = static_cast<std::uint32_t>(remaining);
        result.Add(std::move(entry));
        ++iterator;
    }
    return result;
}

} // namespace NativeBuffs
} // namespace BeiDouBridge
