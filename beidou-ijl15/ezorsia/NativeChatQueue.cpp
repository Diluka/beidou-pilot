// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Outgoing chat queue.
//
// Chats go through the client's own send routine. The server drops a second
// chat packet that arrives within 200 ms of the previous one, so callers only
// enqueue and this queue paces delivery. The gap also keeps unrelated replies
// (whispers, announcements) from cancelling each other under the server
// throttle.
#include "stdafx.h"
#include "NativeChatQueue.h"

#include <array>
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
constexpr unsigned short kGeneralChatOpcode = 0x0031;
constexpr unsigned short kMultiChatOpcode = 0x0077;
constexpr unsigned short kChangeChannelOpcode = 0x0027;
constexpr unsigned short kWhisperSendOpcode = 0x0078;
constexpr unsigned char kWhisperSendFlag = 0x02 | 0x04; // whisper | request
constexpr unsigned char kFindRequestFlag = 0x01 | 0x04; // location | request

// The server validates string length in characters; at two bytes per CJK
// character this byte cap stays well below its 127-character limit.
constexpr std::size_t kMaxTextBytes = 120;
constexpr std::size_t kMaxQueueLength = 64;
// Larger margin above the server's 200 ms chat throttle: bursts of replies
// were being lost at 250 ms on real clients.
constexpr std::uint64_t kSendIntervalMs = 1000;

SendPacketFn sendPacket = reinterpret_cast<SendPacketFn>(kSendPacketAddress);

struct Entry {
    Channel channel = Channel::Public;
    std::string text;
    std::string target;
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

void AppendLog(const std::string& line) {
    const std::string directory = BridgeDirectory();
    if (directory.empty()) return;
    const std::string path = directory + "\\chat.log";
    HANDLE file = CreateFileA(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    const std::string record = line + "\r\n";
    DWORD written = 0;
    WriteFile(file, record.data(), static_cast<DWORD>(record.size()), &written, nullptr);
    CloseHandle(file);
}

const char* ChannelName(Channel channel) {
    switch (channel) {
    case Channel::Public:
        return "public";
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

// Server handlers read one string then a style byte (public chat), a recipient
// list (party chat) or a target string (whisper). The party variant sends an
// empty recipient list: the server still broadcasts to every party member.
bool SendEntry(const Entry& entry) {
    std::vector<unsigned char> payload;
    switch (entry.channel) {
    case Channel::Public:
        payload.push_back(static_cast<unsigned char>(kGeneralChatOpcode & 0xFF));
        payload.push_back(static_cast<unsigned char>((kGeneralChatOpcode >> 8) & 0xFF));
        AppendU16(payload, entry.text.size());
        AppendBytes(payload, entry.text);
        payload.push_back(0); // chat style
        break;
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
             std::function<bool()> stillValid, std::function<void()> onSent) {
    if (cp936Text.empty() || cp936Text.size() > kMaxTextBytes) return false;
    if (channel == Channel::Whisper && cp936WhisperTarget.empty()) return false;
    if (queue.size() >= kMaxQueueLength) return false;
    Entry entry;
    entry.channel = channel;
    entry.text = cp936Text;
    entry.target = cp936WhisperTarget;
    entry.stillValid = std::move(stillValid);
    entry.onSent = std::move(onSent);
    queue.push_back(std::move(entry));
    return true;
}

void Tick() {
    if (queue.empty()) return;
    const auto now = static_cast<std::uint64_t>(GetTickCount64());
    if (lastSendAt != 0 && now - lastSendAt < kSendIntervalMs) return;
    Entry entry = std::move(queue.front());
    queue.pop_front();
    if (entry.stillValid && !entry.stillValid()) return;
    if (SendEntry(entry)) {
        if (entry.onSent) entry.onSent();
        lastSendAt = now;
        AppendLog(Timestamp() + " chat sent: " + ChannelName(entry.channel));
    }
}

} // namespace NativeChatQueue
} // namespace BeiDouBridge
