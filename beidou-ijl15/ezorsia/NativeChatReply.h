// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"

namespace BeiDouBridge {
namespace NativeChatReply {

// The first poll takes over incoming whispers and party messages from the
// legacy handler. TickRuntime owns the reader's lifetime. All strings are UTF-8.
MapleControl::Value PollChat();
void ReleaseChat();
MapleControl::Value ChatInfo();
bool SendChat(const std::string& target, const std::string& text, std::string& error);

// Reads a decoded packet without changing the client's normal dispatch.
void OnPacket(void* packet);

// Advances delayed chat work from the game update hook: forwards external
// quest-supervisor replies and supply-supervisor replies, completes summon
// requests (location lookup, route generation, bot travel command), and
// enforces the lookup timeout.
void Tick();

} // namespace NativeChatReply
} // namespace BeiDouBridge
