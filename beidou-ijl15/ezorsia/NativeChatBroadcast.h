// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

namespace BeiDouBridge {
namespace NativeChatBroadcast {

// Called from the game update hook. Polls the bot state file at a low
// frequency and broadcasts one chat line when the strategy mode changes.
void Tick();

} // namespace NativeChatBroadcast
} // namespace BeiDouBridge
