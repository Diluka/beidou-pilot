// SPDX-License-Identifier: AGPL-3.0-or-later
// Strategy-change announcements are independent of party commands.
#include "stdafx.h"
#include "NativeChatBroadcast.h"
#include "AgentBridge.h"
#include "NativeChatQueue.h"
#include "NativeParty.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

namespace BeiDouBridge {
namespace NativeChatBroadcast {
namespace {

constexpr std::uint32_t kPollIntervalMs = 1000;
constexpr std::uint32_t kAnnounceIntervalMs = 2000;
constexpr std::size_t kMaxChatBytes = 120;
constexpr std::size_t kLogLimitBytes = 1024 * 1024;

std::string lastMode;
std::uint64_t lastPollAt = 0;
std::uint64_t lastAnnounceAt = 0;
bool announcedOnce = false;

std::string BridgeDirectory() {
    std::array<char, MAX_PATH> value{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_BRIDGE_DIR", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    return std::string(value.data(), length);
}

// Announcement literals are CP936 for the chat packet; the log file is UTF-8
// like the rest of the bridge logs.
std::string Cp936ToUtf8(const std::string& text) {
    if (text.empty()) return {};
    const int wideCount =
        MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0);
    if (wideCount <= 0) return {};
    std::wstring wide(wideCount, L'\0');
    MultiByteToWideChar(936, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), &wide[0], wideCount);
    const int utf8Count = WideCharToMultiByte(CP_UTF8, 0, wide.data(), wideCount, nullptr, 0, nullptr, nullptr);
    if (utf8Count <= 0) return {};
    std::string result(utf8Count, '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), wideCount, &result[0], utf8Count, nullptr, nullptr);
    return result;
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
    WIN32_FILE_ATTRIBUTE_DATA attributes{};
    if (GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &attributes) && attributes.nFileSizeHigh == 0
        && attributes.nFileSizeLow > kLogLimitBytes) {
        DeleteFileA(path.c_str());
    }
    HANDLE file = CreateFileA(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    const std::string record = line + "\r\n";
    DWORD written = 0;
    WriteFile(file, record.data(), static_cast<DWORD>(record.size()), &written, nullptr);
    CloseHandle(file);
}

// Reads the mode field from the bot state projection. The bot writes compact
// JSON with fixed key order; only this one value is needed.
std::string ReadBotMode() {
    HANDLE file =
        CreateFileA("Z:\\work\\bot\\state.json", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return {};
    std::array<char, 8192> buffer{};
    DWORD read = 0;
    const bool complete = ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size() - 1), &read, nullptr) != 0;
    CloseHandle(file);
    if (!complete) return {};
    buffer[read] = '\0';
    static const char* const key = "\"mode\":\"";
    const char* start = std::strstr(buffer.data(), key);
    if (start == nullptr) return {};
    start += std::strlen(key);
    const char* end = std::strchr(start, '"');
    if (end == nullptr) return {};
    return std::string(start, static_cast<std::size_t>(end - start));
}

// CP936 literals: the bridge is built with /execution-charset:.936, and the
// chat packet body is CP936 to match the server string decoder.
std::string ModeAnnouncement(const std::string& mode) {
    if (mode == "recover") return "策略切换：恢复中";
    if (mode == "idle") return "策略切换：待机";
    if (mode == "follow") return "策略切换：跟随中";
    if (mode == "hunt") return "策略切换：开始狩猎";
    if (mode == "dead") return "策略切换：死亡等待复活";
    if (mode == "travel") return "策略切换：正在赶路";
    return {};
}

// Everyone on the map always gets the announcement. When the character is in
// a party an extra copy goes to the party channel. The shared chat queue
// spaces the two packets past the server's 200 ms throttle, so the caller does
// not need to schedule anything.
bool Broadcast(const std::string& cp936) {
    if (cp936.empty() || cp936.size() > kMaxChatBytes) return false;
    const bool publicQueued = NativeChatQueue::Enqueue(NativeChatQueue::Channel::Public, cp936);
    if (NativeParty::Joined(AgentBridge::CurrentCharacterId()))
        NativeChatQueue::Enqueue(NativeChatQueue::Channel::Party, cp936);
    return publicQueued;
}

} // namespace

void Tick() {
    const auto now = static_cast<std::uint64_t>(GetTickCount64());
    if (lastPollAt != 0 && now - lastPollAt < kPollIntervalMs) return;
    lastPollAt = now;
    const std::string mode = ReadBotMode();
    if (mode.empty()) return;
    if (lastMode.empty()) {
        lastMode = mode;
        return;
    }
    if (mode == lastMode) return;
    lastMode = mode;
    if (announcedOnce && now - lastAnnounceAt < kAnnounceIntervalMs) return;
    const std::string announcement = ModeAnnouncement(mode);
    if (announcement.empty()) return;
    if (!Broadcast(announcement)) {
        AppendLog(Timestamp() + " strategy announcement skipped: send failed for mode " + mode);
        return;
    }
    lastAnnounceAt = now;
    announcedOnce = true;
    AppendLog(Timestamp() + " strategy announced: " + Cp936ToUtf8(announcement) + " [mode " + mode + ", party "
              + (NativeParty::Joined(AgentBridge::CurrentCharacterId()) ? "yes]" : "no]"));
}

} // namespace NativeChatBroadcast
} // namespace BeiDouBridge
