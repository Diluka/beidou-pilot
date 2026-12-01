// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "LoginActionProtocol.h"

#include <array>
#include <cstdint>
#include <limits>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace BeiDouBridge {
namespace NativeShopLifecycle {

constexpr std::int32_t NativeMaximumOpenDistance = 200;

enum class Action : std::uint32_t { Open = 0, Close = 1 };

struct Request {
    std::string instance;
    std::string run;
    std::string requestId;
    std::uint64_t scene = 0;
    std::uint32_t character = 0;
    Action action = Action::Open;
    std::uint32_t npcObject = 0;
    std::uint32_t npcTemplate = 0;
    std::uint32_t window = 0;
    std::uint32_t windowTokenA = 0;
    std::uint32_t windowTokenB = 0;
    std::uint32_t shopNpc = 0;
    std::uint64_t deadlineMs = 0;
    std::string workflowToken;
};

struct Result {
    bool sent = false;
    std::string reason;
};

struct NpcIdentity {
    std::uint32_t owner = 0;
    std::uint32_t npc = 0;
    std::array<std::uint32_t, 3> tables{};
    std::uint32_t object = 0;
    std::uint32_t npcTemplate = 0;
    std::array<std::int32_t, 2> coordinates{};
};

inline bool SameNpcIdentity(const NpcIdentity& left, const NpcIdentity& right) {
    return left.owner == right.owner && left.npc == right.npc && left.tables == right.tables
           && left.object == right.object && left.npcTemplate == right.npcTemplate
           && left.coordinates == right.coordinates;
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

inline bool OpenPayload(const Request& request, std::int32_t x, std::int32_t y, std::vector<unsigned char>& payload) {
    if (request.action != Action::Open || request.npcObject == 0 || request.npcTemplate == 0 || x < INT16_MIN
        || x > INT16_MAX || y < INT16_MIN || y > INT16_MAX)
        return false;
    payload.clear();
    Append16(payload, 0x003a);
    Append32(payload, request.npcObject);
    Append16(payload, static_cast<std::uint16_t>(static_cast<std::int16_t>(x)));
    Append16(payload, static_cast<std::uint16_t>(static_cast<std::int16_t>(y)));
    return true;
}

struct RequestGuard {
    std::set<std::string> seen;

    bool Consume(const std::string& id) {
        if (seen.size() >= 4096) return false;
        return seen.insert(id).second;
    }
};

template <class Dispatch> Result DispatchOnce(RequestGuard& guard, const Request& request, Dispatch dispatch) {
    if (!guard.Consume(request.requestId)) return {false, "shop_lifecycle_duplicate_or_full"};
    const char* reason = "shop_lifecycle_rejected";
    const bool sent = dispatch(request, reason);
    return {sent, reason};
}

template <class User, class Reference, class AddRef, class Talk>
void InvokeNpcTalk(User user, Reference reference, const AddRef& addRef, const Talk& talk) {
    addRef(&reference);
    talk(user, reference);
}

inline bool ParseUnsigned(const std::string& text, std::uint64_t maximum, std::uint64_t& value) {
    if (text.empty()) return false;
    value = 0;
    for (const char character : text) {
        if (character < '0' || character > '9' || value > (maximum - (character - '0')) / 10) return false;
        value = value * 10 + (character - '0');
    }
    return true;
}

// Version 1 is the ordinary exclusive input path. Version 2 explicitly
// carries a scoped workflow token and cannot fall back to exclusive mode.
inline bool ParseWorkflowInput(std::istream& stream, const std::string& version, std::string& token) {
    if (version == "2") {
        if (!(stream >> token) || token.size() != 32
            || token.find_first_not_of("0123456789abcdef") != std::string::npos)
            return false;
    } else if (version != "1") {
        return false;
    }
    std::string extra;
    return !(stream >> extra);
}

inline bool Valid(const Request& request) {
    if (request.character == 0 || request.deadlineMs == 0) return false;
    if (request.action == Action::Open)
        return request.npcObject != 0 && request.npcTemplate != 0 && request.window == 0 && request.windowTokenA == 0
               && request.windowTokenB == 0 && request.shopNpc == 0;
    return request.action == Action::Close && request.npcObject == 0 && request.npcTemplate == 0 && request.window != 0
           && request.shopNpc != 0;
}

inline bool Parse(const std::string& line, Request& request) {
    request = Request{};
    std::istringstream stream(line);
    std::string version;
    std::string scene;
    std::string character;
    std::string action;
    std::string npcObject;
    std::string npcTemplate;
    std::string window;
    std::string windowTokenA;
    std::string windowTokenB;
    std::string shopNpc;
    std::string deadline;
    if (!(stream >> version >> request.instance >> request.run >> request.requestId >> scene >> character >> action
          >> npcObject >> npcTemplate >> window >> windowTokenA >> windowTokenB >> shopNpc >> deadline)
        || !ParseWorkflowInput(stream, version, request.workflowToken)
        || !LoginAction::ValidRequestId(request.requestId))
        return false;
    for (const char value : request.requestId)
        if (value >= 'A' && value <= 'F') return false;
    const std::string fields[]{scene,  character,    action,       npcObject, npcTemplate,
                               window, windowTokenA, windowTokenB, shopNpc,   deadline};
    const std::uint64_t maximums[]{UINT64_MAX, UINT32_MAX, 1,          UINT32_MAX, UINT32_MAX,
                                   UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT64_MAX};
    std::uint64_t values[10]{};
    for (int index = 0; index < 10; ++index)
        if (!ParseUnsigned(fields[index], maximums[index], values[index])) return false;
    request.scene = values[0];
    request.character = static_cast<std::uint32_t>(values[1]);
    request.action = static_cast<Action>(values[2]);
    request.npcObject = static_cast<std::uint32_t>(values[3]);
    request.npcTemplate = static_cast<std::uint32_t>(values[4]);
    request.window = static_cast<std::uint32_t>(values[5]);
    request.windowTokenA = static_cast<std::uint32_t>(values[6]);
    request.windowTokenB = static_cast<std::uint32_t>(values[7]);
    request.shopNpc = static_cast<std::uint32_t>(values[8]);
    request.deadlineMs = values[9];
    return Valid(request);
}

inline std::string EncodeResult(const Request& request, const Result& result) {
    return "{\"protocol\":1,\"request_id\":\"" + request.requestId + "\",\"status\":\""
           + (result.sent ? "sent" : "rejected") + "\",\"reason\":\"" + result.reason + "\"}\n";
}

} // namespace NativeShopLifecycle
} // namespace BeiDouBridge
