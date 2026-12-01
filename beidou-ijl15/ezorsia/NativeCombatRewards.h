// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>

namespace BeiDouBridge {
namespace NativeCombatRewards {

// BeiDou 1.12 SHOW_STATUS_INFO starts at the opcode (no transport header).
// Type 3, inChat=false is sent once per awarded monster by Monster's reward
// path. The white flag requires a personal damage share; neither the flag nor
// the reward identifies the final attacker. Yellow rewards stay unknown here.
inline std::uint64_t Parse(const unsigned char* data, std::size_t size) {
    if (size < 36 || data[0] != 0x27 || data[1] != 0 || data[2] != 3 || data[3] != 1 || data[8] != 0) return 0;
    const auto read = [data](std::size_t pos) -> std::uint32_t {
        return std::uint32_t(data[pos]) | (std::uint32_t(data[pos + 1]) << 8) | (std::uint32_t(data[pos + 2]) << 16)
               | (std::uint32_t(data[pos + 3]) << 24);
    };
    const auto gain = read(4), party = read(20), equipment = read(24);
    if (gain == 0 || gain > 0x7fffffff || party > 0x7fffffff || equipment > 0x7fffffff) return 0;
    return std::uint64_t(gain) + party + equipment;
}

// Called by the existing decoded packet receive path. Binds to live scene
// identity before retaining one bounded record per server notification.
void Record(std::uint64_t experience);

} // namespace NativeCombatRewards
} // namespace BeiDouBridge
