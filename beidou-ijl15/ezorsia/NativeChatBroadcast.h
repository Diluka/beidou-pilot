// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"
#include <cstddef>
#include <cstdint>

namespace BeiDouBridge {
namespace NativeChatBroadcast {

// The receive adapter has checked the declared payload length. Data starts at the opcode.
void OnPacket(const unsigned char* data, std::size_t size);
MapleControl::Value Party(std::uint32_t character);

// Called from the game update hook. Polls the bot state file at a low
// frequency and broadcasts one chat line when the strategy mode changes.
void Tick();

} // namespace NativeChatBroadcast
} // namespace BeiDouBridge
