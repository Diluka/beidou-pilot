// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Outgoing chat queue.
//
// Chats go through the client's own send routine. The server drops a second
// chat packet that arrives within 200 ms of the previous one, so callers only
// enqueue and this queue paces delivery.
#include "stdafx.h"
#include "NativeChatQueue.h"
#include "NativeChatReply.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <string>
#include <utility>
#include <vector>

namespace BeiDouBridge {
namespace NativeChatQueue {
namespace {

struct OutPacket {
    int loopback;

    union {
        unsigned char* data;
        void* unknown;
        unsigned short* header;
    };

    unsigned long size;
    unsigned int offset;
    int encryptedByShanda;
};

using SendPacketFn = void(__fastcall*)(void* socket, void* unused, OutPacket* packet);

// Client V17 addresses verified by the existing receive/send hooks.
constexpr std::uint32_t kClientSocketAddress = 0x00BE7914;
constexpr std::uint32_t kSendPacketAddress = 0x0049637B;

// Client-to-server chat opcodes from the server packet handlers.
constexpr unsigned short kMultiChatOpcode = 0x0077;
constexpr unsigned short kChangeChannelOpcode = 0x0027;
constexpr unsigned short kWhisperSendOpcode = 0x0078;
constexpr unsigned char kWhisperSendFlag = 0x02 | 0x04; // whisper | request
constexpr unsigned char kFindRequestFlag = 0x01 | 0x04; // location | request

constexpr std::size_t kMaxQueueLength = 64;
// Larger margin above the server's 200 ms chat throttle: bursts of replies
// were being lost at 250 ms on real clients.
constexpr std::uint64_t kSendIntervalMs = 1000;

SendPacketFn sendPacket = reinterpret_cast<SendPacketFn>(kSendPacketAddress);

struct Entry {
    Channel channel = Channel::Whisper;
    std::string text;
    std::string target;
    MapleControl::ChatMetadata meta;
    std::function<bool()> stillValid;
    std::function<void()> onSent;
};

std::deque<Entry> queue;
std::uint64_t lastSendAt = 0;

std::string BridgeDirectory() {
    std::array<char, MAX_PATH> value{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_BRIDGE_DIR", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    return std::string(value.data(), length);
}

std::string Timestamp() {
    SYSTEMTIME now{};
    GetLocalTime(&now);
    std::array<char, 64> text{};
    sprintf_s(text.data(), text.size(), "%04d-%02d-%02d %02d:%02d:%02d.%03d", static_cast<int>(now.wYear),
              static_cast<int>(now.wMonth), static_cast<int>(now.wDay), static_cast<int>(now.wHour),
              static_cast<int>(now.wMinute), static_cast<int>(now.wSecond), static_cast<int>(now.wMilliseconds));
    return std::string(text.data());
}

void AppendRecord(const char* path, const char* bytes, DWORD length) {
    HANDLE file = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    WriteFile(file, bytes, length, &written, nullptr);
    CloseHandle(file);
}

void AppendLog(const std::string& line) {
    const std::string directory = BridgeDirectory();
    if (directory.empty()) return;
    const std::string record = line + "\r\n";
    AppendRecord((directory + "\\chat.log").c_str(), record.data(), static_cast<DWORD>(record.size()));
}

const char* ChannelName(Channel channel) {
    switch (channel) {
    case Channel::Party:
        return "party";
    case Channel::Whisper:
        return "whisper";
    case Channel::Find:
        return "find";
    case Channel::ChangeChannel:
        return "change-channel";
    }
    return "unknown";
}

// Best effort only: a failed rotation or append must not affect the queue or its receipts.
void TraceDirector(Channel channel, const MapleControl::ChatMetadata& meta, const char* event) {
    if (meta.source != "director" || (channel != Channel::Party && channel != Channel::Whisper)) return;
    const auto validId = [](const std::string& id) {
        return !id.empty() && id.size() <= 128
               && id.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
                      == std::string::npos;
    };
    if (!validId(meta.scriptId) || !validId(meta.replyTo)) return;

    const auto elapsed = std::chrono::system_clock::now().time_since_epoch();
    const auto now = std::chrono::duration_cast<std::chrono::milliseconds>(elapsed).count();
    std::array<char, 384> line{};
    const int length =
        sprintf_s(line.data(), line.size(), "%lld %s %s %s %s %zu\n", static_cast<long long>(now),
                  meta.scriptId.c_str(), meta.replyTo.c_str(), ChannelName(channel), event, queue.size());
    if (length <= 0) return;

    constexpr char path[] = "Z:\\work\\bot\\director-native.log";
    constexpr DWORD limit = 128 * 1024;
    WIN32_FILE_ATTRIBUTE_DATA attributes{};
    if (GetFileAttributesExA(path, GetFileExInfoStandard, &attributes)) {
        if ((attributes.nFileSizeHigh || attributes.nFileSizeLow > limit - static_cast<DWORD>(length))
            && !MoveFileExA(path, "Z:\\work\\bot\\director-native.log.1", MOVEFILE_REPLACE_EXISTING))
            return;
    } else if (GetLastError() != ERROR_FILE_NOT_FOUND) {
        return;
    }
    AppendRecord(path, line.data(), static_cast<DWORD>(length));
}

void AppendU16(std::vector<unsigned char>& payload, std::size_t value) {
    payload.push_back(static_cast<unsigned char>(value & 0xFF));
    payload.push_back(static_cast<unsigned char>((value >> 8) & 0xFF));
}

void AppendBytes(std::vector<unsigned char>& payload, const std::string& value) {
    payload.insert(payload.end(), value.begin(), value.end());
}

bool SendPayload(const std::vector<unsigned char>& payload) {
    const auto socket = *reinterpret_cast<const std::uint32_t*>(kClientSocketAddress);
    if (socket == 0) return false;
    OutPacket packet{};
    packet.loopback = 0;
    packet.data = const_cast<unsigned char*>(payload.data());
    packet.size = static_cast<unsigned long>(payload.size());
    packet.offset = 0;
    packet.encryptedByShanda = 0;
    sendPacket(reinterpret_cast<void*>(socket), nullptr, &packet);
    return true;
}

// The server broadcasts party chat to all members even with an empty recipient list.
bool SendEntry(const Entry& entry) {
    std::vector<unsigned char> payload;
    switch (entry.channel) {
    case Channel::Party:
        payload.push_back(static_cast<unsigned char>(kMultiChatOpcode & 0xFF));
        payload.push_back(static_cast<unsigned char>((kMultiChatOpcode >> 8) & 0xFF));
        payload.push_back(1); // type 1 = party
        payload.push_back(0); // recipient count: server broadcasts to the whole party
        AppendU16(payload, entry.text.size());
        AppendBytes(payload, entry.text);
        break;
    case Channel::Whisper:
        payload.push_back(static_cast<unsigned char>(kWhisperSendOpcode & 0xFF));
        payload.push_back(static_cast<unsigned char>((kWhisperSendOpcode >> 8) & 0xFF));
        payload.push_back(kWhisperSendFlag);
        AppendU16(payload, entry.target.size());
        AppendBytes(payload, entry.target);
        AppendU16(payload, entry.text.size());
        AppendBytes(payload, entry.text);
        break;
    case Channel::Find:
        payload.push_back(static_cast<unsigned char>(kWhisperSendOpcode & 0xFF));
        payload.push_back(static_cast<unsigned char>((kWhisperSendOpcode >> 8) & 0xFF));
        payload.push_back(kFindRequestFlag);
        AppendU16(payload, entry.text.size());
        AppendBytes(payload, entry.text);
        break;
    case Channel::ChangeChannel:
        payload.push_back(static_cast<unsigned char>(kChangeChannelOpcode & 0xFF));
        payload.push_back(static_cast<unsigned char>((kChangeChannelOpcode >> 8) & 0xFF));
        payload.push_back(static_cast<unsigned char>(entry.text.empty() ? 0 : entry.text[0]));
        payload.push_back(0);
        payload.push_back(0);
        payload.push_back(0);
        payload.push_back(0);
        break;
    }
    return SendPayload(payload);
}

} // namespace

bool EnqueueChangeChannel(std::uint32_t zeroBasedChannel) {
    if (zeroBasedChannel > 0xFF) return false;
    if (queue.size() >= kMaxQueueLength) return false;
    Entry entry;
    entry.channel = Channel::ChangeChannel;
    entry.text = std::string(1, static_cast<char>(zeroBasedChannel));
    queue.push_back(std::move(entry));
    return true;
}

bool Enqueue(Channel channel, const std::string& cp936Text, const std::string& cp936WhisperTarget,
             std::function<bool()> stillValid, std::function<void()> onSent, const MapleControl::ChatMetadata& meta) {
    if (cp936Text.empty() || cp936Text.size() > MaxTextBytes) return false;
    if (channel == Channel::Whisper && cp936WhisperTarget.empty()) return false;
    if (queue.size() >= kMaxQueueLength) {
        TraceDirector(channel, meta, "native_full");
        return false;
    }
    Entry entry;
    entry.channel = channel;
    entry.text = cp936Text;
    entry.target = cp936WhisperTarget;
    entry.meta = meta;
    entry.stillValid = std::move(stillValid);
    entry.onSent = std::move(onSent);
    queue.push_back(std::move(entry));
    TraceDirector(channel, meta, "native_queued");
    return true;
}

void Tick() {
    if (queue.empty()) return;
    const auto now = static_cast<std::uint64_t>(GetTickCount64());
    if (lastSendAt != 0 && now - lastSendAt < kSendIntervalMs) return;
    Entry entry = std::move(queue.front());
    queue.pop_front();
    if (entry.stillValid && !entry.stillValid()) {
        if (entry.channel == Channel::Party) TraceDirector(entry.channel, entry.meta, "native_party_changed");
        return;
    }
    if (SendEntry(entry)) {
        if (entry.channel == Channel::Whisper || entry.channel == Channel::Party)
            NativeChatReply::OnChatSent(entry.channel, entry.target, entry.text, entry.meta);
        if (entry.onSent) entry.onSent();
        lastSendAt = now;
        TraceDirector(entry.channel, entry.meta, "native_sent");
        AppendLog(Timestamp() + " chat sent: " + ChannelName(entry.channel));
    } else {
        TraceDirector(entry.channel, entry.meta, "native_failed");
    }
}

} // namespace NativeChatQueue
} // namespace BeiDouBridge
