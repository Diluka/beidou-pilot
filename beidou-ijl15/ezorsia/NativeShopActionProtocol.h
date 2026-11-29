// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "LoginActionProtocol.h"

#include <cstdint>
#include <limits>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace BeiDouBridge {
namespace NativeShopAction {

enum class Direction : std::uint32_t { Buy = 0, Sell = 1 };

struct Request {
    std::string instance;
    std::string run;
    std::string requestId;
    std::uint64_t scene = 0;
    std::uint32_t character = 0;
    std::uint32_t window = 0;
    std::uint32_t windowTokenA = 0;
    std::uint32_t windowTokenB = 0;
    std::uint32_t npc = 0;
    Direction direction = Direction::Buy;
    std::uint32_t item = 0;
    std::uint32_t target = 0;
    std::uint32_t count = 0;
    std::uint32_t price = 0;
    std::uint32_t buyTab = 0;
    std::uint64_t deadlineMs = 0;
};

inline bool ValidBuyList(std::uint32_t expectedTab, std::uint32_t currentTab, std::uint32_t array, std::uint32_t length,
                         std::uint32_t index, std::uint32_t stride) {
    return currentTab <= 1 && currentTab == expectedTab && array >= 4 && length <= 4096 && index < length
           && static_cast<std::uint64_t>(array) + static_cast<std::uint64_t>(index) * stride + stride <= 0x100000000ULL;
}

inline bool MappedBuyTarget(const Request& request, std::uint32_t currentTab, std::uint32_t mapped, Request& packet) {
    if (request.direction != Direction::Buy || request.buyTab != 1 || currentTab != request.buyTab || mapped > 0x7fff)
        return false;
    packet = request;
    packet.target = mapped;
    return true;
}

inline bool Expired(const Request& request, std::uint64_t nowMs) {
    return nowMs >= request.deadlineMs;
}

inline void Append16(std::vector<unsigned char>& payload, std::uint32_t value) {
    payload.push_back(static_cast<unsigned char>(value & 0xff));
    payload.push_back(static_cast<unsigned char>((value >> 8) & 0xff));
}

inline void Append32(std::vector<unsigned char>& payload, std::uint32_t value) {
    Append16(payload, value);
    Append16(payload, value >> 16);
}

// V17 CShop::OnBuy (0x7561C1) and CShop::OnSell (0x756A04) both
// construct opcode 0x003D. Buy appends the quoted raw price; sell does not.
inline bool Payload(const Request& request, std::vector<unsigned char>& payload) {
    const auto direction = static_cast<std::uint32_t>(request.direction);
    if (direction > 1 || request.item < 1000000 || request.item >= 5000000 || request.target > 0x7fff
        || request.count == 0 || request.count > 1000 || request.price > static_cast<std::uint32_t>(INT32_MAX)
        || (request.direction == Direction::Sell && request.price != 0))
        return false;
    payload.clear();
    Append16(payload, 0x003d);
    payload.push_back(static_cast<unsigned char>(direction));
    Append16(payload, request.target);
    Append32(payload, request.item);
    Append16(payload, request.count);
    if (request.direction == Direction::Buy) Append32(payload, request.price);
    return true;
}

struct RequestGuard {
    std::set<std::string> seen;

    bool Consume(const std::string& id) {
        if (seen.size() >= 4096) return false;
        return seen.insert(id).second;
    }
};

inline bool ParseUnsigned(const std::string& text, std::uint64_t maximum, std::uint64_t& value) {
    if (text.empty()) return false;
    value = 0;
    for (const char character : text) {
        if (character < '0' || character > '9' || value > (maximum - (character - '0')) / 10) return false;
        value = value * 10 + (character - '0');
    }
    return true;
}

inline bool Parse(const std::string& line, Request& request) {
    std::istringstream stream(line);
    std::string version;
    std::string scene;
    std::string character;
    std::string window;
    std::string windowTokenA;
    std::string windowTokenB;
    std::string npc;
    std::string direction;
    std::string item;
    std::string target;
    std::string count;
    std::string price;
    std::string buyTab;
    std::string deadline;
    std::string extra;
    if (!(stream >> version >> request.instance >> request.run >> request.requestId >> scene >> character >> window
          >> windowTokenA >> windowTokenB >> npc >> direction >> item >> target >> count >> price >> buyTab >> deadline)
        || version != "2" || (stream >> extra) || !LoginAction::ValidRequestId(request.requestId))
        return false;
    for (const char value : request.requestId)
        if (value >= 'A' && value <= 'F') return false;
    const std::string fields[]{scene, character, window, windowTokenA, windowTokenB, npc,     direction,
                               item,  target,    count,  price,        buyTab,       deadline};
    const std::uint64_t maximums[]{UINT64_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, 1,
                                   UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, 1,          UINT64_MAX};
    std::uint64_t values[13]{};
    for (int index = 0; index < 13; ++index)
        if (!ParseUnsigned(fields[index], maximums[index], values[index])) return false;
    if (values[1] == 0 || values[2] == 0 || values[5] == 0 || values[7] == 0 || values[9] == 0 || values[12] == 0)
        return false;
    request.scene = values[0];
    request.character = static_cast<std::uint32_t>(values[1]);
    request.window = static_cast<std::uint32_t>(values[2]);
    request.windowTokenA = static_cast<std::uint32_t>(values[3]);
    request.windowTokenB = static_cast<std::uint32_t>(values[4]);
    request.npc = static_cast<std::uint32_t>(values[5]);
    request.direction = static_cast<Direction>(values[6]);
    request.item = static_cast<std::uint32_t>(values[7]);
    request.target = static_cast<std::uint32_t>(values[8]);
    request.count = static_cast<std::uint32_t>(values[9]);
    request.price = static_cast<std::uint32_t>(values[10]);
    request.buyTab = static_cast<std::uint32_t>(values[11]);
    request.deadlineMs = values[12];
    std::vector<unsigned char> payload;
    return Payload(request, payload);
}

} // namespace NativeShopAction
} // namespace BeiDouBridge
