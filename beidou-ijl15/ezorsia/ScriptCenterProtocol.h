// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstdint>
#include <map>
#include <sstream>
#include <string>

namespace BeiDouBridge {
namespace ScriptCenter {

enum class Action { Open, TalkMore, Click, Close };

inline const char* ActionName(Action action) {
    switch (action) {
    case Action::Open:
        return "open";
    case Action::TalkMore:
        return "talk_more";
    case Action::Click:
        return "click";
    case Action::Close:
        return "close";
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
    std::int32_t dialogType = -1;
    std::int32_t choice = 1;
    std::int32_t selection = -1;
    std::int32_t x = 0;
    std::int32_t y = 0;
    std::uint64_t dialogSequence = 0;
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

inline bool ParseSigned(const std::string& text, std::int32_t minimum, std::int32_t maximum, std::int32_t& value) {
    if (text.empty()) return false;
    std::size_t index = 0;
    bool negative = false;
    if (text[0] == '-') {
        negative = true;
        index = 1;
        if (index == text.size()) return false;
    }
    if (index + 1 < text.size() && text[index] == '0') return false;
    std::int64_t parsed = 0;
    for (; index < text.size(); ++index) {
        const char character = text[index];
        if (character < '0' || character > '9') return false;
        parsed = parsed * 10 + static_cast<std::int64_t>(character - '0');
        if (parsed > static_cast<std::int64_t>(maximum) + 1) return false;
    }
    if (negative) parsed = -parsed;
    if (parsed < minimum || parsed > maximum) return false;
    value = static_cast<std::int32_t>(parsed);
    return true;
}

inline bool ValidRequestId(const std::string& requestId) {
    if (requestId.size() != 32) return false;
    for (const char character : requestId) {
        if (!((character >= '0' && character <= '9') || (character >= 'a' && character <= 'f'))) return false;
    }
    return true;
}

// Open:      "1 <instance> <run> <pid> <requestId> <deadline> <scene> <character>"
// Talk more: "2 <instance> <run> <pid> <requestId> <deadline> <scene> <character> <dialogType> <choice> <selection>"
// Click:     "3 <instance> <run> <pid> <requestId> <deadline> <scene> <character> <x> <y>"
// Close:     "4 <instance> <run> <pid> <requestId> <deadline> <scene> <character> <dialogSeq>"
inline bool Parse(const std::string& line, Request& request) {
    request = Request{};
    std::istringstream stream(line);
    std::string version, pid, deadline, scene, character;
    if (!(stream >> version >> request.instance >> request.run >> pid >> request.requestId >> deadline >> scene
          >> character))
        return false;
    if (version == "1") {
        request.action = Action::Open;
    } else if (version == "2") {
        request.action = Action::TalkMore;
        std::string dialogType, choice, selection;
        if (!(stream >> dialogType >> choice >> selection)) return false;
        if (!ParseSigned(dialogType, 0, 16, request.dialogType) || !ParseSigned(choice, -1, 1, request.choice)
            || !ParseSigned(selection, 0, 65535, request.selection))
            return false;
        if (request.dialogType == 2) return false; // text input pages carry a returnText payload, not a selection
    } else if (version == "3") {
        request.action = Action::Click;
        std::string x, y;
        if (!(stream >> x >> y) || !ParseSigned(x, 0, 8191, request.x) || !ParseSigned(y, 0, 8191, request.y))
            return false;
    } else if (version == "4") {
        request.action = Action::Close;
        std::string sequence;
        if (!(stream >> sequence) || !ParseUnsigned(sequence, UINT64_MAX, request.dialogSequence)
            || !request.dialogSequence)
            return false;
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
    if (consumed == ConsumeResult::Duplicate) return {Status::Rejected, "script_center_duplicate"};
    if (consumed == ConsumeResult::Full) return {Status::Rejected, "script_center_guard_full"};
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

} // namespace ScriptCenter
} // namespace BeiDouBridge
