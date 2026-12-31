// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include <string>

namespace MapleControl {

// Local attribution only; never part of a packet or proof of authority.
struct ChatMetadata {
    std::string source = "script";
    std::string replyTo;
    std::string scriptId{}; // Set by TickRuntime for director diagnostics only.
};

} // namespace MapleControl
