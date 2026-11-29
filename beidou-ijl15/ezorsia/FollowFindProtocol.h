// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <string>
#include <sstream>
#include <cstdint>
#include <unordered_set>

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
inline bool CanSend(const Identity& request, const Identity& active, bool pending,
                    unsigned long long elapsed, unsigned int from, unsigned int current) {
    return pending && elapsed <= 8000 && from != 0 && from == current && Matches(request, active);
}
// The wire response has a name but no request ID. A sent request that times
// out poisons that name for this process lifetime, even if its reply arrives later.
struct FindFlight {
    std::uint64_t generation = 0;
    std::uint64_t started = 0;
    bool pending = false;
    bool sent = false;
    std::string target;
    std::unordered_set<std::string> uncertain;

    bool Begin(const std::string& name, std::uint64_t now) {
        if (pending || uncertain.count(name)) return false;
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
    void Finish(bool timedOut) {
        if (pending && sent && timedOut) uncertain.insert(target);
        pending = false;
        sent = false;
    }
};
} }
