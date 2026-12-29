// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Native transport only: forward decoded chat to the active Lua reader,
// deliver service replies and return the result of explicit player lookups.
#include "stdafx.h"
#include "NativeChatReply.h"
#include "FollowFindProtocol.h"
#include "AgentBridge.h"
#include "NativeChatQueue.h"
#include "NativeObservation.h"
#include "NativeParty.h"

#include "../../shared/img/ImgResources.h"

#include <array>
#include <sstream>
#include <cstdint>
#include <cstdio>
#include <cstring>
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

constexpr std::size_t kLogLimitBytes = 1024 * 1024;

Inbox inbox;
FollowFindProtocol::FindFlight findFlight;
FollowFindProtocol::Identity pendingFind;
bool findResultReady = false;
unsigned char findResultType = 0;
std::uint32_t findResultField = 0;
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

std::string EnvironmentValue(const char* name) {
    const DWORD size = GetEnvironmentVariableA(name, nullptr, 0);
    if (size == 0) return {};
    std::string value(size, '\0');
    const DWORD written = GetEnvironmentVariableA(name, &value[0], size);
    if (written == 0 || written >= size) return {};
    value.resize(written);
    return value;
}

std::string NextChatId(std::uint64_t created) {
    static volatile LONG sequence = 0;
    const LONG next = InterlockedIncrement(&sequence);
    return "chat_" + std::to_string(created) + "_" + std::to_string(GetCurrentProcessId()) + "_"
           + std::to_string(GetCurrentThreadId()) + "_" + std::to_string(next);
}

void Receive(const char* channel, const std::string& sender, const std::string& text, std::size_t bytes) {
    const auto created = NowMilliseconds();
    const auto id = NextChatId(created);
    const auto generation = std::strcmp(channel, "party") == 0 ? NativeParty::Generation() : 0;
    if (inbox.Receive(channel, sender, text, bytes, id, created, generation) == Inbox::Delivery::DroppedOldest)
        AppendLog(Timestamp() + " chat inbox full: oldest message dropped");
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

const MapleControl::Value* Member(const MapleControl::Value& object, const char* key) {
    for (const auto& entry : object.Members())
        if (entry.first == key) return &entry.second;
    return nullptr;
}

bool WriteFollowRoute(std::uint32_t from, std::uint32_t goal, const std::string& requestId) {
    const std::string path = "Z:\\work\\bot\\route.follow.json";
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
    route << "{\"request_id\":\"" << requestId << "\",";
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
        route << "{\"map\":" << static_cast<std::uint32_t>(map->Number()) << ",\"portal\":\"" << portal->Text()
              << "\",\"x\":" << static_cast<int>(point[0].Number()) << ",\"y\":" << static_cast<int>(point[1].Number())
              << "}";
    }
    route << "]}";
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
    Receive("party", senderUtf8, messageUtf8, message.size());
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
    Receive("whisper", senderUtf8, messageUtf8, message.size());
}

void HandleLocationResult(const unsigned char* data, std::size_t size) {
    if (!findFlight.pending || findResultReady) return;
    std::size_t offset = 7;
    std::string name;
    if (!ReadString(data, size, offset, name)) return;
    if (!findFlight.Accept(name, GetTickCount64())) return;
    if (offset + 5 > size) return;
    findResultType = data[offset];
    std::memcpy(&findResultField, data + offset + 1, sizeof(findResultField));
    findResultReady = true;
    AppendLog(Timestamp() + " follow find: location result type=" + std::to_string(findResultType) + " field "
              + std::to_string(findResultField));
}

} // namespace

MapleControl::Value PollChat() {
    return inbox.Poll();
}

MapleControl::Value SentChat() {
    return inbox.Sent();
}

void OnChatSent(NativeChatQueue::Channel channel, const std::string& cp936Target, const std::string& cp936Text,
                const MapleControl::ChatMetadata& meta) {
    const auto created = NowMilliseconds();
    const auto generation = channel == NativeChatQueue::Channel::Party ? NativeParty::Generation() : 0;
    if (inbox.RecordSent(channel, GbkToUtf8(cp936Target), GbkToUtf8(cp936Text), NextChatId(created), created,
                         generation, meta)
        == Inbox::Delivery::DroppedOldest)
        AppendLog(Timestamp() + " chat sent queue full: oldest message dropped");
}

void ReleaseChat() {
    inbox.Release();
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

bool SendChat(const std::string& target, const std::string& text, const MapleControl::ChatMetadata& meta,
              std::string& error) {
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
    // The server broadcasts to the roster at dispatch, not at enqueue. Never carry a queued line into a new roster.
    if (target.empty()) {
        const auto generation = NativeParty::Generation();
        if (NativeChatQueue::Enqueue(
                NativeChatQueue::Channel::Party, body, {},
                [generation]() { return NativeParty::Generation() == generation; }, {}, meta))
            return true;
    } else if (NativeChatQueue::Enqueue(NativeChatQueue::Channel::Whisper, body, name, {}, {}, meta)) {
        return true;
    }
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
    } else if (findFlight.pending) {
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
                    const auto at = GetTickCount64();
                    return FollowFindProtocol::CanSend({id, target}, active, findFlight.Current(generation, at),
                                                       at - findFlight.started, map, AgentBridge::CurrentMapId());
                },
                [generation]() {
                    if (findFlight.pending && findFlight.generation == generation) findFlight.sent = true;
                })) {
            findFlight.Finish(false);
            if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "send_failed");
        } else {
            pendingFind = request;
            followRequestMap = map;
            findResultReady = false;
        }
    }
}

void Tick() {
    PollQuestReply();
    PollSupplyReply();
    if (findFlight.pending && !FollowRequestActive(pendingFind.id, pendingFind.target))
        findFlight.Finish(true, GetTickCount64());
    PollFollowRequest();
    if (!findFlight.pending) return;
    const auto& id = pendingFind.id;
    const auto& target = pendingFind.target;
    const auto now = GetTickCount64();
    if (findFlight.Expired(now)) {
        findFlight.Finish(true, now);
        if (FollowRequestActive(id, target)) WriteFollowResult(id, target, "timeout_or_offline");
        return;
    }
    // HandleLocationResult already checked the response name and actual dispatch.
    if (!findResultReady) return;
    findFlight.Finish(false);
    if (!FollowRequestActive(id, target)) return;
    const std::uint32_t currentMap = AgentBridge::CurrentMapId();
    const char* status = "invalid";
    if (currentMap == followRequestMap) {
        if (findResultType == 1) {
            if (findResultField == currentMap)
                status = "same_map";
            else
                status = WriteFollowRoute(currentMap, findResultField, id) ? "route_ready" : "no_route";
        } else if (findResultType == 3)
            status = "different_channel";
        else if (findResultType == 2)
            status = "cash_shop";
        else if (findResultType == 0)
            status = "itc";
    }
    if (FollowRequestActive(id, target) && AgentBridge::CurrentMapId() == followRequestMap)
        WriteFollowResult(id, target, status, currentMap, findResultField);
}

} // namespace NativeChatReply
} // namespace BeiDouBridge
