// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Wire format for the native login/creation action lane. Kept free of Windows
// headers so the parsing can be exercised with an offline contract test.
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace BeiDouBridge {
namespace LoginAction {

struct ProtocolRequest {
    std::string instance;
    std::string run;
    std::uint32_t pid = 0;
    std::string requestId;
    std::uint64_t deadlineMs = 0;
    std::string action;
    std::array<std::string, 3> arguments;
};

struct DispatchResult {
    bool dispatched = false;
    bool unknown = false;
    std::string reason;
};

struct CharacterSelectionSnapshot {
    std::uint32_t login = 0;
    std::uint32_t step = 0;
    std::uint32_t transition = 0;
    std::uint32_t pending = 0;
    std::uint32_t window = 0;
    std::uint32_t windowVtable = 0;
    std::uint32_t windowOwner = 0;
    std::uint32_t buttonHandler = 0;
    std::uint32_t characterArray = 0;
    std::uint32_t selected = 0;
    std::vector<std::uint32_t> characters;
};

struct RequestGuard {
    std::set<std::string> seen;

    bool Consume(const std::string& id) {
        if (seen.size() >= 4096) return false;
        return seen.insert(id).second;
    }
};

// Standard Base64; "-" means an absent argument.
inline bool DecodeBase64(const std::string& text, std::string& output) {
    output.clear();
    if (text == "-") return true;
    if (text.empty() || text.size() % 4 != 0) return false;
    const auto decode = [](char character) -> int {
        if (character >= 'A' && character <= 'Z') return character - 'A';
        if (character >= 'a' && character <= 'z') return character - 'a' + 26;
        if (character >= '0' && character <= '9') return character - '0' + 52;
        if (character == '+') return 62;
        if (character == '/') return 63;
        return -1;
    };
    for (std::size_t index = 0; index < text.size(); index += 4) {
        int values[4] = {};
        int padding = 0;
        for (int slot = 0; slot < 4; ++slot) {
            const char character = text[index + static_cast<std::size_t>(slot)];
            if (character == '=') {
                if (index + 4 != text.size() || slot < 2) return false;
                values[slot] = 0;
                ++padding;
            } else {
                if (padding != 0) return false;
                values[slot] = decode(character);
                if (values[slot] < 0) return false;
            }
        }
        const std::uint32_t chunk =
            (static_cast<std::uint32_t>(values[0]) << 18) | (static_cast<std::uint32_t>(values[1]) << 12)
            | (static_cast<std::uint32_t>(values[2]) << 6) | static_cast<std::uint32_t>(values[3]);
        output += static_cast<char>((chunk >> 16) & 0xFF);
        if (padding < 2) output += static_cast<char>((chunk >> 8) & 0xFF);
        if (padding < 1) output += static_cast<char>(chunk & 0xFF);
    }
    return true;
}

inline bool ParseAddress(const std::string& text, std::uint32_t& address) {
    if (text.size() < 3 || text.size() > 10 || text[0] != '0' || (text[1] != 'x' && text[1] != 'X')) return false;
    std::uint32_t value = 0;
    for (std::size_t index = 2; index < text.size(); ++index) {
        const char character = text[index];
        unsigned int digit = 0;
        if (character >= '0' && character <= '9')
            digit = static_cast<unsigned int>(character - '0');
        else if (character >= 'a' && character <= 'f')
            digit = static_cast<unsigned int>(character - 'a' + 10);
        else if (character >= 'A' && character <= 'F')
            digit = static_cast<unsigned int>(character - 'A' + 10);
        else
            return false;
        if (value > 0x0FFFFFFF) return false;
        value = (value << 4) | digit;
    }
    if (value < 0x00010000) return false;
    address = value;
    return true;
}

inline bool ParseInteger(const std::string& text, int maximum, int& value) {
    if (text.empty() || text.size() > 9) return false;
    int parsed = 0;
    for (const char character : text) {
        if (character < '0' || character > '9') return false;
        parsed = parsed * 10 + (character - '0');
        if (parsed > maximum) return false;
    }
    value = parsed;
    return true;
}

inline bool ValidRequestId(const std::string& text) {
    if (text.size() != 32) return false;
    for (const char character : text)
        if (!((character >= '0' && character <= '9') || (character >= 'a' && character <= 'f')
              || (character >= 'A' && character <= 'F')))
            return false;
    return true;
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

inline bool Expired(const ProtocolRequest& request, std::uint64_t nowMs) {
    return nowMs >= request.deadlineMs;
}

template <class Clock, class Invoke>
bool InvokeBeforeDeadline(const ProtocolRequest& request, Clock clock, bool& invocationStarted, std::string& reason,
                          Invoke invoke) {
    if (Expired(request, clock())) {
        reason = "login_action_expired";
        return false;
    }
    invocationStarted = true;
    invoke();
    return true;
}

inline bool IdentityMatches(const ProtocolRequest& request, const std::string& instance, const std::string& run,
                            std::uint32_t pid) {
    return request.instance == instance && request.run == run && request.pid == pid;
}

inline bool CharacterSelectionMatches(std::uint32_t selected, std::uint32_t expected,
                                      const std::vector<std::uint32_t>& characters, std::uint32_t character) {
    if (character == 0 || selected != expected || expected >= characters.size() || characters[expected] != character)
        return false;
    std::size_t matches = 0;
    for (const auto candidate : characters)
        if (candidate == character) ++matches;
    return matches == 1;
}

inline bool SameCharacterSelectionSnapshot(const CharacterSelectionSnapshot& left,
                                           const CharacterSelectionSnapshot& right) {
    return left.login == right.login && left.step == right.step && left.transition == right.transition
           && left.pending == right.pending && left.window == right.window && left.windowVtable == right.windowVtable
           && left.windowOwner == right.windowOwner && left.buttonHandler == right.buttonHandler
           && left.characterArray == right.characterArray && left.selected == right.selected
           && left.characters == right.characters;
}

template <class Dispatch>
DispatchResult DispatchOnce(RequestGuard& guard, const ProtocolRequest& request, Dispatch dispatch) {
    if (!guard.Consume(request.requestId)) return {false, false, "login_action_duplicate_or_full"};
    std::string reason;
    const bool dispatched = dispatch(request, reason);
    if (reason.empty()) reason = dispatched ? "login_action_dispatched" : "login_action_rejected";
    return {dispatched, false, reason};
}

template <class Dispatch>
DispatchResult DispatchCurrentOnce(RequestGuard& guard, const ProtocolRequest& request, const std::string& instance,
                                   const std::string& run, std::uint32_t pid, std::uint64_t nowMs, Dispatch dispatch) {
    return DispatchOnce(guard, request, [&](const ProtocolRequest& claimed, std::string& reason) {
        if (!IdentityMatches(claimed, instance, run, pid)) {
            reason = "login_action_identity_changed";
            return false;
        }
        if (Expired(claimed, nowMs)) {
            reason = "login_action_expired";
            return false;
        }
        return dispatch(claimed, reason);
    });
}

// One ASCII line:
// `2 <instance> <run> <pid> <request_id> <deadline_ms> <action> <arg1> <arg2> <arg3>`.
// Arguments are Base64 or "-". The native consumer revalidates every identity
// field before dispatch and consumes a request ID at most once per process.
inline bool ParseRequestLine(const std::string& line, ProtocolRequest& request) {
    request = ProtocolRequest{};
    std::istringstream stream(line);
    std::string protocol;
    std::string pid;
    std::string deadline;
    std::string extra;
    if (!(stream >> protocol >> request.instance >> request.run >> pid >> request.requestId >> deadline
          >> request.action >> request.arguments[0] >> request.arguments[1] >> request.arguments[2])
        || protocol != "2" || (stream >> extra) || request.instance.empty() || request.run.empty()
        || !ValidRequestId(request.requestId))
        return false;
    for (const char value : request.requestId)
        if (value >= 'A' && value <= 'F') return false;
    std::uint64_t parsedPid = 0;
    if (!ParseUnsigned(pid, UINT32_MAX, parsedPid) || parsedPid == 0
        || !ParseUnsigned(deadline, UINT64_MAX, request.deadlineMs) || request.deadlineMs == 0)
        return false;
    request.pid = static_cast<std::uint32_t>(parsedPid);
    return true;
}

inline bool AddressArgument(const std::string& encoded, std::uint32_t& address) {
    std::string text;
    return DecodeBase64(encoded, text) && ParseAddress(text, address);
}

inline bool IntegerArgument(const std::string& encoded, int maximum, int& value) {
    std::string text;
    return DecodeBase64(encoded, text) && ParseInteger(text, maximum, value);
}

inline bool TextArgument(const std::string& encoded, std::string& text) {
    return DecodeBase64(encoded, text);
}

}
}
