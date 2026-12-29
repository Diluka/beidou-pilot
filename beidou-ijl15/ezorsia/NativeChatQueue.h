// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "ChatMetadata.h"

#include <cstddef>
#include <cstdint>
#include <string>
#include <functional>

namespace BeiDouBridge {
namespace NativeChatQueue {

enum class Channel { Party, Whisper, Find, ChangeChannel };
// CP936 byte cap, also below the server's 127-character limit.
constexpr std::size_t MaxTextBytes = 120;

// Queues one chat line for delivery through the client's native send routine.
//
// Callers never deal with the server throttle: the queue drains in FIFO order
// with a safe gap between packets, because the server drops a second chat
// packet that arrives within 200 ms of the previous one. Texts are CP936, the
// packet string encoding used by the server.
//
// whisperTarget is the recipient name in CP936 and is only used for Channel::Whisper.
// Channel::Find sends a whisper-protocol location query for the name in cp936Text
// (the server answers through the same whisper opcode with a location result).
// Returns false when the text is too long or the queue is full.
bool Enqueue(Channel channel, const std::string& cp936Text, const std::string& cp936WhisperTarget = {},
             std::function<bool()> stillValid = {}, std::function<void()> onSent = {},
             const MapleControl::ChatMetadata& meta = {});

// Queues a channel switch request (RecvOpcode.CHANGE_CHANNEL). The value is the
// zero-based in-packet channel index (display channel minus one).
bool EnqueueChangeChannel(std::uint32_t zeroBasedChannel);

// Drains at most one queued line per call when the throttle window has passed.
// Must be called from the game update thread.
void Tick();

} // namespace NativeChatQueue
} // namespace BeiDouBridge
