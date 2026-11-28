// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once
#include <string>
#include <sstream>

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
} }
