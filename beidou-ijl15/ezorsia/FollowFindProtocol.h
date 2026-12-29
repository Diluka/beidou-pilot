// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <string>
#include <sstream>
#include <cstdint>
#include <unordered_map>

namespace BeiDouBridge { namespace FollowFindProtocol {
struct Identity { std::string id; std::string target; };

inline bool ParseIdentity(const std::string& text, Identity& value) {
    Identity parsed;
    bool sawId = false, sawTarget = false;
    std::istringstream input(text);
    std::string line;
    while (std::getline(input, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.compare(0, 3, "id=") == 0 && !sawId) {
            sawId = true;
            parsed.id = line.substr(3);
        } else if (line.compare(0, 7, "target=") == 0 && !sawTarget) {
            sawTarget = true;
            parsed.target = line.substr(7);
        } else return false;
    }
    if (parsed.id.empty() || parsed.id.size() > 128 || parsed.target.empty() || parsed.target.size() > 64) return false;
    for (const char c : parsed.id)
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-')) return false;
    for (const unsigned char c : parsed.target) if (c < 32 || c == 127) return false;
    value = parsed;
    return true;
}
inline bool Matches(const Identity& left, const Identity& right) {
    return left.id == right.id && left.target == right.target;
}
inline std::string Result(const Identity& request, const std::string& status) {
    return "id=" + request.id + "\ntarget=" + request.target + "\nstatus=" + status + "\n";
}
inline std::string LocationResult(const Identity& request, std::uint32_t from, unsigned char type,
                                  std::uint32_t field) {
    if (type == 1 && field > 0 && field < 999999999) {
        if (field == from) return Result(request, "same_map");
        return Result(request, "located") + "from=" + std::to_string(from) + "\ngoal=" + std::to_string(field) + "\n";
    }
    if (type == 3) return Result(request, "different_channel");
    if (type == 2) return Result(request, "cash_shop");
    if (type == 0) return Result(request, "itc");
    return Result(request, "invalid");
}
inline bool CanSend(const Identity& request, const Identity& active, bool pending,
                    unsigned long long elapsed, unsigned int from, unsigned int current) {
    return pending && elapsed <= 8000 && from != 0 && from == current && Matches(request, active);
}
// The wire response has a name but no request ID. A sent request that times
// out blocks that name briefly; after the cooldown a new explicit request may
// retry. The old generation can no longer be consumed as the new result.
struct FindFlight {
    std::uint64_t generation = 0;
    std::uint64_t started = 0;
    bool pending = false;
    bool sent = false;
    std::string target;
    static constexpr std::uint64_t UNCERTAIN_COOLDOWN_MS = 10000;
    std::unordered_map<std::string, std::uint64_t> uncertain_until;

    bool Begin(const std::string& name, std::uint64_t now) {
        if (pending) return false;
        const auto blocked = uncertain_until.find(name);
        if (blocked != uncertain_until.end()) {
            if (now < blocked->second) return false;
            uncertain_until.erase(blocked);
        }
        ++generation;
        started = now;
        pending = true;
        sent = false;
        target = name;
        return true;
    }
    bool Current(std::uint64_t token, std::uint64_t now) const {
        return pending && generation == token && now - started <= 8000;
    }
    bool Accept(const std::string& name, std::uint64_t now) const {
        return Current(generation, now) && sent && target == name;
    }
    bool Expired(std::uint64_t now) const { return pending && now - started > 8000; }
    void Finish(bool timedOut, std::uint64_t now = 0) {
        if (pending && sent && timedOut) uncertain_until[target] = now + UNCERTAIN_COOLDOWN_MS;
        pending = false;
        sent = false;
    }
};
} }
