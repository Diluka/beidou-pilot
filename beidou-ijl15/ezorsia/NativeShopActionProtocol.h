// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Contract.h"
#include "LoginActionProtocol.h"
#include "NativeEquipment.h"
#include "NativeSkillUpProtocol.h"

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
    std::string subjectFingerprint;
    std::int32_t dominatorSlot = 0;
    std::string dominatorFingerprint;
    std::uint64_t deadlineMs = 0;
    bool incompatible = false; // Tick-only; never inferred from a missing dominator in a CLI request.
    bool ammoGroup = false;    // Only an explicit tick sale can use the whole-group price.

    bool EquipmentGuarded() const { return !subjectFingerprint.empty(); }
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

inline bool ValidFingerprint(const std::string& fingerprint) {
    if (fingerprint.size() != 32) return false;
    for (const char value : fingerprint)
        if ((value < '0' || value > '9') && (value < 'a' || value > 'f')) return false;
    return true;
}

inline bool ValidEquipmentGuard(const Request& request) {
    const bool subject = !request.subjectFingerprint.empty();
    const bool dominator = request.dominatorSlot != 0 || !request.dominatorFingerprint.empty();
    if (!subject && !dominator) return !request.incompatible;
    if (request.direction != Direction::Sell || request.item / 1000000 != 1 || request.count != 1 || !request.target
        || request.target > 0x7fff || !ValidFingerprint(request.subjectFingerprint))
        return false;
    if (request.incompatible) return !dominator;
    return request.dominatorSlot >= -51 && request.dominatorSlot < 0 && ValidFingerprint(request.dominatorFingerprint);
}

inline bool IncompatibleEquipment(const MapleControl::Character& actor, const NativeEquipment::Instance& item,
                                  std::int64_t jobMask) {
    const auto job = actor.values[1];
    return actor.known[1] && NativeSkillUp::OrdinaryJob(job) && item.Ordinary() && item.upgradeCount == 0 && jobMask > 0
           && jobMask <= 31 && (jobMask & (1u << (job / 100 - 1))) == 0;
}

// Decode only the exact opaque identity emitted by ObserveUi::CaptureWindow.
// Tick input does not produce a file request.
inline bool TickRequest(const MapleControl::Action& action, Request& request) {
    if (action.kind != MapleControl::ActionKind::ShopTrade) return false;
    const auto& trade = action.shop;
    const auto bag = action.itemId / 1000000;
    const auto group = action.itemId / 10000;
    const bool rechargeable = group == 207 || group == 233;
    if (trade.npc == 0 || trade.count == 0 || trade.count > trade.CountLimit(action.itemId, trade.selling)
        || trade.price == 0 || rechargeable != trade.ammoGroup || (rechargeable && !trade.selling))
        return false;
    if (trade.selling) {
        const bool chair = group == 301 && trade.count == 1;
        if ((bag != 1 && bag != 2 && bag != 4 && !chair) || trade.target == 0 || trade.target > 0x7fff
            || trade.buyTab != 0 || (bag == 1 && trade.subjectFingerprint.empty()))
            return false;
    } else if (bag != 2 || trade.price > INT32_MAX || trade.buyTab > 1 || trade.target >= 4096) {
        return false;
    }
    request = {};
    std::istringstream reference(trade.windowRef);
    char first = 0, second = 0;
    if (!(reference >> std::hex >> request.window >> first >> request.windowTokenA >> second >> request.windowTokenB)
        || !request.window || first != ':' || second != ':')
        return false;
    std::ostringstream canonical;
    canonical << std::hex << "0x" << request.window << ":0x" << request.windowTokenA << ":0x" << request.windowTokenB;
    if (canonical.str() != trade.windowRef) return false;
    request.direction = trade.selling ? Direction::Sell : Direction::Buy;
    request.item = action.itemId;
    request.npc = trade.npc;
    request.target = trade.target;
    request.count = trade.count;
    request.price = trade.price;
    request.buyTab = trade.buyTab;
    request.subjectFingerprint = trade.subjectFingerprint;
    request.dominatorSlot = trade.dominatorSlot;
    request.dominatorFingerprint = trade.dominatorFingerprint;
    request.incompatible = trade.incompatible;
    request.ammoGroup = trade.ammoGroup;
    return ValidEquipmentGuard(request);
}

// A regular tick sale is always an exact whole-slot sale. The CLI also has
// manual partial sales; do not apply this stricter contract to those requests.
inline bool TickInventoryMatches(const Request& request, const MapleControl::State& state, std::uint32_t mesos) {
    if (!state.inventoryKnown) return false;
    const auto bag = static_cast<int>(request.item / 1000000);
    bool found = false;
    for (const auto& item : state.inventory) {
        if (item.inventoryType != bag) continue;
        if (item.itemId == request.item && !item.quantityKnown) return false;
        if (request.direction == Direction::Sell && item.slot == static_cast<int>(request.target)) {
            if (found || item.itemId != request.item || item.quantity != static_cast<int>(request.count)) return false;
            found = true;
        }
    }
    return request.direction == Direction::Sell ? found : std::uint64_t(request.price) * request.count <= mesos;
}

enum class EquipmentGuardResult { Match, Invalid, SubjectChanged, DominatorChanged };

// Fingerprints describe equipment content rather than object addresses. A
// same-content ordinary copy in the bound slot remains a valid single subject.
template <class Capture> EquipmentGuardResult MatchEquipmentGuard(const Request& request, const Capture& capture) {
    if (!ValidEquipmentGuard(request)) return EquipmentGuardResult::Invalid;
    if (!request.EquipmentGuarded()) return EquipmentGuardResult::Match;
    std::uint32_t item = 0;
    std::string fingerprint;
    if (!capture(static_cast<std::int32_t>(request.target), item, fingerprint) || item != request.item
        || fingerprint != request.subjectFingerprint)
        return EquipmentGuardResult::SubjectChanged;
    // For a job mismatch the subject capture itself must verify the live job and instance, not a body slot.
    if (request.incompatible) return EquipmentGuardResult::Match;
    if (!capture(request.dominatorSlot, item, fingerprint) || fingerprint != request.dominatorFingerprint)
        return EquipmentGuardResult::DominatorChanged;
    return EquipmentGuardResult::Match;
}

inline bool Expired(const Request& request, std::uint64_t nowMs) {
    return nowMs >= request.deadlineMs;
}

inline bool ExceedsProceedsLimit(const Request& request, std::uint32_t quote) {
    // The sell row already includes the remaining ammunition in its raw price, unlike ordinary stacks.
    return request.direction == Direction::Sell && request.price != 0 && request.count != 0
           && quote > request.price / (request.ammoGroup ? 1 : request.count);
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
        || request.count == 0
        || request.count
               > MapleControl::ShopTradeRequest::CountLimit(request.item, request.direction == Direction::Sell)
        || (request.ammoGroup
            && (request.direction != Direction::Sell || !request.target
                || (request.item / 10000 != 207 && request.item / 10000 != 233)))
        || (request.direction == Direction::Buy && request.price > static_cast<std::uint32_t>(INT32_MAX))
        || !ValidEquipmentGuard(request))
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

inline bool ParseSigned(const std::string& text, std::int32_t& value) {
    if (text.empty()) return false;
    const bool negative = text[0] == '-';
    const auto digits = negative ? text.substr(1) : text;
    std::uint64_t magnitude = 0;
    if (!ParseUnsigned(digits, negative ? 2147483648ULL : static_cast<std::uint64_t>(INT32_MAX), magnitude))
        return false;
    value = negative ? static_cast<std::int32_t>(-static_cast<std::int64_t>(magnitude))
                     : static_cast<std::int32_t>(magnitude);
    return true;
}

inline bool Parse(const std::string& line, Request& request) {
    request = Request{};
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
    std::string subjectFingerprint;
    std::string dominatorSlot;
    std::string dominatorFingerprint;
    std::string deadline;
    std::string extra;
    if (!(stream >> version >> request.instance >> request.run >> request.requestId >> scene >> character >> window
          >> windowTokenA >> windowTokenB >> npc >> direction >> item >> target >> count >> price >> buyTab))
        return false;
    if (version == "2") {
        if (!(stream >> deadline)) return false;
    } else if (version == "3") {
        if (!(stream >> subjectFingerprint >> dominatorSlot >> dominatorFingerprint >> deadline)
            || !ParseSigned(dominatorSlot, request.dominatorSlot))
            return false;
        if (subjectFingerprint != "-") request.subjectFingerprint = subjectFingerprint;
        if (dominatorFingerprint != "-") request.dominatorFingerprint = dominatorFingerprint;
    } else
        return false;
    if ((stream >> extra) || !LoginAction::ValidRequestId(request.requestId)) return false;
    for (const char value : request.requestId)
        if (value >= 'A' && value <= 'F') return false;
    const std::string fields[]{scene, character, window, windowTokenA, windowTokenB, npc,     direction,
                               item,  target,    count,  price,        buyTab,       deadline};
    const std::uint64_t maximums[]{UINT64_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, 1,
                                   UINT32_MAX, UINT32_MAX, 1000,       UINT32_MAX, 1,          UINT64_MAX};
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
    // Protocol v2 predates sell proceeds limits. Keep rejecting its nonzero sell price
    // so an older producer cannot have a requested cap silently reinterpreted or ignored.
    if (version == "2" && request.direction == Direction::Sell && request.price != 0) return false;
    std::vector<unsigned char> payload;
    return Payload(request, payload);
}

} // namespace NativeShopAction
} // namespace BeiDouBridge
