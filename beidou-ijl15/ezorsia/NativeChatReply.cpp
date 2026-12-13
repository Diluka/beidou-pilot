// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Native chat transport and legacy command handler.
//
// The client dispatches every decoded channel packet through one routine. The
// whisper opcode is part of the field packet set, so an incoming whisper passes
// that routine before the field handler. This module reads the packet,
// forwarding whispers and party messages to the active Lua reader. Without a
// reader the original native commands remain available for the legacy bot.
#include "stdafx.h"
#include "NativeChatReply.h"
#include "ChatShortcuts.h"
#include "FollowFindProtocol.h"
#include "AgentBridge.h"
#include "NativeChatQueue.h"
#include "NativeBuffs.h"
#include "NativeObservation.h"

#include "../../shared/img/ImgResources.h"

#include <algorithm>
#include <array>
#include <cstdlib>
#include <sstream>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace BeiDouBridge {
namespace NativeChatReply {
namespace {

// Decoded packet view matching the client's CInPacket layout used by the
// existing receive hook. The decoded buffer starts with a four-byte channel
// frame header; the two-byte opcode follows it and the payload starts at
// Data + 6.
struct InPacket {
    bool loopback;
    int state;
    void* data;
    unsigned long size;
    unsigned short rawSeq;
    unsigned short dataLen;
    unsigned short unknown;
    unsigned int offset;
    void* unknownTail;
};

// Client V17 receive opcodes verified by the existing receive hook.
constexpr unsigned short kWhisperReceiveOpcode = 0x0087;
constexpr unsigned char kWhisperReceiveFlag = 0x02 | 0x10; // whisper | receive
constexpr unsigned short kMultiChatReceiveOpcode = 0x0086;
constexpr unsigned char kPartyChatMode = 1;

constexpr std::uint32_t kMinimumReplyIntervalMilliseconds = 1500;
constexpr std::size_t kLogLimitBytes = 1024 * 1024;

std::uint32_t lastReplyAt = 0;
bool repliedOnce = false;
// Summon flow: #过来 queues a location lookup, then the result is turned into a
// follow (same map) or a travel route (same channel, other map) on the next tick.
bool summonPending = false;
FollowFindProtocol::FindFlight findFlight;
bool summonResultReady = false;
unsigned char summonResultType = 0;
std::uint32_t summonResultField = 0;
std::uint64_t summonRequestAt = 0;
std::string summonRequesterGbk;
std::string summonRequesterUtf8;
// Caller of the travel in progress, used to report the bot outcome later.
std::string summonCallerGbk;
// Summon travel route: map sequence (including start and goal) plus the last map
// already reported, used to announce progress per map.
std::vector<std::uint32_t> summonRouteMaps;
std::uint32_t summonTargetMap = 0;
std::uint32_t lastTravelMapId = 0;
std::string followRequestId;
std::unordered_set<std::string> handledFollowRequestIds;
std::uint32_t followRequestMap = 0;
std::uint64_t lastFollowPollAt = 0;

std::string DataRoot() {
    std::array<char, MAX_PATH> value{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_DATA_ROOT", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    return std::string(value.data(), length);
}

std::string BridgeDirectory() {
    std::array<char, MAX_PATH> value{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_BRIDGE_DIR", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    return std::string(value.data(), length);
}

std::string GbkToUtf8(const std::string& text) {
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

std::string Utf8ToGbk(const std::string& text) {
    if (text.empty()) return {};
    const int wideCount =
        MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0);
    if (wideCount <= 0) return {};
    std::wstring wide(wideCount, L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), &wide[0], wideCount);
    const int gbkCount = WideCharToMultiByte(936, 0, wide.data(), wideCount, nullptr, 0, nullptr, nullptr);
    if (gbkCount <= 0) return {};
    std::string result(gbkCount, '\0');
    WideCharToMultiByte(936, 0, wide.data(), wideCount, &result[0], gbkCount, nullptr, nullptr);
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

struct MapNames {
    std::string mapName;
    std::string streetName;
};

// String/Map.img groups map ids under region nodes (victoria, ossyria, ...),
// so the map id node is a descendant of the image root, not a direct child.
bool FindMapNode(const BeidouImgDirectory* image, std::uint32_t first, std::uint32_t count, const std::string& key,
                 BeidouImgNodeInfo& found) {
    for (std::uint32_t index = first; index < first + count; ++index) {
        BeidouImgNodeInfo node{};
        if (!beidou_img_directory_node(image, index, &node)) continue;
        std::size_t nameLength = 0;
        const char* name = beidou_img_directory_string(image, node.name_string_id, &nameLength);
        if (name != nullptr && std::string(name, nameLength) == key) {
            found = node;
            return true;
        }
        if (node.type == BEIDOU_IMG_NODE_NONE && node.child_count > 0
            && FindMapNode(image, node.children, node.child_count, key, found))
            return true;
    }
    return false;
}

// Reads mapName/streetName from the local String/Map resource. The IMG decoder
// returns UTF-8 text. A missing resource, id or property yields an empty name
// and the caller falls back to the map id.
MapNames ReadMapNames(std::uint32_t mapId) {
    MapNames result;
    const std::string root = DataRoot();
    if (root.empty() || mapId == 0) {
        AppendLog(Timestamp() + " map name lookup skipped: data root or map id unavailable");
        return result;
    }
    const std::string path = root + "\\String\\Map.img";
    std::array<char, 512> message{};
    BeidouImgDirectory* opened = nullptr;
    if (!beidou_img_file_open(path.c_str(), &opened, message.data(), message.size())) {
        AppendLog(Timestamp() + " map name lookup failed: cannot open " + path + " :: " + std::string(message.data()));
        return result;
    }
    const std::unique_ptr<BeidouImgDirectory, decltype(&beidou_img_directory_close)> image(opened,
                                                                                           beidou_img_directory_close);
    BeidouImgNodeInfo imageRoot{};
    if (!beidou_img_directory_node(image.get(), 0, &imageRoot)) {
        AppendLog(Timestamp() + " map name lookup failed: image root unavailable");
        return result;
    }
    BeidouImgNodeInfo mapNode{};
    if (!FindMapNode(image.get(), imageRoot.children, imageRoot.child_count, std::to_string(mapId), mapNode)) {
        AppendLog(Timestamp() + " map name lookup failed: map id not found in " + path);
        return result;
    }
    for (std::uint32_t child = mapNode.children; child < mapNode.children + mapNode.child_count; ++child) {
        BeidouImgNodeInfo property{};
        if (!beidou_img_directory_node(image.get(), child, &property)) continue;
        if (property.type != BEIDOU_IMG_NODE_STRING) continue;
        std::size_t propertyNameLength = 0;
        const char* propertyName =
            beidou_img_directory_string(image.get(), property.name_string_id, &propertyNameLength);
        std::size_t valueLength = 0;
        const char* value = beidou_img_directory_string(image.get(), property.value_string_id, &valueLength);
        if (propertyName == nullptr || value == nullptr) continue;
        const std::string propertyString(propertyName, propertyNameLength);
        if (propertyString == "mapName")
            result.mapName.assign(value, valueLength);
        else if (propertyString == "streetName")
            result.streetName.assign(value, valueLength);
    }
    return result;
}

std::string MapDescription(std::uint32_t mapId) {
    static std::unordered_map<std::uint32_t, std::string> cache;
    const auto cached = cache.find(mapId);
    if (cached != cache.end()) return cached->second;
    const MapNames names = ReadMapNames(mapId);
    std::string description;
    if (!names.mapName.empty() && !names.streetName.empty() && names.streetName != names.mapName)
        description = names.mapName + " (" + names.streetName + ")";
    else if (!names.mapName.empty())
        description = names.mapName;
    else if (!names.streetName.empty())
        description = names.streetName;
    else
        description = "map " + std::to_string(mapId);
    cache[mapId] = description;
    return description;
}

bool ContainsKeyword(const std::string& text, const char* keyword) {
    return text.find(keyword) != std::string::npos;
}

// Answers only questions about the local character's location. The bridge is
// built with /execution-charset:.936, so the Chinese keywords below are CP936
// bytes; match them against the raw CP936 message body instead of its UTF-8
// projection. ASCII matching ignores case so the keyword list stays small.
bool AsksLocation(const std::string& cp936) {
    // Only short lines can be a location question. Longer lines are ordinary
    // chat or help text that merely contains words like 位置/@位置 and must not
    // trigger a location reply.
    if (cp936.size() > 40) return false;
    static const char* const keywords[] = {"在哪", "哪里", "哪儿",  "什么地方", "什么图",    "哪张图",  "哪个图",
                                           "位置", "坐标", "where", "location", "which map", "what map"};
    std::string lowered = cp936;
    for (char& character : lowered)
        if (character >= 'A' && character <= 'Z') character = static_cast<char>(character - 'A' + 'a');
    for (const char* keyword : keywords) {
        std::string loweredKeyword(keyword);
        for (char& character : loweredKeyword)
            if (character >= 'A' && character <= 'Z') character = static_cast<char>(character - 'A' + 'a');
        if (ContainsKeyword(lowered, loweredKeyword.c_str())) return true;
    }
    return false;
}

bool ReadString(const unsigned char* data, std::size_t size, std::size_t& offset, std::string& value) {
    if (offset + 2 > size) return false;
    const std::size_t length =
        static_cast<std::size_t>(data[offset]) | (static_cast<std::size_t>(data[offset + 1]) << 8);
    offset += 2;
    if (offset + length > size) return false;
    value.assign(reinterpret_cast<const char*>(data + offset), length);
    offset += length;
    return true;
}

bool SendWhisper(const std::string& target, const std::string& message) {
    return NativeChatQueue::Enqueue(NativeChatQueue::Channel::Whisper, message, target);
}

// ---------------------------------------------------------------------------
// Chat commands: whispered lines starting with # are parsed by the bridge.
// Read-only queries are answered directly; control commands are forwarded to
// the bot mailbox so the single tick controller stays the only actor. Quest
// requests use a separate fixed-slot mailbox owned by the external supervisor.
// ---------------------------------------------------------------------------

std::string ReadFileText(const std::string& path) {
    HANDLE file = CreateFileA(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return {};
    std::array<char, 16384> buffer{};
    DWORD read = 0;
    ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size() - 1), &read, nullptr);
    CloseHandle(file);
    return std::string(buffer.data(), read);
}

std::string ReadJsonString(const std::string& path, const char* key) {
    const std::string content = ReadFileText(path);
    const std::string prefix = std::string("\"") + key + "\":\"";
    std::size_t start = content.find(prefix);
    if (start == std::string::npos) return {};
    start += prefix.size();
    std::size_t end = content.find('"', start);
    if (end == std::string::npos) return {};
    return content.substr(start, end - start);
}

std::string ReadBotStateText(const char* key) {
    return ReadJsonString("Z:\\work\\bot\\state.json", key);
}

std::uint64_t NowMilliseconds() {
    FILETIME time{};
    GetSystemTimeAsFileTime(&time);
    const auto ticks = (static_cast<std::uint64_t>(time.dwHighDateTime) << 32) | time.dwLowDateTime;
    return (ticks - 116444736000000000ULL) / 10000;
}

bool ParseMilliseconds(const std::string& text, std::uint64_t& value) {
    if (text.empty()) return false;
    value = 0;
    for (const unsigned char character : text) {
        if (character < '0' || character > '9') return false;
        const std::uint64_t digit = character - '0';
        if (value > (UINT64_MAX - digit) / 10) return false;
        value = value * 10 + digit;
    }
    return true;
}

std::string QuestField(std::string value) {
    for (char& character : value)
        if (character == '\r' || character == '\n') character = ' ';
    return value;
}

std::string EnvironmentValue(const char* name) {
    const DWORD size = GetEnvironmentVariableA(name, nullptr, 0);
    if (size == 0) return {};
    std::string value(size, '\0');
    const DWORD written = GetEnvironmentVariableA(name, &value[0], size);
    if (written == 0 || written >= size) return {};
    value.resize(written);
    return value;
}

std::string UniquePublicationId(const char* prefix, std::uint64_t created) {
    static volatile LONG sequence = 0;
    const LONG next = InterlockedIncrement(&sequence);
    return std::string(prefix) + "_" + std::to_string(created) + "_" + std::to_string(GetCurrentProcessId()) + "_"
           + std::to_string(GetCurrentThreadId()) + "_" + std::to_string(next);
}

// Packet dispatch and tick callbacks run on the game thread. An active reader
// owns even invalid/overflow messages: never execute them via the legacy path.
bool chatActive = false;
std::deque<MapleControl::Value> inbox;

bool RouteToLua(const char* channel, const std::string& sender, const std::string& text, std::size_t bytes) {
    if (!chatActive) return false;
    if (sender.empty() || text.empty() || sender.find_first_of("\r\n\0", 0, 3) != std::string::npos
        || text.find_first_of("\r\n\0", 0, 3) != std::string::npos)
        return true;
    if (inbox.size() == 64) {
        inbox.pop_front();
        AppendLog(Timestamp() + " chat inbox full: oldest message dropped");
    }
    const auto created = NowMilliseconds();
    inbox.push_back(MapleControl::Value::Object({{"id", UniquePublicationId("chat", created)},
                                                 {"created_ms", created},
                                                 {"channel", channel},
                                                 {"sender", sender},
                                                 {"text", text},
                                                 {"bytes", bytes}}));
    return true;
}

bool WriteQuestRequest(const std::string& senderUtf8, const std::string& selectorUtf8) {
    const std::string directory = "Z:\\work\\bot\\quest";
    if (!CreateDirectoryA(directory.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    const std::uint64_t created = NowMilliseconds();
    const std::string runId = QuestField(EnvironmentValue("RUN_ID"));
    if (runId.empty()) return false;
    const std::string requestId = UniquePublicationId("quest", created);
    const std::string content = "id=" + requestId + "\nsender=" + QuestField(senderUtf8)
                                + "\nselector=" + QuestField(selectorUtf8) + "\ncreated_ms=" + std::to_string(created)
                                + "\nrun_id=" + runId + "\n";
    for (int slot = 1; slot <= 8; ++slot) {
        const std::string base = directory + "\\slot" + std::to_string(slot);
        WIN32_FILE_ATTRIBUTE_DATA attributes{};
        if (GetFileAttributesExA((base + ".request").c_str(), GetFileExInfoStandard, &attributes)
            || GetFileAttributesExA((base + ".processing").c_str(), GetFileExInfoStandard, &attributes)
            || GetFileAttributesExA((base + ".reply").c_str(), GetFileExInfoStandard, &attributes))
            continue;
        const std::string temporary = base + ".request." + requestId + ".tmp";
        HANDLE file =
            CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) continue;
        DWORD written = 0;
        const bool complete = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr)
                              && written == content.size() && FlushFileBuffers(file);
        CloseHandle(file);
        if (complete && MoveFileExA(temporary.c_str(), (base + ".request").c_str(), MOVEFILE_WRITE_THROUGH))
            return true;
        DeleteFileA(temporary.c_str());
    }
    return false;
}

bool WriteSupplyRequest(const std::string& senderUtf8, std::string& requestId, std::string& requestPath) {
    const std::string directory = "Z:\\work\\bot\\supply";
    if (!CreateDirectoryA(directory.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
    const std::uint64_t created = NowMilliseconds();
    const std::string runId = QuestField(EnvironmentValue("RUN_ID"));
    const std::string bridge = BridgeDirectory();
    const std::string instanceId =
        bridge.empty() ? std::string{} : ReadJsonString(bridge + "\\state.json", "instance_id");
    if (runId.empty() || instanceId.empty()) return false;
    requestId = UniquePublicationId("supply", created);
    const std::string content = "id=" + requestId + "\nsender=" + QuestField(senderUtf8)
                                + "\ncreated_ms=" + std::to_string(created) + "\nrun_id=" + runId
                                + "\ninstance_id=" + QuestField(instanceId) + "\n";
    for (int slot = 1; slot <= 8; ++slot) {
        const std::string base = directory + "\\slot" + std::to_string(slot);
        WIN32_FILE_ATTRIBUTE_DATA attributes{};
        if (GetFileAttributesExA((base + ".request").c_str(), GetFileExInfoStandard, &attributes)
            || GetFileAttributesExA((base + ".processing").c_str(), GetFileExInfoStandard, &attributes)
            || GetFileAttributesExA((base + ".reply").c_str(), GetFileExInfoStandard, &attributes))
            continue;
        const std::string temporary = base + ".request." + requestId + ".tmp";
        HANDLE file =
            CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) continue;
        DWORD written = 0;
        const bool complete = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr)
                              && written == content.size() && FlushFileBuffers(file);
        CloseHandle(file);
        requestPath = base + ".request";
        if (complete && MoveFileExA(temporary.c_str(), requestPath.c_str(), MOVEFILE_WRITE_THROUGH)) return true;
        DeleteFileA(temporary.c_str());
        requestPath.clear();
    }
    requestId.clear();
    return false;
}

std::vector<std::string> QuestReplyParts(const std::string& messageUtf8) {
    constexpr std::size_t kQuestReplyBytes = 100;
    std::vector<std::string> parts;
    std::istringstream lines(messageUtf8);
    std::string line;
    while (std::getline(lines, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const std::string cp936 = Utf8ToGbk(line);
        for (std::size_t begin = 0; begin < cp936.size();) {
            std::size_t end = begin;
            while (end < cp936.size()) {
                const unsigned char lead = static_cast<unsigned char>(cp936[end]);
                const std::size_t width = lead >= 0x81 && lead <= 0xfe && end + 1 < cp936.size() ? 2 : 1;
                if (end + width - begin > kQuestReplyBytes) break;
                end += width;
            }
            if (end == begin) break;
            parts.push_back(cp936.substr(begin, end - begin));
            begin = end;
        }
    }
    return parts;
}

struct PendingQuestReply {
    std::string path;
    std::string sender;
    std::vector<std::string> parts;
    std::size_t next = 0;
};

bool QueueQuestReply(PendingQuestReply& pending) {
    while (pending.next < pending.parts.size()) {
        if (!NativeChatQueue::Enqueue(NativeChatQueue::Channel::Whisper, pending.parts[pending.next], pending.sender)) {
            AppendLog(Timestamp() + " quest reply: chat queue full after " + std::to_string(pending.next) + " part(s)");
            return false;
        }
        ++pending.next;
    }
    return true;
}

void PollQuestReply() {
    static PendingQuestReply pending;
    if (!pending.path.empty()) {
        if (!QueueQuestReply(pending)) return;
        DeleteFileA(pending.path.c_str());
        AppendLog(Timestamp() + " quest reply queued for " + pending.sender);
        pending = {};
        return;
    }
    for (int slot = 1; slot <= 8; ++slot) {
        const std::string path = "Z:\\work\\bot\\quest\\slot" + std::to_string(slot) + ".reply";
        WIN32_FILE_ATTRIBUTE_DATA attributes{};
        if (!GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &attributes)) continue;
        std::string content = ReadFileText(path);
        if (content.empty()) {
            DeleteFileA(path.c_str());
            AppendLog(Timestamp() + " quest reply: empty slot " + std::to_string(slot));
            continue;
        }
        const std::size_t runEnd = content.find('\n');
        const std::size_t createdStart = runEnd == std::string::npos ? std::string::npos : runEnd + 1;
        const std::size_t createdEnd =
            createdStart == std::string::npos ? std::string::npos : content.find('\n', createdStart);
        const std::size_t senderStart = createdEnd == std::string::npos ? std::string::npos : createdEnd + 1;
        const std::size_t senderEnd =
            senderStart == std::string::npos ? std::string::npos : content.find('\n', senderStart);
        const std::size_t messageStart = senderEnd == std::string::npos ? std::string::npos : senderEnd + 1;
        const bool valid = content.compare(0, 7, "run_id=") == 0 && createdStart != std::string::npos
                           && content.compare(createdStart, 11, "created_ms=") == 0 && senderStart != std::string::npos
                           && content.compare(senderStart, 7, "sender=") == 0 && messageStart != std::string::npos
                           && content.compare(messageStart, 8, "message=") == 0;
        if (!valid) {
            DeleteFileA(path.c_str());
            AppendLog(Timestamp() + " quest reply: malformed slot " + std::to_string(slot));
            continue;
        }
        std::string runId = content.substr(7, runEnd - 7);
        std::string createdText = content.substr(createdStart + 11, createdEnd - createdStart - 11);
        std::string sender = content.substr(senderStart + 7, senderEnd - senderStart - 7);
        if (!runId.empty() && runId.back() == '\r') runId.pop_back();
        if (!createdText.empty() && createdText.back() == '\r') createdText.pop_back();
        if (!sender.empty() && sender.back() == '\r') sender.pop_back();
        std::uint64_t created = 0;
        const std::uint64_t now = NowMilliseconds();
        const std::string currentRun = EnvironmentValue("RUN_ID");
        if (currentRun.empty() || runId != currentRun || !ParseMilliseconds(createdText, created) || now < created
            || now - created > 300000ULL) {
            DeleteFileA(path.c_str());
            AppendLog(Timestamp() + " quest reply: stale slot " + std::to_string(slot));
            continue;
        }
        std::string message = content.substr(messageStart + 8);
        while (!message.empty() && (message.back() == '\r' || message.back() == '\n')) message.pop_back();
        if (sender.empty() || message.empty()) {
            DeleteFileA(path.c_str());
            AppendLog(Timestamp() + " quest reply: empty sender or message in slot " + std::to_string(slot));
            continue;
        }
        pending.path = path;
        pending.sender = Utf8ToGbk(sender);
        pending.parts = QuestReplyParts(message);
        pending.next = 0;
        if (pending.sender.empty() || pending.parts.empty()) {
            DeleteFileA(path.c_str());
            AppendLog(Timestamp() + " quest reply: encoding failed in slot " + std::to_string(slot));
            pending = {};
            return;
        }
        if (!QueueQuestReply(pending)) return;
        DeleteFileA(path.c_str());
        AppendLog(Timestamp() + " quest reply queued for " + sender);
        pending = {};
        return;
    }
}

bool ParseFields(const std::string& content, std::unordered_map<std::string, std::string>& fields) {
    std::istringstream lines(content);
    std::string line;
    while (std::getline(lines, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const auto separator = line.find('=');
        if (separator == std::string::npos
            || !fields.emplace(line.substr(0, separator), line.substr(separator + 1)).second)
            return false;
    }
    return true;
}

struct PendingSupplyReply {
    std::string replyPath;
    std::string requestPath;
    std::string requestId;
    std::string senderUtf8;
    std::string sender;
    std::string runId;
    std::string instanceId;
    std::string requestCreated;
    std::vector<std::string> parts;
    std::size_t next = 0;
};

bool ValidateSupplyBinding(const PendingSupplyReply& pending) {
    std::unordered_map<std::string, std::string> request, reply;
    if (!ParseFields(ReadFileText(pending.requestPath), request) || request.size() != 5
        || !ParseFields(ReadFileText(pending.replyPath), reply) || reply.size() != 7)
        return false;
    std::uint64_t replyCreated = 0;
    const std::uint64_t now = NowMilliseconds();
    const std::string bridge = BridgeDirectory();
    const std::string currentInstance =
        bridge.empty() ? std::string{} : ReadJsonString(bridge + "\\state.json", "instance_id");
    return request["id"] == pending.requestId && request["sender"] == pending.senderUtf8
           && request["created_ms"] == pending.requestCreated && request["run_id"] == pending.runId
           && request["instance_id"] == pending.instanceId && reply["request_id"] == pending.requestId
           && reply["sender"] == pending.senderUtf8 && reply["request_created_ms"] == pending.requestCreated
           && reply["run_id"] == pending.runId && reply["instance_id"] == pending.instanceId
           && pending.runId == EnvironmentValue("RUN_ID") && pending.instanceId == currentInstance
           && ParseMilliseconds(reply["reply_created_ms"], replyCreated) && now >= replyCreated
           && now - replyCreated <= 300000ULL && !reply["message"].empty();
}

int QueueSupplyReply(PendingSupplyReply& pending) {
    while (pending.next < pending.parts.size()) {
        if (!ValidateSupplyBinding(pending)) return -1;
        if (!NativeChatQueue::Enqueue(NativeChatQueue::Channel::Whisper, pending.parts[pending.next], pending.sender))
            return 0;
        ++pending.next;
    }
    return 1;
}

void PollSupplyReply() {
    static PendingSupplyReply pending;
    if (!pending.replyPath.empty()) {
        const int queued = QueueSupplyReply(pending);
        if (queued == 0) return;
        if (queued > 0) {
            DeleteFileA(pending.requestPath.c_str());
            DeleteFileA(pending.replyPath.c_str());
            AppendLog(Timestamp() + " supply reply queued for " + pending.senderUtf8);
        } else {
            DeleteFileA(pending.replyPath.c_str());
            AppendLog(Timestamp() + " supply reply binding changed during retry");
        }
        pending = {};
        return;
    }
    for (int slot = 1; slot <= 8; ++slot) {
        const std::string base = "Z:\\work\\bot\\supply\\slot" + std::to_string(slot);
        PendingSupplyReply candidate;
        candidate.replyPath = base + ".reply";
        candidate.requestPath = base + ".processing";
        const std::string replyContent = ReadFileText(candidate.replyPath);
        if (replyContent.empty()) continue;
        std::unordered_map<std::string, std::string> request, reply;
        if (!ParseFields(ReadFileText(candidate.requestPath), request) || request.size() != 5
            || !ParseFields(replyContent, reply) || reply.size() != 7) {
            DeleteFileA(candidate.replyPath.c_str());
            AppendLog(Timestamp() + " supply reply lacks its exact processing request in slot " + std::to_string(slot));
            continue;
        }
        candidate.requestId = request["id"];
        candidate.senderUtf8 = request["sender"];
        candidate.runId = request["run_id"];
        candidate.instanceId = request["instance_id"];
        candidate.requestCreated = request["created_ms"];
        candidate.sender = Utf8ToGbk(candidate.senderUtf8);
        candidate.parts = QuestReplyParts(reply["message"]);
        if (candidate.sender.empty() || candidate.parts.empty() || !ValidateSupplyBinding(candidate)) {
            DeleteFileA(candidate.replyPath.c_str());
            AppendLog(Timestamp() + " supply reply malformed or mismatched in slot " + std::to_string(slot));
            continue;
        }
        pending = candidate;
        const int queued = QueueSupplyReply(pending);
        if (queued == 0) return;
        if (queued > 0) {
            DeleteFileA(pending.requestPath.c_str());
            DeleteFileA(pending.replyPath.c_str());
            AppendLog(Timestamp() + " supply reply queued for " + pending.senderUtf8);
        } else {
            DeleteFileA(pending.replyPath.c_str());
        }
        pending = {};
        return;
    }
}

// Writes one bot mailbox command into the first free slot. Content is UTF-8 so
// the Lua bot can match the target name against observed players.
bool WriteBotCommand(const std::string& kind, const std::string& targetUtf8, const std::string& commandId = {},
                     const std::string& sessionId = {}) {
    const std::uint64_t created = NowMilliseconds();
    const std::string id = commandId.empty() ? UniquePublicationId("chat", created) : commandId;
    for (int slot = 1; slot <= 8; ++slot) {
        const std::string base = "Z:\\work\\bot\\queue\\slot" + std::to_string(slot);
        const std::string path = base + ".cmd";
        WIN32_FILE_ATTRIBUTE_DATA attributes{};
        if (GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &attributes)
            || GetFileAttributesExA((base + ".processing").c_str(), GetFileExInfoStandard, &attributes))
            continue;
        std::string content =
            "id=" + id + "\nkind=" + kind + "\nttl=" + (kind == "revive" ? "15" : "0") + "\nsource=host\n";
        if (kind == "revive") content += "created_ms=" + std::to_string(created) + "\n";
        if (!targetUtf8.empty() && (kind == "follow" || kind == "travel")) content += "target=" + targetUtf8 + "\n";
        if (kind == "revive") content += "session_id=" + QuestField(sessionId) + "\n";
        const std::string temporary = path + "." + id + ".tmp";
        HANDLE file =
            CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) continue;
        DWORD written = 0;
        const bool complete = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr)
                              && written == content.size() && FlushFileBuffers(file);
        CloseHandle(file);
        if (complete && MoveFileExA(temporary.c_str(), path.c_str(), MOVEFILE_WRITE_THROUGH)) return true;
        DeleteFileA(temporary.c_str());
        if (!complete) return false;
    }
    return false;
}

struct PendingReviveReply {
    std::string id, sender, message;
    std::uint64_t started = 0, nextPoll = 0;
};

PendingReviveReply pendingRevive;

void PollReviveReply() {
    if (pendingRevive.id.empty()) return;
    const auto now = NowMilliseconds();
    if (pendingRevive.message.empty() && now >= pendingRevive.nextPoll) {
        pendingRevive.nextPoll = now + 500;
        const std::string base = "Z:\\work\\bot\\queue\\";
        const std::string done = ReadFileText(base + "done\\" + pendingRevive.id);
        const std::string rejected = ReadFileText(base + "rejected\\" + pendingRevive.id);
        if (done == "ok\n" || done == "ok\r\n")
            pendingRevive.message = "复活成功";
        else if (rejected.rfind("rejected=", 0) == 0) {
            std::string reason = rejected.substr(9);
            while (!reason.empty() && (reason.back() == '\n' || reason.back() == '\r')) reason.pop_back();
            pendingRevive.message = "复活未完成：" + reason;
        } else if (now - pendingRevive.started >= 20000)
            pendingRevive.message = "复活结果未知，请先观察角色状态";
    }
    if (!pendingRevive.message.empty() && SendWhisper(pendingRevive.sender, pendingRevive.message)) pendingRevive = {};
}

const MapleControl::Value* Member(const MapleControl::Value& object, const char* key) {
    for (const auto& entry : object.Members())
        if (entry.first == key) return &entry.second;
    return nullptr;
}

// Generates /work/bot/route.summon.json from the native world-map route so the
// bot travel mode can walk the legs through the client's own portal map.
bool WriteSummonRoute(std::uint32_t from, std::uint32_t goal,
                      const std::string& path = "Z:\\work\\bot\\route.summon.json", const std::string& requestId = {},
                      std::vector<std::uint32_t>* routeMaps = nullptr) {
    const auto observation =
        NativeObservation::WorldRoute(DataRoot(), static_cast<std::int64_t>(from), static_cast<std::int64_t>(goal));
    if (observation.status != "ok") return false;
    const auto* status = Member(observation.data, "status");
    const auto* legs = Member(observation.data, "legs");
    if (status == nullptr || status->Type() != MapleControl::Value::Kind::String || status->Text() != "ok"
        || legs == nullptr || legs->Type() != MapleControl::Value::Kind::Array
        || (from != goal && legs->Elements().empty()))
        return false;
    std::ostringstream route;
    route << "{";
    if (!requestId.empty()) route << "\"request_id\":\"" << requestId << "\",";
    route << "\"from\":" << from << ",\"goal\":" << goal << ",\"legs\":[";
    bool first = true;
    for (const auto& leg : legs->Elements()) {
        const auto* map = Member(leg, "from");
        const auto* portal = Member(leg, "portal");
        const auto* portalAt = Member(leg, "portal_at");
        if (map == nullptr || portal == nullptr || portalAt == nullptr) return false;
        if (portalAt->Elements().empty() || portalAt->Elements()[0].Elements().size() < 2) return false;
        const auto& point = portalAt->Elements()[0].Elements();
        if (!first) route << ",";
        first = false;
        if (routeMaps != nullptr) routeMaps->push_back(static_cast<std::uint32_t>(map->Number()));
        route << "{\"map\":" << static_cast<std::uint32_t>(map->Number()) << ",\"portal\":\"" << portal->Text()
              << "\",\"x\":" << static_cast<int>(point[0].Number()) << ",\"y\":" << static_cast<int>(point[1].Number())
              << "}";
    }
    route << "]}";
    if (routeMaps != nullptr) routeMaps->push_back(goal);
    const std::string temporary = path + ".tmp";
    HANDLE file =
        CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    const std::string content = route.str();
    DWORD written = 0;
    const bool complete = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr) != 0
                          && written == content.size();
    CloseHandle(file);
    if (!complete || !MoveFileExA(temporary.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        DeleteFileA(temporary.c_str());
        return false;
    }
    return true;
}

// Experience needed to reach the next level (server ExpTable, V0.83). The index
// is the current level; the server caps the requirement above level 200.
const std::uint32_t kExpTable[] = {
    15,         15,         34,         57,         92,         135,        372,        560,        840,
    1144,       1242,       1573,       2144,       2800,       3640,       4700,       5893,       7360,
    9144,       11120,      13477,      16268,      19320,      22880,      27008,      31477,      36600,
    42444,      48720,      55813,      63800,      86784,      98208,      110932,     124432,     139372,
    155865,     173280,     192400,     213345,     235372,     259392,     285532,     312928,     342624,
    374760,     408336,     445544,     483532,     524160,     567772,     598886,     631704,     666321,
    702836,     741351,     781976,     824828,     870028,     917625,     967995,     1021041,    1076994,
    1136013,    1198266,    1263930,    1333194,    1406252,    1483314,    1564600,    1650340,    1740778,
    1836173,    1936794,    2042930,    2154882,    2272970,    2397528,    2528912,    2667496,    2813674,
    2967863,    3130502,    3302053,    3483005,    3673873,    3875201,    4087562,    4311559,    4547832,
    4797053,    5059931,    5337215,    5629694,    5938202,    6263614,    6606860,    6968915,    7350811,
    7753635,    8178534,    8626718,    9099462,    9598112,    10124088,   10678888,   11264090,   11881362,
    12532461,   13219239,   13943653,   14707765,   15513750,   16363902,   17260644,   18206527,   19204245,
    20256637,   21366700,   22537594,   23772654,   25075395,   26449526,   27898960,   29427822,   31040466,
    32741483,   34535716,   36428273,   38424542,   40530206,   42751262,   45094030,   47565183,   50171755,
    52921167,   55821246,   58880250,   62106888,   65510344,   69100311,   72887008,   76881216,   81094306,
    85594273,   90225770,   95170142,   100385466,  105886589,  111689174,  117809740,  124265714,  131075474,
    138258410,  145834970,  153826726,  162256430,  171148082,  180526997,  190419876,  200854885,  211861732,
    223471711,  223471711,  248635353,  262260570,  276632449,  291791906,  307782102,  324648562,  342439302,
    361204976,  380999008,  401877754,  423900654,  447130410,  471633156,  497478653,  524740482,  553496261,
    583827855,  615821622,  649568646,  685165008,  722712050,  762316670,  804091623,  848155844,  894634784,
    943660770,  995373379,  1049919840, 1107455447, 1168144006, 1232158297, 1299680571, 1370903066, 1446028554,
    1525246918, 1608855764, 1697021059,
};

// Formats the experience percentage with two decimals, e.g. "36.75".
std::string ExperiencePercent(std::uint32_t level, std::uint32_t experience) {
    constexpr std::size_t count = sizeof(kExpTable) / sizeof(kExpTable[0]);
    if (level >= count) return {};
    const std::uint32_t needed = kExpTable[level];
    if (needed == 0) return {};
    std::uint64_t scaled = static_cast<std::uint64_t>(experience) * 10000 / needed;
    if (scaled > 10000) scaled = 10000;
    const std::string fraction = scaled % 100 < 10 ? "0" + std::to_string(scaled % 100) : std::to_string(scaled % 100);
    return std::to_string(scaled / 100) + "." + fraction;
}

// Returns true when the whisper was a chat command and has been handled.
// Chinese command words below are CP936 literals (bridge execution charset) and
// are compared against the raw CP936 message body; English aliases are lowercased.
bool HandleChatCommand(const std::string& sender, const std::string& message, const std::string& senderUtf8,
                       bool fromParty = false) {
    if (message.size() < 2 || message[0] != '#') return false;
    std::string command = message.substr(1);
    while (!command.empty()
           && (command.back() == ' ' || command.back() == '\r' || command.back() == '\n' || command.back() == '\t'))
        command.pop_back();
    // The verb is the first token; a trailing token is an optional argument
    // (only follow uses one: the player to follow).
    const std::size_t space = command.find(' ');
    std::string verb = space == std::string::npos ? command : command.substr(0, space);
    std::string argument = space == std::string::npos ? std::string() : command.substr(space + 1);
    std::size_t argumentBegin = 0;
    while (argumentBegin < argument.size() && (argument[argumentBegin] == ' ' || argument[argumentBegin] == '\t'))
        ++argumentBegin;
    argument = argument.substr(argumentBegin);
    while (!argument.empty() && (argument.back() == ' ' || argument.back() == '\t')) argument.pop_back();
    const std::string shortcutPath = "Z:\\config\\chat-shortcuts.conf";
    WIN32_FILE_ATTRIBUTE_DATA shortcutAttributes{};
    std::string shortcutConfig;
    bool configReadable = true;
    if (GetFileAttributesExA(shortcutPath.c_str(), GetFileExInfoStandard, &shortcutAttributes)) {
        configReadable = !(shortcutAttributes.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)
                         && shortcutAttributes.nFileSizeHigh == 0 && shortcutAttributes.nFileSizeLow <= 8192;
        if (configReadable) {
            shortcutConfig = ReadFileText(shortcutPath);
            configReadable = shortcutConfig.size() == shortcutAttributes.nFileSizeLow;
        }
    } else {
        const auto error = GetLastError();
        configReadable = error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
    }
    std::string action;
    const auto verbUtf8 = GbkToUtf8(verb);
    const bool configValid = configReadable && ChatShortcuts::Resolve(shortcutConfig, verbUtf8, action);
    static bool reportedInvalidConfig = false;
    if (!configValid) {
        if (!reportedInvalidConfig) AppendLog(Timestamp() + " invalid global chat-shortcuts.conf; using defaults");
        ChatShortcuts::Resolve({}, verbUtf8, action);
    }
    reportedInvalidConfig = !configValid;
    const auto reply = [&](const std::string& gbkText) {
        if (!gbkText.empty()) SendWhisper(sender, gbkText);
    };
    const std::uint32_t mapId = AgentBridge::CurrentMapId();
    if (action == "revive") {
        if (!argument.empty()) {
            reply("用法：#复活");
            return true;
        }
        if (!pendingRevive.id.empty()) {
            reply("正在处理复活请求");
            return true;
        }
        const std::string session = ReadBotStateText("session_id");
        if (session.empty()) {
            reply("机器人会话不可用");
            return true;
        }
        const auto now = NowMilliseconds();
        const std::string id = UniquePublicationId("revive", now);
        if (!WriteBotCommand("revive", {}, id, session)) {
            reply("复活请求队列不可用");
            return true;
        }
        pendingRevive = {id, sender, {}, now, now};
        reply("复活请求已受理");
        return true;
    }
    if (action == "where") {
        std::string line = "我在" + Utf8ToGbk(MapDescription(mapId));
        if (!summonRouteMaps.empty() && !summonCallerGbk.empty()) {
            const auto found = std::find(summonRouteMaps.begin(), summonRouteMaps.end(), mapId);
            if (found != summonRouteMaps.end())
                line += "（第 " + std::to_string(static_cast<std::size_t>(found - summonRouteMaps.begin()) + 1) + "/"
                        + std::to_string(summonRouteMaps.size()) + " 段）";
            if (summonTargetMap != 0) line += "，正在前往" + Utf8ToGbk(MapDescription(summonTargetMap));
        }
        reply(line);
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": where");
        return true;
    }
    if (action == "status") {
        // 状态分多条回复：单条悄悄话有长度上限，队列会自动按间隔发送。
        const std::string mode = ReadBotStateText("mode");
        const auto stats = AgentBridge::CurrentCharacterStats();
        std::string head =
            "模式 " + (mode.empty() ? std::string("未知") : mode) + " 地图 " + Utf8ToGbk(MapDescription(mapId));
        if (stats.known)
            head += " HP " + std::to_string(stats.hp) + "/" + std::to_string(stats.maxHp) + " MP "
                    + std::to_string(stats.mp) + "/" + std::to_string(stats.maxMp);
        reply(head);
        std::string progress = "等级 " + std::to_string(stats.level) + " 经验 " + std::to_string(stats.experience);
        const std::string percent = ExperiencePercent(stats.level, stats.experience);
        if (!percent.empty()) progress += " (" + percent + "%)";
        const auto character = NativeObservation::Collect("character");
        if (character.status == "ok") {
            const auto* mesos = Member(character.data, "mesos");
            if (mesos != nullptr && mesos->Type() == MapleControl::Value::Kind::Number)
                progress += " 金币 " + std::to_string(static_cast<std::uint64_t>(mesos->Number()));
            else
                progress += " 金币 未知";
        } else {
            progress += " 金币 未知";
        }
        reply(progress);
        const auto inventory = NativeObservation::Collect("inventory");
        if (inventory.status == "ok") {
            std::uint32_t capacity = 0;
            std::uint32_t consumed = 0;
            std::uint32_t potions = 0;
            std::uint32_t ammo = 0;
            const auto* capacities = Member(inventory.data, "capacities");
            if (capacities != nullptr) {
                const auto* capacity2 = Member(*capacities, "2");
                if (capacity2 != nullptr && capacity2->Type() == MapleControl::Value::Kind::Number)
                    capacity = static_cast<std::uint32_t>(capacity2->Number());
            }
            const auto* items = Member(inventory.data, "items");
            if (items != nullptr && items->Type() == MapleControl::Value::Kind::Array) {
                for (const auto& item : items->Elements()) {
                    const auto* type = Member(item, "inventory_type");
                    const auto* identifier = Member(item, "item_id");
                    if (type == nullptr || identifier == nullptr) continue;
                    if (static_cast<std::uint32_t>(type->Number()) != 2) continue;
                    ++consumed;
                    const auto id = static_cast<std::uint32_t>(identifier->Number());
                    const auto* quantity = Member(item, "quantity");
                    const auto count = quantity != nullptr && quantity->Type() == MapleControl::Value::Kind::Number
                                           ? static_cast<std::uint32_t>(quantity->Number())
                                           : 1;
                    if (id >= 2000000 && id < 2060000)
                        potions += count;
                    else if (id >= 2060000 && id < 2080000)
                        ammo += count;
                }
            }
            reply("背包 消耗 " + std::to_string(consumed) + "/" + std::to_string(capacity) + " 药品 "
                  + std::to_string(potions) + " 弹药 " + std::to_string(ammo));
        } else {
            reply("背包观察不可用");
        }
        reply(BeiDouBridge::NativeBuffs::Summary());
        reply("点券暂不支持观察");
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": status");
        return true;
    }
    if (action == "help") {
        // The server rejects whispers over 127 characters, so one line cannot
        // carry every command with its usage; the shared queue paces the parts.
        reply("指令：#位置 #状态 #技能 #任务 #帮助");
        reply("指令：#频道 #补给 #跟随 #过来 #打猎 #停止");
        reply("用法：#任务 [ID或名称]；#跟随 [玩家名] 省略跟随你");
        reply("#过来 跨图召唤；组队频道同样可用；无需配置主人");
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": help");
        return true;
    }
    if (action == "quest") {
        std::string selector;
        if (!argument.empty()) {
            selector = GbkToUtf8(argument);
            if (selector.empty()) {
                reply("任务ID或名称编码无法识别");
                return true;
            }
        }
        if (!WriteQuestRequest(senderUtf8, selector)) {
            reply("任务请求队列已满，稍后重试");
            AppendLog(Timestamp() + " quest request failed: mailbox full for " + senderUtf8);
            return true;
        }
        reply("任务请求已受理");
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": quest " + selector);
        return true;
    }
    if (action == "skills") {
        const auto stats = AgentBridge::CurrentCharacterStats();

        struct LearnedSkill {
            std::uint32_t id = 0;
            std::uint32_t level = 0;
            std::string name;
        };

        std::vector<LearnedSkill> learned;
        const auto character = NativeObservation::Collect("character");
        if (character.status == "ok") {
            const auto* skills = Member(character.data, "skills");
            if (skills != nullptr && skills->Type() == MapleControl::Value::Kind::Object) {
                for (const auto& member : skills->Members()) {
                    const auto id = static_cast<std::uint32_t>(std::strtoul(member.first.c_str(), nullptr, 10));
                    if (id == 0) continue;
                    // Beginner skills sit in the job-0 segment (e.g. 1000xxx);
                    // only first to fourth job skills are reported.
                    if (id / 10000 == 0) continue;
                    const auto* level = Member(member.second, "level");
                    if (level == nullptr || level->Type() != MapleControl::Value::Kind::Number) continue;
                    const auto* name = Member(member.second, "name");
                    learned.push_back({id, static_cast<std::uint32_t>(level->Number()), name ? name->Text() : ""});
                }
            }
        }
        std::sort(learned.begin(), learned.end(),
                  [](const LearnedSkill& left, const LearnedSkill& right) { return left.id < right.id; });
        // Group by job stage: 1st job skills are in whole-hundred job segments,
        // 2nd/3rd/4th job skills end with 0/1/2 in the job segment.
        std::vector<LearnedSkill> stages[5];
        for (const auto& skill : learned) {
            const std::uint32_t jobSegment = skill.id / 10000;
            int stage = 0;
            if (jobSegment % 100 == 0)
                stage = 1;
            else if (jobSegment % 10 == 0)
                stage = 2;
            else if (jobSegment % 10 == 1)
                stage = 3;
            else if (jobSegment % 10 == 2)
                stage = 4;
            if (stage >= 1 && stage <= 4) stages[stage].push_back(skill);
        }
        for (int stage = 1; stage <= 4; ++stage) {
            const std::string prefix = std::to_string(stage) + "转：";
            if (stages[stage].empty()) {
                reply(prefix + "无");
                continue;
            }
            std::string line = prefix;
            bool firstEntry = true;
            for (const auto& skill : stages[stage]) {
                std::string name = Utf8ToGbk(skill.name);
                if (name.empty()) name = std::to_string(skill.id);
                const std::string entry = (firstEntry ? "" : " ") + name + std::to_string(skill.level);
                if (line.size() + entry.size() > 100) {
                    reply(line);
                    line = std::to_string(stage) + "转续：" + name + std::to_string(skill.level);
                } else {
                    line += entry;
                }
                firstEntry = false;
            }
            reply(line);
        }
        if (stats.skillPoints > 0) reply("未使用技能点：" + std::to_string(stats.skillPoints));
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": skills");
        return true;
    }

    if (action == "supply") {
        std::string requestId, requestPath;
        if (!WriteSupplyRequest(senderUtf8, requestId, requestPath)) {
            reply("补给请求槽已满或身份不可用，稍后重试");
            return true;
        }
        if (!WriteBotCommand("supply", {}, requestId)) {
            DeleteFileA(requestPath.c_str());
            reply("指令队列已满，补给请求未受理");
            return true;
        }
        reply("补给请求已受理，正在安全撤退");
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": supply " + requestId);
        return true;
    }

    if (action == "channel") {
        const auto channel = static_cast<std::uint32_t>(std::strtoul(argument.c_str(), nullptr, 10));
        if (channel == 0) {
            reply("用法：#频道 数字（从 1 开始）");
            return true;
        }
        std::uint32_t currentChannel = 0;
        const auto stage = NativeObservation::Stage();
        if (stage.Type() == MapleControl::Value::Kind::Object) {
            const auto* current = Member(stage, "channel");
            if (current != nullptr && current->Type() == MapleControl::Value::Kind::Number)
                currentChannel = static_cast<std::uint32_t>(current->Number());
        }
        if (currentChannel == channel) {
            reply("已经在频道 " + std::to_string(channel));
            return true;
        }
        if (!NativeChatQueue::EnqueueChangeChannel(channel - 1)) {
            reply("指令队列已满，稍后重试");
            return true;
        }
        reply("正在切换到频道 " + std::to_string(channel));
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": change channel to " + std::to_string(channel));
        return true;
    }

    if (action == "summon") {
        if (summonPending) {
            reply("正在处理上一个召唤请求");
            return true;
        }
        const auto now = GetTickCount64();
        if (!findFlight.Begin(sender, now)) {
            reply("位置查询刚超时，请稍后再试");
            return true;
        }
        const auto generation = findFlight.generation;
        if (!NativeChatQueue::Enqueue(
                NativeChatQueue::Channel::Find, sender, {},
                [generation]() { return findFlight.Current(generation, GetTickCount64()); },
                [generation]() {
                    if (findFlight.pending && findFlight.generation == generation) findFlight.sent = true;
                })) {
            findFlight.Finish(false);
            reply("召唤请求排队失败");
            return true;
        }
        summonPending = true;
        summonRequestAt = now;
        summonRequesterGbk = sender;
        summonRequesterUtf8 = senderUtf8;
        AppendLog(Timestamp() + " summon: location lookup for " + senderUtf8);
        return true;
    }
    const char* kind = nullptr;
    std::string label;
    if (action == "follow") {
        kind = "follow";
        label = "跟随";
    } else if (action == "hunt") {
        kind = "hunt";
        label = "打猎";
    } else if (action == "stop") {
        // 停下 and stay are kept as compatible aliases; both mean stop and wait.
        kind = "stop";
        label = "停止";
    }
    if (kind == nullptr) {
        reply("未知指令，发送 #帮助 查看");
        AppendLog(Timestamp() + " chat command from " + senderUtf8 + " unknown: " + command);
        return true;
    }
    std::string target = senderUtf8;
    if (kind == std::string("follow") && !argument.empty()) {
        const std::string nameUtf8 = GbkToUtf8(argument);
        if (!nameUtf8.empty()) target = nameUtf8;
    }
    if (!WriteBotCommand(kind, target)) {
        reply("指令队列已满，稍后重试");
        AppendLog(Timestamp() + " chat command failed: mailbox full for " + senderUtf8);
        return true;
    }
    if (kind == std::string("follow") && target != senderUtf8)
        reply("收到：" + label + " " + Utf8ToGbk(target));
    else
        reply("收到：" + label);
    AppendLog(Timestamp() + " chat command from " + senderUtf8 + ": " + kind);
    return true;
}

// Party channel messages follow the multi-chat packet: byte mode, then the
// sender name and text as server strings (CP936). Only the party mode (1) is
// handled. Commands still reply through whisper so a group of bots does not
// flood the party channel.
void HandlePartyChat(const unsigned char* data, std::size_t size) {
    if (size < 9) return;
    if (data[6] != kPartyChatMode) return;
    std::size_t offset = 7;
    std::string sender;
    std::string message;
    if (!ReadString(data, size, offset, sender)) return;
    if (!ReadString(data, size, offset, message)) return;
    const std::string senderUtf8 = GbkToUtf8(sender);
    const std::string messageUtf8 = GbkToUtf8(message);
    AppendLog(Timestamp() + " party chat from " + (senderUtf8.empty() ? sender : senderUtf8) + ": " + messageUtf8);
    if (RouteToLua("party", senderUtf8, messageUtf8, message.size())) return;
    if (senderUtf8.empty()) return;
    HandleChatCommand(sender, message, senderUtf8, true);
}

void HandleReceiveWhisper(const unsigned char* data, std::size_t size) {
    std::size_t offset = 6;
    if (offset >= size) return;
    const unsigned char flag = data[offset];
    offset += 1;
    if (flag != kWhisperReceiveFlag) return;
    std::string sender;
    if (!ReadString(data, size, offset, sender)) return;
    if (offset + 2 > size) return;
    offset += 2; // channel and admin flag; not needed for the reply
    std::string message;
    if (!ReadString(data, size, offset, message)) return;
    const std::string senderUtf8 = GbkToUtf8(sender);
    const std::string messageUtf8 = GbkToUtf8(message);
    AppendLog(Timestamp() + " whisper from " + (senderUtf8.empty() ? sender : senderUtf8) + ": " + messageUtf8);
    if (RouteToLua("whisper", senderUtf8, messageUtf8, message.size())) return;
    if (!senderUtf8.empty() && HandleChatCommand(sender, message, senderUtf8)) return;
    if (!AsksLocation(message)) return;
    const std::uint32_t mapId = AgentBridge::CurrentMapId();
    if (mapId == 0) {
        AppendLog(Timestamp() + " location reply skipped: current map unknown");
        return;
    }
    const std::uint32_t now = static_cast<std::uint32_t>(GetTickCount());
    if (repliedOnce && now - lastReplyAt < kMinimumReplyIntervalMilliseconds) {
        AppendLog(Timestamp() + " location reply skipped: rate limited");
        return;
    }
    // The literal prefix is CP936 at build time; the map text from the IMG
    // decoder is UTF-8, so convert that half and concatenate CP936 bytes.
    const std::string description = Utf8ToGbk(MapDescription(mapId));
    if (description.empty()) {
        AppendLog(Timestamp() + " location reply skipped: map name encoding failed");
        return;
    }
    const std::string replyGbk = "我在" + description;
    if (!SendWhisper(sender, replyGbk)) {
        AppendLog(Timestamp() + " location reply skipped: send failed");
        return;
    }
    lastReplyAt = now;
    repliedOnce = true;
    AppendLog(Timestamp() + " location reply sent to " + senderUtf8 + ": " + GbkToUtf8(replyGbk) + " [map "
              + std::to_string(mapId) + "]");
}

void HandleLocationResult(const unsigned char* data, std::size_t size) {
    if (!summonPending || summonResultReady) return;
    std::size_t offset = 7;
    std::string name;
    if (!ReadString(data, size, offset, name)) return;
    if (!findFlight.Accept(name, GetTickCount64())) return;
    if (offset + 5 > size) return;
    const unsigned char type = data[offset];
    offset += 1;
    std::uint32_t field = 0;
    std::memcpy(&field, data + offset, sizeof(field));
    summonResultType = type;
    summonResultField = field;
    summonResultReady = true;
    AppendLog(Timestamp() + " summon: location result type=" + std::to_string(type) + " field "
              + std::to_string(field));
}

} // namespace

MapleControl::Value PollChat() {
    chatActive = true;
    auto messages = MapleControl::Value::Array();
    for (auto& message : inbox) messages.Add(std::move(message));
    inbox.clear();
    return messages;
}

void ReleaseChat() {
    chatActive = false;
    inbox.clear();
}

MapleControl::Value ChatInfo() {
    auto info = MapleControl::Value::Object();
    const auto map = AgentBridge::CurrentMapId();
    if (map) info["map_name"] = MapDescription(map);
    const auto stats = AgentBridge::CurrentCharacterStats();
    if (stats.known && stats.level < sizeof(kExpTable) / sizeof(kExpTable[0]))
        info["exp_required"] = kExpTable[stats.level];
    const auto stage = NativeObservation::Stage();
    const auto* channel = Member(stage, "channel");
    if (channel) info["channel"] = *channel;
    return info;
}

bool SendChat(const std::string& target, const std::string& text, std::string& error) {
    const auto name = Utf8ToGbk(target);
    const auto body = Utf8ToGbk(text);
    if (GbkToUtf8(name) != target || GbkToUtf8(body) != text) {
        error = "chat_encoding";
        return false;
    }
    if (body.size() > NativeChatQueue::MaxTextBytes) {
        error = "chat_too_long";
        return false;
    }
    if (target.empty() ? NativeChatQueue::Enqueue(NativeChatQueue::Channel::Party, body) : SendWhisper(name, body))
        return true;
    error = "chat_queue_full";
    return false;
}

void OnPacket(void* packet) {
    if (packet == nullptr) return;
    const auto* incoming = static_cast<const InPacket*>(packet);
    if (incoming->data == nullptr || incoming->size < 8) return;
    const auto* data = static_cast<const unsigned char*>(incoming->data);
    unsigned short opcode = 0;
    std::memcpy(&opcode, data + 4, sizeof(opcode));
    if (opcode == kMultiChatReceiveOpcode) {
        __try {
            HandlePartyChat(data, static_cast<std::size_t>(incoming->size));
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            return;
        }
        return;
    }
    if (opcode != kWhisperReceiveOpcode) return;
    if (incoming->size < 7) return;
    if (data[6] == 0x09) {
        __try {
            HandleLocationResult(data, static_cast<std::size_t>(incoming->size));
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            return;
        }
        return;
    }
    __try {
        HandleReceiveWhisper(data, static_cast<std::size_t>(incoming->size));
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return;
    }
}

std::string TrimText(std::string text) {
    while (!text.empty() && (text.back() == '\r' || text.back() == '\n' || text.back() == ' ' || text.back() == '\t'))
        text.pop_back();
    std::size_t begin = 0;
    while (begin < text.size() && (text[begin] == ' ' || text[begin] == '\t')) ++begin;
    return text.substr(begin);
}

std::string SummonFailureText(const std::string& reason) {
    if (reason == "landing_mismatch") return "路线中的跳跃点无法通过";
    if (reason == "jump_recovery_exhausted") return "跳跃掉血并偏离落点，路线恢复次数已用完";
    if (reason == "unexpected_map") return "路线经过的地图不符合预期";
    if (reason == "route_missing" || reason == "route_unavailable") return "路线数据不可用";
    if (reason == "world_unavailable") return "当前游戏状态不可用";
    return reason;
}

// Reports the bot's travel outcome (written to summon-result.txt) to the caller.
void ReportSummonOutcome() {
    const std::string path = "Z:\\work\\bot\\summon-result.txt";
    WIN32_FILE_ATTRIBUTE_DATA attributes{};
    if (!GetFileAttributesExA(path.c_str(), GetFileExInfoStandard, &attributes)) return;
    const std::string reason = TrimText(ReadFileText(path));
    DeleteFileA(path.c_str());
    if (summonCallerGbk.empty()) return;
    if (reason == "arrived") {
        SendWhisper(summonCallerGbk, "我已经到你身边了");
        AppendLog(Timestamp() + " summon: arrived, caller notified");
    } else {
        SendWhisper(summonCallerGbk, "召唤失败：" + SummonFailureText(reason));
        AppendLog(Timestamp() + " summon: travel failed, reason " + reason);
    }
    summonCallerGbk.clear();
    summonRouteMaps.clear();
    summonTargetMap = 0;
    lastTravelMapId = 0;
}

// The bot publishes a single atomic request and verifies the id, target and
// starting map again before consuming a result. No chat or bot command is sent.
void WriteFollowResult(const std::string& id, const std::string& target, const std::string& status,
                       std::uint32_t from = 0, std::uint32_t goal = 0) {
    const std::string path = "Z:\\work\\bot\\follow-find.result";
    const std::string temporary = path + ".tmp";
    std::string content = "id=" + id + "\ntarget=" + target + "\nstatus=" + status + "\n";
    if (status == "route_ready") content += "from=" + std::to_string(from) + "\ngoal=" + std::to_string(goal) + "\n";
    HANDLE file =
        CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        AppendLog(Timestamp() + " follow find: cannot create result");
        return;
    }
    DWORD written = 0;
    const bool complete = WriteFile(file, content.data(), static_cast<DWORD>(content.size()), &written, nullptr)
                          && written == content.size();
    CloseHandle(file);
    if (!complete || !MoveFileExA(temporary.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        DeleteFileA(temporary.c_str());
        AppendLog(Timestamp() + " follow find: cannot publish result");
    }
}

bool FollowRequestActive(const std::string& id, const std::string& target) {
    FollowFindProtocol::Identity active;
    return FollowFindProtocol::ParseIdentity(ReadFileText("Z:\\work\\bot\\follow-find.active"), active)
           && FollowFindProtocol::Matches(active, {id, target});
}

void PollFollowRequest() {
    const auto now = GetTickCount64();
    if (now - lastFollowPollAt < 500) return;
    lastFollowPollAt = now;
    const std::string path = "Z:\\work\\bot\\follow-find.request";
    const std::string processing = path + ".processing";
    if (!MoveFileExA(path.c_str(), processing.c_str(), MOVEFILE_REPLACE_EXISTING)) return;
    const std::string content = ReadFileText(processing);
    DeleteFileA(processing.c_str());
    FollowFindProtocol::Identity request;
    if (!FollowFindProtocol::ParseIdentity(content, request)) {
        AppendLog(Timestamp() + " follow find: invalid request");
        return;
    }
    const std::string& id = request.id;
    const std::string& target = request.target;
    if (!FollowRequestActive(id, target) || !handledFollowRequestIds.insert(id).second) return;
    const std::string targetGbk = Utf8ToGbk(target);
    const std::uint32_t map = AgentBridge::CurrentMapId();
    if (targetGbk.empty() || GbkToUtf8(targetGbk) != target || map == 0) {
        if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "invalid");
    } else if (summonPending) {
        if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "busy");
    } else if (!FollowRequestActive(id, target)) {
        return;
    } else if (!findFlight.Begin(targetGbk, now)) {
        if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "uncertain");
    } else {
        const auto generation = findFlight.generation;
        if (!NativeChatQueue::Enqueue(
                NativeChatQueue::Channel::Find, targetGbk, {},
                [id, target, map, generation]() {
                    FollowFindProtocol::Identity active;
                    if (!FollowFindProtocol::ParseIdentity(ReadFileText("Z:\\work\\bot\\follow-find.active"), active))
                        return false;
                    return FollowFindProtocol::CanSend(
                        {id, target}, active,
                        summonPending && followRequestId == id && summonRequesterUtf8 == target
                            && findFlight.Current(generation, GetTickCount64()),
                        GetTickCount64() - summonRequestAt, map, AgentBridge::CurrentMapId());
                },
                [generation]() {
                    if (findFlight.pending && findFlight.generation == generation) findFlight.sent = true;
                })) {
            findFlight.Finish(false);
            if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "send_failed");
        } else {
            followRequestId = id;
            followRequestMap = map;
            summonRequesterGbk = targetGbk;
            summonRequesterUtf8 = target;
            summonPending = true;
            summonRequestAt = now;
        }
    }
}

void Tick() {
    PollReviveReply();
    PollQuestReply();
    ReportSummonOutcome();
    PollSupplyReply();
    if (!summonRouteMaps.empty() && !summonCallerGbk.empty()) {
        const std::uint32_t current = AgentBridge::CurrentMapId();
        if (current != lastTravelMapId) {
            lastTravelMapId = current;
            const auto found = std::find(summonRouteMaps.begin(), summonRouteMaps.end(), current);
            if (found != summonRouteMaps.end()) {
                const auto index = static_cast<std::size_t>(found - summonRouteMaps.begin()) + 1;
                if (index < summonRouteMaps.size())
                    SendWhisper(summonCallerGbk, "到达" + Utf8ToGbk(MapDescription(current)) + "（第 "
                                                     + std::to_string(index) + "/"
                                                     + std::to_string(summonRouteMaps.size()) + " 段）");
            }
        }
    }
    if (summonPending && !followRequestId.empty() && !FollowRequestActive(followRequestId, summonRequesterUtf8)) {
        findFlight.Finish(true, GetTickCount64());
        summonPending = false;
        summonResultReady = false;
        followRequestId.clear();
        summonRequesterGbk.clear();
        summonRequesterUtf8.clear();
    }
    PollFollowRequest();
    if (summonPending && findFlight.Expired(GetTickCount64())) {
        findFlight.Finish(true, GetTickCount64());
        summonPending = false;
        summonResultReady = false;
        if (!followRequestId.empty()) {
            if (FollowRequestActive(followRequestId, summonRequesterUtf8))
                WriteFollowResult(followRequestId, summonRequesterUtf8, "timeout_or_offline");
            followRequestId.clear();
        } else {
            SendWhisper(summonRequesterGbk, "无法确认你的位置（查询超时）");
        }
        AppendLog(Timestamp() + " summon: location lookup timed out for " + summonRequesterUtf8);
        summonRequesterGbk.clear();
        summonRequesterUtf8.clear();
        return;
    }
    if (!summonResultReady || !findFlight.Accept(summonRequesterGbk, GetTickCount64())) return;
    findFlight.Finish(false);
    summonResultReady = false;
    summonPending = false;
    const std::string requesterGbk = summonRequesterGbk;
    const std::string requesterUtf8 = summonRequesterUtf8;
    summonRequesterGbk.clear();
    summonRequesterUtf8.clear();
    const auto reply = [&](const std::string& gbk) {
        if (!gbk.empty()) SendWhisper(requesterGbk, gbk);
    };
    const std::uint32_t currentMap = AgentBridge::CurrentMapId();
    if (!followRequestId.empty()) {
        if (!FollowRequestActive(followRequestId, requesterUtf8)) {
            followRequestId.clear();
            return;
        }
        std::string status;
        if (currentMap != followRequestMap)
            status = "invalid";
        else if (summonResultType == 1) {
            if (summonResultField == currentMap)
                status = "same_map";
            else if (WriteSummonRoute(currentMap, summonResultField, "Z:\\work\\bot\\route.follow.json",
                                      followRequestId))
                status = "route_ready";
            else
                status = "no_route";
        } else if (summonResultType == 3)
            status = "different_channel";
        else if (summonResultType == 2)
            status = "cash_shop";
        else if (summonResultType == 0)
            status = "itc";
        else
            status = "invalid";
        if (FollowRequestActive(followRequestId, requesterUtf8) && AgentBridge::CurrentMapId() == followRequestMap)
            WriteFollowResult(followRequestId, requesterUtf8, status, currentMap, summonResultField);
        followRequestId.clear();
        return;
    }
    if (summonResultType == 1) {
        // Same channel: field is the requester's map id.
        const std::uint32_t targetMap = summonResultField;
        if (targetMap == currentMap) {
            if (WriteBotCommand("follow", requesterUtf8))
                reply("我就在你旁边，开始跟随");
            else
                reply("指令队列已满，稍后重试");
            AppendLog(Timestamp() + " summon: requester on same map, follow queued for " + requesterUtf8);
        } else {
            std::vector<std::uint32_t> routeMaps;
            if (!WriteSummonRoute(currentMap, targetMap, "Z:\\work\\bot\\route.summon.json", {}, &routeMaps)) {
                reply("无法找到从当前地图到你的路线");
                AppendLog(Timestamp() + " summon: no route from " + std::to_string(currentMap) + " to "
                          + std::to_string(targetMap));
            } else if (!WriteBotCommand("travel", requesterUtf8)) {
                reply("指令队列已满，稍后重试");
            } else {
                summonCallerGbk = requesterGbk;
                summonTargetMap = targetMap;
                summonRouteMaps = routeMaps;
                lastTravelMapId = currentMap;
                reply("我在" + Utf8ToGbk(MapDescription(currentMap)) + "，正在前往"
                      + Utf8ToGbk(MapDescription(targetMap)));
                std::string route = "路线：";
                for (std::size_t index = 0; index < routeMaps.size(); ++index) {
                    const std::string name = Utf8ToGbk(MapDescription(routeMaps[index]));
                    const std::string entry = (route == "路线：" ? "" : "→") + name;
                    if (route.size() + entry.size() > 110) {
                        reply(route);
                        route = "→" + name;
                    } else {
                        route += entry;
                    }
                }
                if (route != "路线：") reply(route);
                AppendLog(Timestamp() + " summon: travel queued to map " + std::to_string(targetMap));
            }
        }
    } else if (summonResultType == 3) {
        reply("你在另一个频道，跨频道无法寻路，请来到我所在的频道");
        AppendLog(Timestamp() + " summon: requester on another channel");
    } else if (summonResultType == 0) {
        reply("你在交易中心，无法寻路");
        AppendLog(Timestamp() + " summon: requester in ITC");
    } else if (summonResultType == 2) {
        reply("你在现金商店，无法寻路");
        AppendLog(Timestamp() + " summon: requester in cash shop");
    } else {
        reply("无法确认你的位置");
        AppendLog(Timestamp() + " summon: unknown location result type " + std::to_string(summonResultType));
    }
}

} // namespace NativeChatReply
} // namespace BeiDouBridge
