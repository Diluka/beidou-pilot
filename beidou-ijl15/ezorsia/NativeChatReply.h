// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "Observation.h"

#include <deque>
#include <utility>

namespace BeiDouBridge {
namespace NativeChatReply {

// Only messages received during the current tick reader's lifetime are visible.
class Inbox {
public:
    enum class Delivery { Ignored, Queued, DroppedOldest };

    Delivery Receive(const char* channel, const std::string& sender, const std::string& text, std::size_t bytes,
                     const std::string& id, std::uint64_t created, std::uint64_t partyGeneration = 0) {
        if (!listening || sender.empty() || text.empty() || sender.find_first_of("\r\n\0", 0, 3) != std::string::npos
            || text.find_first_of("\r\n\0", 0, 3) != std::string::npos)
            return Delivery::Ignored;
        const bool full = messages.size() == 64;
        if (full) messages.pop_front();
        messages.push_back(MapleControl::Value::Object({{"id", id},
                                                        {"created_ms", created},
                                                        {"channel", channel},
                                                        {"sender", sender},
                                                        {"text", text},
                                                        {"bytes", bytes}}));
        if (partyGeneration) messages.back()["party_generation"] = partyGeneration;
        return full ? Delivery::DroppedOldest : Delivery::Queued;
    }

    MapleControl::Value Poll() {
        listening = true;
        auto batch = MapleControl::Value::Array();
        for (auto& message : messages) batch.Add(std::move(message));
        messages.clear();
        return batch;
    }

    void Release() {
        listening = false;
        messages.clear();
    }

private:
    bool listening = false;
    std::deque<MapleControl::Value> messages;
};

// TickRuntime owns the reader's lifetime. All strings are UTF-8.
MapleControl::Value PollChat();
void ReleaseChat();
MapleControl::Value ChatInfo();
bool SendChat(const std::string& target, const std::string& text, std::string& error);

// Reads a decoded packet without changing the client's normal dispatch.
void OnPacket(void* packet);

// Forward asynchronous service replies and complete explicit player lookups.
void Tick();

} // namespace NativeChatReply
} // namespace BeiDouBridge
