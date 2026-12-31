#include "stdafx.h"
#include "SelectCharMacFix.h"
#include "NativeLocalAttacks.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {
constexpr WORD kOpcodeSelectChar = 0x0013;
constexpr const char* kTraceOpcodeEnv = "MAPLE_BRIDGE_TRACE_OPCODES";
constexpr const char* kTraceLogName = "packets.log";

struct COutPacket {
    int Loopback;
    union {
        unsigned char* Data;
        void* Unk;
        unsigned short* Header;
    };
    unsigned long Size;
    unsigned int Offset;
    int EncryptedByShanda;
};

using SendPacket_t = void(__fastcall*)(void* pThis, void* edx, COutPacket* packet);
static SendPacket_t g_SendPacket = reinterpret_cast<SendPacket_t>(0x0049637B);
bool sendHookInstalled = false;

static unsigned short ReadU16(const unsigned char* ptr) {
    return static_cast<unsigned short>(ptr[0] | (ptr[1] << 8));
}

static void WriteU16(unsigned char* ptr, unsigned short value) {
    ptr[0] = static_cast<unsigned char>(value & 0xFF);
    ptr[1] = static_cast<unsigned char>((value >> 8) & 0xFF);
}

std::string BridgeDirectory() {
    std::array<char, MAX_PATH> value{};
    const DWORD length = GetEnvironmentVariableA("MAPLE_BRIDGE_DIR", value.data(), static_cast<DWORD>(value.size()));
    if (length == 0 || length >= value.size()) return {};
    return std::string(value.data(), length);
}

void AppendTraceLog(const std::string& line) {
    const std::string directory = BridgeDirectory();
    if (directory.empty()) return;
    const std::string path = directory + "\\" + kTraceLogName;
    HANDLE file = CreateFileA(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    const std::string record = line + "\r\n";
    DWORD written = 0;
    WriteFile(file, record.data(), static_cast<DWORD>(record.size()), &written, nullptr);
    CloseHandle(file);
}

const std::vector<unsigned short>& TraceOpcodes() {
    static const std::vector<unsigned short> opcodes = [] {
        char value[256]{};
        const DWORD length = GetEnvironmentVariableA(kTraceOpcodeEnv, value, static_cast<DWORD>(sizeof(value)));
        std::vector<unsigned short> parsed;
        if (length == 0 || length >= sizeof(value)) return parsed;
        const std::string text(value, length);
        if (text == "1") {
            parsed = {0x009C, 0x003A, 0x003C, 0x003D, 0x0031};
            return parsed;
        }
        std::size_t start = 0;
        while (start < text.size()) {
            std::size_t comma = text.find(',', start);
            if (comma == std::string::npos) comma = text.size();
            const std::string token = text.substr(start, comma - start);
            if (!token.empty()) {
                char* end = nullptr;
                const unsigned long parsedValue = std::strtoul(token.c_str(), &end, 16);
                if (end != token.c_str() && *end == '\0' && parsedValue <= 0xFFFF) {
                    parsed.push_back(static_cast<unsigned short>(parsedValue));
                }
            }
            start = comma + 1;
        }
        return parsed;
    }();
    return opcodes;
}

void TraceOutgoingPacket(const COutPacket* packet) {
    const std::vector<unsigned short>& opcodes = TraceOpcodes();
    if (opcodes.empty() || packet == nullptr || packet->Data == nullptr || packet->Size < 2) return;
    const unsigned short opcode = ReadU16(packet->Data);
    if (std::find(opcodes.begin(), opcodes.end(), opcode) == opcodes.end()) return;

    SYSTEMTIME now{};
    GetLocalTime(&now);
    char timestamp[40]{};
    sprintf_s(timestamp, sizeof(timestamp), "%04d-%02d-%02d %02d:%02d:%02d.%03d", static_cast<int>(now.wYear),
              static_cast<int>(now.wMonth), static_cast<int>(now.wDay), static_cast<int>(now.wHour),
              static_cast<int>(now.wMinute), static_cast<int>(now.wSecond), static_cast<int>(now.wMilliseconds));

    const std::size_t previewLength = std::min<std::size_t>(32, packet->Size);
    std::array<char, 64 + 1> preview{};
    for (std::size_t i = 0; i < previewLength; ++i) {
        sprintf_s(preview.data() + i * 2, preview.size() - i * 2, "%02X", packet->Data[i]);
    }

    char header[96]{};
    sprintf_s(header, sizeof(header), " opcode=0x%04X len=%lu data=", static_cast<unsigned int>(opcode),
              packet->Size);
    AppendTraceLog(std::string(timestamp) + header + preview.data());
}

static bool TryBuildMacFromHostString(const unsigned char* hostString, std::size_t hostLength, char (&macText)[18]) {
    if (hostString == nullptr || hostLength < 12) {
        return false;
    }

    char hexDigits[12] = {};
    std::size_t hexCount = 0;
    for (std::size_t i = 0; i < hostLength; ++i) {
        const unsigned char ch = hostString[i];
        if (ch == '_') {
            break;
        }
        if (!std::isxdigit(ch) || hexCount >= sizeof(hexDigits)) {
            return false;
        }
        hexDigits[hexCount++] = static_cast<char>(std::toupper(ch));
    }

    if (hexCount != sizeof(hexDigits)) {
        return false;
    }

    sprintf_s(
        macText,
        sizeof(macText),
        "%.2s-%.2s-%.2s-%.2s-%.2s-%.2s",
        hexDigits,
        hexDigits + 2,
        hexDigits + 4,
        hexDigits + 6,
        hexDigits + 8,
        hexDigits + 10);
    return true;
}

static bool RewriteSelectCharMacList(COutPacket* packet) {
    if (packet == nullptr || packet->Data == nullptr || packet->Size < 10) {
        return false;
    }

    unsigned char* data = packet->Data;
    const std::size_t packetSize = packet->Size;
    if (ReadU16(data) != kOpcodeSelectChar) {
        return false;
    }

    const std::size_t macLengthPos = 6;
    if (packetSize < macLengthPos + 2) {
        return false;
    }

    const unsigned short macLength = ReadU16(data + macLengthPos);
    const std::size_t macPos = macLengthPos + 2;
    if (packetSize < macPos + macLength + 2 || macLength < 17) {
        return false;
    }

    const std::size_t hostLengthPos = macPos + macLength;
    const unsigned short hostLength = ReadU16(data + hostLengthPos);
    const std::size_t hostPos = hostLengthPos + 2;
    if (packetSize < hostPos + hostLength) {
        return false;
    }

    char canonicalMac[18] = {};
    if (!TryBuildMacFromHostString(data + hostPos, hostLength, canonicalMac)) {
        return false;
    }

    if (macLength == 17 && std::memcmp(data + macPos, canonicalMac, 17) == 0) {
        return false;
    }

    const std::size_t bytesAfterMacs = packetSize - hostLengthPos;
    const std::size_t newMacLength = 17;
    const std::size_t shrinkBytes = macLength - newMacLength;
    unsigned char* newHostLengthPos = data + macPos + newMacLength;
    if (shrinkBytes > 0) {
        std::memmove(newHostLengthPos, data + hostLengthPos, bytesAfterMacs);
    }

    WriteU16(data + macLengthPos, static_cast<unsigned short>(newMacLength));
    std::memcpy(data + macPos, canonicalMac, newMacLength);
    packet->Size = static_cast<unsigned long>(packetSize - shrinkBytes);
    return true;
}

static void __fastcall SendPacket_Hook(void* pThis, void* edx, COutPacket* packet) {
    if (packet && !packet->Loopback && packet->Data && BeiDouBridge::NativeLocalAttacks::IsAttack(packet->Data, packet->Size))
        BeiDouBridge::NativeLocalAttacks::Observe(packet->Data, packet->Size);
    RewriteSelectCharMacList(packet);
    TraceOutgoingPacket(packet);
    g_SendPacket(pThis, edx, packet);
}
}

void HookSelectCharMacFix(bool enable) {
    if (Memory::SetHook(enable, reinterpret_cast<void**>(&g_SendPacket), SendPacket_Hook)) sendHookInstalled = enable;
}

bool BeiDouBridge::NativeLocalAttacks::Installed() {
    return sendHookInstalled;
}
