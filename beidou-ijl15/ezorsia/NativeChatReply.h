// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "NativeChatQueue.h"
#include "Observation.h"

#include <deque>
#include <utility>

namespace BeiDouBridge {
namespace NativeChatReply {

// TickRuntime keeps reception open across an explicit handoff and drops unmatched batches.
class Inbox {
public:
    enum class Delivery { Ignored, Queued, DroppedOldest };

    Delivery Receive(const char* channel, const std::string& sender, const std::string& text, std::size_t bytes,
                     const std::string& id, std::uint64_t created, std::uint64_t partyGeneration = 0) {
        if (!listening || sender.empty() || text.empty() || sender.find_first_of("\r\n\0", 0, 3) != std::string::npos
            || text.find_first_of("\r\n\0", 0, 3) != std::string::npos)
            return Delivery::Ignored;
        auto message = MapleControl::Value::Object({{"id", id},
                                                    {"created_ms", created},
                                                    {"channel", channel},
                                                    {"sender", sender},
                                                    {"text", text},
                                                    {"bytes", bytes}});
        if (partyGeneration) message["party_generation"] = partyGeneration;
        return Push(messages, std::move(message));
    }

    Delivery RecordSent(NativeChatQueue::Channel channel, const std::string& target, const std::string& text,
                        const std::string& id, std::uint64_t created, std::uint64_t partyGeneration,
                        const MapleControl::ChatMetadata& meta = {}) {
        const bool party = channel == NativeChatQueue::Channel::Party;
        if (!listening || text.empty() || (!party && target.empty())) return Delivery::Ignored;
        auto message = MapleControl::Value::Object(
            {{"id", id}, {"created_ms", created}, {"channel", party ? "party" : "whisper"}, {"text", text}});
        message["source"] = meta.source;
        if (!meta.replyTo.empty()) message["reply_to"] = meta.replyTo;
        if (party)
            message["party_generation"] = partyGeneration;
        else
            message["target"] = target;
        return Push(sent, std::move(message));
    }

    MapleControl::Value Poll() {
        listening = true;
        return Drain(messages);
    }

    MapleControl::Value Sent() { return Drain(sent); }

    void Release() {
        listening = false;
        messages.clear();
        sent.clear();
    }

private:
    using Queue = std::deque<MapleControl::Value>;

    static Delivery Push(Queue& queue, MapleControl::Value message) {
        const bool full = queue.size() == 64;
        if (full) queue.pop_front();
        queue.push_back(std::move(message));
        return full ? Delivery::DroppedOldest : Delivery::Queued;
    }

    static MapleControl::Value Drain(Queue& messages) {
        auto batch = MapleControl::Value::Array();
        for (auto& message : messages) batch.Add(std::move(message));
        messages.clear();
        return batch;
    }

    bool listening = false;
    Queue messages, sent;
};

// TickRuntime owns the reader's lifetime. All strings are UTF-8.
MapleControl::Value PollChat();
MapleControl::Value SentChat();
void OnChatSent(NativeChatQueue::Channel channel, const std::string& cp936Target, const std::string& cp936Text,
                const MapleControl::ChatMetadata& meta);
void ReleaseChat();
MapleControl::Value ChatInfo();
bool SendChat(const std::string& target, const std::string& text, const MapleControl::ChatMetadata& meta,
              std::string& error);

// Reads a decoded packet without changing the client's normal dispatch.
void OnPacket(void* packet);

// Forward asynchronous service replies and complete explicit player lookups.
void Tick();

} // namespace NativeChatReply
} // namespace BeiDouBridge
