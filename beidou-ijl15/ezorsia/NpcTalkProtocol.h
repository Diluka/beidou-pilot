// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "LoginActionProtocol.h"
#include "NativeShopLifecycleProtocol.h"

#include <array>
#include <cstdint>
#include <map>
#include <sstream>
#include <string>

namespace BeiDouBridge {
namespace NpcTalk {

using NativeShopLifecycle::InvokeNpcTalk;
using NativeShopLifecycle::NpcIdentity;
using NativeShopLifecycle::SameNpcIdentity;

struct Request {
    std::string instance;
    std::string run;
    std::uint32_t pid = 0;
    std::string requestId;
    std::uint64_t deadlineMs = 0;
    std::uint64_t scene = 0;
    std::uint32_t character = 0;
    std::uint32_t npcObject = 0;
    std::uint32_t npcTemplate = 0;
    std::int32_t npcX = 0;
    std::int32_t npcY = 0;
    std::string workflowToken;
};

enum class Status { Rejected, Sent, Unknown };

struct Result {
    Status status = Status::Rejected;
    std::string reason;
};

enum class ConsumeResult { Consumed, Duplicate, Full };

struct RequestGuard {
    std::map<std::string, std::uint64_t> seen;

    ConsumeResult Consume(const Request& request, std::uint64_t nowMs) {
        for (auto item = seen.begin(); item != seen.end();) {
            if (item->second <= nowMs)
                item = seen.erase(item);
            else
                ++item;
        }
        if (seen.find(request.requestId) != seen.end()) return ConsumeResult::Duplicate;
        if (seen.size() >= 4096) return ConsumeResult::Full;
        seen.emplace(request.requestId, request.deadlineMs);
        return ConsumeResult::Consumed;
    }
};

struct AdmissionFence {
    std::uint64_t scene = 0;
    std::uint32_t user = 0;
    std::array<std::uint32_t, 3> windows{};
    NpcIdentity npc;
};

inline bool SameAdmissionFence(const AdmissionFence& left, const AdmissionFence& right) {
    return left.scene == right.scene && left.user == right.user && left.windows == right.windows
           && SameNpcIdentity(left.npc, right.npc);
}

inline bool ParseSigned(const std::string& text, std::int32_t& value) {
    if (text.empty()) return false;
    std::size_t index = 0;
    bool negative = false;
    if (text[0] == '-') {
        negative = true;
        index = 1;
        if (index == text.size()) return false;
    }
    std::uint64_t magnitude = 0;
    const std::uint64_t maximum = negative ? 2147483648ULL : 2147483647ULL;
    for (; index < text.size(); ++index) {
        const char character = text[index];
        if (character < '0' || character > '9' || magnitude > (maximum - (character - '0')) / 10) return false;
        magnitude = magnitude * 10 + (character - '0');
    }
    value = static_cast<std::int32_t>(negative ? -static_cast<std::int64_t>(magnitude)
                                               : static_cast<std::int64_t>(magnitude));
    return true;
}

inline bool Parse(const std::string& line, Request& request) {
    request = Request{};
    std::istringstream stream(line);
    std::string version, pid, deadline, scene, character, object, npcTemplate, x, y;
    if (!(stream >> version >> request.instance >> request.run >> pid >> request.requestId >> deadline >> scene
          >> character >> object >> npcTemplate >> x >> y)
        || !NativeShopLifecycle::ParseWorkflowInput(stream, version, request.workflowToken)
        || !LoginAction::ValidRequestId(request.requestId))
        return false;
    for (const char value : request.requestId)
        if (value >= 'A' && value <= 'F') return false;
    std::uint64_t parsedPid = 0, parsedCharacter = 0, parsedObject = 0, parsedTemplate = 0;
    if (!LoginAction::ParseUnsigned(pid, UINT32_MAX, parsedPid) || parsedPid == 0
        || !LoginAction::ParseUnsigned(deadline, UINT64_MAX, request.deadlineMs) || request.deadlineMs == 0
        || !LoginAction::ParseUnsigned(scene, UINT64_MAX, request.scene)
        || !LoginAction::ParseUnsigned(character, UINT32_MAX, parsedCharacter) || parsedCharacter == 0
        || !LoginAction::ParseUnsigned(object, UINT32_MAX, parsedObject) || parsedObject == 0
        || !LoginAction::ParseUnsigned(npcTemplate, UINT32_MAX, parsedTemplate) || parsedTemplate == 0
        || !ParseSigned(x, request.npcX) || !ParseSigned(y, request.npcY))
        return false;
    request.pid = static_cast<std::uint32_t>(parsedPid);
    request.character = static_cast<std::uint32_t>(parsedCharacter);
    request.npcObject = static_cast<std::uint32_t>(parsedObject);
    request.npcTemplate = static_cast<std::uint32_t>(parsedTemplate);
    return true;
}

inline bool Expired(const Request& request, std::uint64_t nowMs) {
    return nowMs >= request.deadlineMs;
}

inline bool IdentityMatches(const Request& request, const std::string& instance, const std::string& run,
                            std::uint32_t pid) {
    return request.instance == instance && request.run == run && request.pid == pid;
}

template <class Dispatch>
Result DispatchOnce(RequestGuard& guard, const Request& request, std::uint64_t nowMs, Dispatch dispatch) {
    const auto consumed = guard.Consume(request, nowMs);
    if (consumed == ConsumeResult::Duplicate) return {Status::Rejected, "npc_talk_duplicate"};
    if (consumed == ConsumeResult::Full) return {Status::Rejected, "npc_talk_guard_full"};
    return dispatch(request);
}

template <class Clock, class Invoke>
Result InvokeBeforeDeadline(const Request& request, Clock clock, bool& invocationStarted, Invoke invoke) {
    if (Expired(request, clock())) return {Status::Rejected, "npc_talk_expired"};
    invocationStarted = true;
    invoke();
    return {Status::Sent, "npc_talk_called"};
}

template <class Clock, class Invoke>
Result InvokeWithFinalFence(const Request& request, const AdmissionFence& admitted, const AdmissionFence& final,
                            Clock clock, bool& invocationStarted, Invoke invoke) {
    if (!SameAdmissionFence(admitted, final)) return {Status::Rejected, "npc_talk_final_state_changed"};
    return InvokeBeforeDeadline(request, clock, invocationStarted, invoke);
}

inline std::string EncodeResult(const Request& request, const Result& result) {
    const char* status = result.status == Status::Sent      ? "sent"
                         : result.status == Status::Unknown ? "unknown"
                                                            : "rejected";
    std::ostringstream out;
    out << "{\"protocol\":1,\"instance_id\":\"" << request.instance << "\",\"run_id\":\"" << request.run
        << "\",\"pid\":" << request.pid << ",\"request_id\":\"" << request.requestId
        << "\",\"deadline_ms\":" << request.deadlineMs << ",\"scene_generation\":" << request.scene
        << ",\"character_id\":" << request.character << ",\"npc_object_id\":" << request.npcObject
        << ",\"npc_template_id\":" << request.npcTemplate << ",\"npc_x\":" << request.npcX
        << ",\"npc_y\":" << request.npcY << ",\"status\":\"" << status << "\",\"reason\":\"" << result.reason
        << "\"}\n";
    return out.str();
}

} // namespace NpcTalk
} // namespace BeiDouBridge
