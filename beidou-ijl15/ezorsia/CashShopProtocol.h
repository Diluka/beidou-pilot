// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstdint>
#include <map>
#include <sstream>
#include <string>

namespace BeiDouBridge {
namespace CashShop {

enum class Action { Open };

inline const char* ActionName(Action action) {
    switch (action) {
    case Action::Open:
        return "open";
    }
    return "unknown";
}

struct Request {
    Action action = Action::Open;
    std::string instance;
    std::string run;
    std::uint32_t pid = 0;
    std::string requestId;
    std::uint64_t deadlineMs = 0;
    std::uint64_t scene = 0;
    std::uint32_t character = 0;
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

inline bool ParseUnsigned(const std::string& text, std::uint64_t maximum, std::uint64_t& value) {
    if (text.empty() || (text.size() > 1 && text[0] == '0')) return false;
    std::uint64_t parsed = 0;
    for (const char character : text) {
        if (character < '0' || character > '9' || parsed > (maximum - static_cast<std::uint64_t>(character - '0')) / 10)
            return false;
        parsed = parsed * 10 + static_cast<std::uint64_t>(character - '0');
    }
    value = parsed;
    return true;
}

inline bool ValidRequestId(const std::string& requestId) {
    if (requestId.size() != 32) return false;
    for (const char character : requestId) {
        if (!((character >= '0' && character <= '9') || (character >= 'a' && character <= 'f'))) return false;
    }
    return true;
}

// Open: "1 <instance> <run> <pid> <requestId> <deadline> <scene> <character>"
inline bool Parse(const std::string& line, Request& request) {
    request = Request{};
    std::istringstream stream(line);
    std::string version, pid, deadline, scene, character;
    if (!(stream >> version >> request.instance >> request.run >> pid >> request.requestId >> deadline >> scene
          >> character))
        return false;
    if (version == "1") {
        request.action = Action::Open;
    } else {
        return false;
    }
    std::string trailing;
    if (stream >> trailing) return false;
    std::uint64_t parsedPid = 0, parsedDeadline = 0, parsedScene = 0, parsedCharacter = 0;
    if (!ParseUnsigned(pid, UINT32_MAX, parsedPid) || parsedPid == 0
        || !ParseUnsigned(deadline, UINT64_MAX, parsedDeadline) || parsedDeadline == 0
        || !ParseUnsigned(scene, UINT64_MAX, parsedScene) || !ParseUnsigned(character, UINT32_MAX, parsedCharacter)
        || parsedCharacter == 0 || !ValidRequestId(request.requestId))
        return false;
    request.pid = static_cast<std::uint32_t>(parsedPid);
    request.deadlineMs = parsedDeadline;
    request.scene = parsedScene;
    request.character = static_cast<std::uint32_t>(parsedCharacter);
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
    if (consumed == ConsumeResult::Duplicate) return {Status::Rejected, "cashshop_duplicate"};
    if (consumed == ConsumeResult::Full) return {Status::Rejected, "cashshop_guard_full"};
    return dispatch(request);
}

inline std::string EncodeResult(const Request& request, const Result& result) {
    const char* status = result.status == Status::Sent      ? "sent"
                         : result.status == Status::Unknown ? "unknown"
                                                            : "rejected";
    std::ostringstream out;
    out << "{\"protocol\":1,\"instance_id\":\"" << request.instance << "\",\"run_id\":\"" << request.run
        << "\",\"pid\":" << request.pid << ",\"request_id\":\"" << request.requestId
        << "\",\"deadline_ms\":" << request.deadlineMs << ",\"scene_generation\":" << request.scene
        << ",\"character_id\":" << request.character << ",\"action\":\"" << ActionName(request.action)
        << "\",\"status\":\"" << status << "\",\"reason\":\"" << result.reason << "\"}\n";
    return out.str();
}

} // namespace CashShop
} // namespace BeiDouBridge
