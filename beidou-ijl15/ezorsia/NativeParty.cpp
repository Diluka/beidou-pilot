// SPDX-License-Identifier: AGPL-3.0-or-later
// Party actions use the game's existing client send path and do not control movement or combat.
#include "stdafx.h"
#include "NativeParty.h"
#include "NativeObservation.h"
#include <array>
#include <fstream>
#include <vector>

namespace BeiDouBridge {
namespace NativeParty {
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

constexpr unsigned short kPartySendOpcode = 0x007C;
constexpr unsigned char kPartyCreateOperation = 0x01;
constexpr unsigned char kPartyLeaveOperation = 0x02;
constexpr unsigned char kPartyAcceptOperation = 0x03;
constexpr unsigned char kPartyInviteOperation = 0x04;
SendPacketFn sendPacket = reinterpret_cast<SendPacketFn>(kSendPacketAddress);
NativePartyFacts::State party;
MapleControl::Value receipt;
std::vector<std::string> commands;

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

void AppendU16(std::vector<unsigned char>& payload, std::size_t value) {
    payload.push_back(static_cast<unsigned char>(value & 0xFF));
    payload.push_back(static_cast<unsigned char>((value >> 8) & 0xFF));
}

void AppendBytes(std::vector<unsigned char>& payload, const std::string& value) {
    payload.insert(payload.end(), value.begin(), value.end());
}

// V17 uses CP936 in the server's invite-by-name operation. A conversion that
// substitutes a different name is not a valid way to resolve a selected CID.
std::string GameName(const std::string& name) {
    std::array<wchar_t, 13> wide{};
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name.data(), static_cast<int>(name.size()),
                                          wide.data(), static_cast<int>(wide.size()));
    if (!count) return {};
    std::array<char, 13> result{};
    BOOL replaced = FALSE;
    const int length = WideCharToMultiByte(936, WC_NO_BEST_FIT_CHARS, wide.data(), count, result.data(),
                                           static_cast<int>(result.size()), nullptr, &replaced);
    if (!length || replaced) return {};
    return std::string(result.data(), length);
}

bool SendPartyPacket(unsigned char operation, std::uint32_t id = 0, const std::string& name = {}) {
    std::vector<unsigned char> payload;
    AppendU16(payload, kPartySendOpcode);
    payload.push_back(operation);
    if (operation == kPartyAcceptOperation) {
        for (unsigned i = 0; i < 4; ++i) payload.push_back(static_cast<unsigned char>(id >> (8 * i)));
    } else if (operation == kPartyInviteOperation) {
        if (name.empty() || name.size() > 13) return false;
        AppendU16(payload, name.size());
        AppendBytes(payload, name);
    }
    return SendPayload(payload);
}

// A bare accept leaves V17's old invitation on screen for three minutes. During that time a
// new invite from the same party may be declined by the original client before it reaches us.
// Prefer the verified native primary button, falling back to the old packet only *before* dispatch.
bool AcceptNotification(std::uint32_t id) {
    auto view = NativeObservation::Collect("notifications");
    if (view.status != "ok") return false;
    for (auto item : view.data["notifications"].Elements()) {
        if (item["party_id"].Number() != id || !item["available"].Boolean()) continue;
        for (auto button : item["buttons"].Elements()) {
            if (button["control_id"].Number() != 2000 || !button["enabled"].Boolean()) continue;
            std::uintptr_t address = 0;
            std::istringstream input(item["window"]["address"].Text());
            if (!(input >> std::hex >> address) || !address) return false;
            using NativeObservation::Read;
            try {
                const auto table = Read<std::uint32_t>(address);
                if (table != 0x00AF3BF0 || Read<std::uint32_t>(table + 0x20) != 0x00522585
                    || Read<std::uint32_t>(address + 0xC4) != 5 || Read<std::uint32_t>(address + 0xDC) != id)
                    return false;
            } catch (const NativeObservation::ReadError&) {
                return false;
            }
            using Respond = void(__thiscall*)(void*, int);
            reinterpret_cast<Respond>(0x00522585)(reinterpret_cast<void*>(address), 2000);
            return true;
        }
    }
    return false;
}

// Claim before reading. A busy or failed claim cannot dispatch, and a claimed request is never replayed.
std::string Claim(const std::string& path) {
    if (GetFileAttributesA(path.c_str()) == INVALID_FILE_ATTRIBUTES) return {};
    const auto claimed = path + ".done";
    if (!MoveFileExA(path.c_str(), claimed.c_str(), MOVEFILE_REPLACE_EXISTING)) return {};
    HANDLE file = CreateFileA(claimed.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr);
    if (file == INVALID_HANDLE_VALUE) return {};
    std::array<char, 4096> bytes{};
    DWORD length = 0;
    const bool read = ReadFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &length, nullptr) != 0;
    CloseHandle(file);
    if (!read || length >= bytes.size()) return {};
    return std::string(bytes.data(), length);
}

// The role mount is independent of the current run's bridge directory.
const char* CheckManagement() {
    constexpr auto path = "Z:\\work\\bot\\config.conf";
    std::ifstream config(path, std::ios::binary);
    if (!config && GetFileAttributesA(path) == INVALID_FILE_ATTRIBUTES) {
        const auto error = GetLastError();
        if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) return nullptr;
    }
    const auto reason = ManagementError(config);
    // An invitation or quick action can preempt a partially dispatched legacy batch.
    if (reason) commands.clear();
    return reason;
}

// The legacy party-cmd.txt channel still accepts local CP936 names.
void LegacyCommand(const std::string& directory, std::uint32_t actor) {
    if (commands.empty()) {
        std::istringstream lines(Claim(directory + "\\party-cmd.txt"));
        for (std::string line; std::getline(lines, line);) {
            auto first = line.find_first_not_of(" \t");
            if (first == std::string::npos || line[first] == '#') continue;
            commands.push_back(line.substr(first, line.find_last_not_of(" \t\r") - first + 1));
        }
    }
    if (commands.empty() || CheckManagement()) return;
    const auto command = commands.front();
    commands.erase(commands.begin());
    if (command == "create" && party.CanInvite(actor) && !party.Joined(actor))
        SendPartyPacket(kPartyCreateOperation);
    else if (command == "leave" && party.Joined(actor))
        SendPartyPacket(kPartyLeaveOperation);
    else if (command.rfind("invite ", 0) == 0 && party.CanInvite(actor))
        SendPartyPacket(kPartyInviteOperation, 0, command.substr(7));
}
} // namespace

void OnPacket(const unsigned char* data, std::size_t size) {
    party.Observe(data, size);
}

MapleControl::Value Character(std::uint32_t cid) {
    return party.Character(cid);
}

std::uint64_t Generation() {
    return party.Generation();
}

const MapleControl::Value& Receipt() {
    return receipt;
}

void Tick(const MapleControl::State& state, const std::string& directory, const std::string& run, std::uint64_t now) {
    if (!state.ready || !state.characterKnown || directory.empty()) return;
    const auto actor = state.character.id;
    if (const auto id = party.TakeInvitation(actor)) {
        // Consume only our pending auto-response. Leave the game's dialog to the player.
        if (CheckManagement()) return;
        if (!AcceptNotification(id)) SendPartyPacket(kPartyAcceptOperation, id);
        return;
    }
    const auto line = Claim(directory + "\\party-action.txt");
    if (line.empty()) return LegacyCommand(directory, actor);
    Request request;
    if (!request.Parse(line)) return;
    std::string name;
    const char* reason = CheckManagement();
    if (!reason) reason = request.Check(state, party, run, now, name);
    if (!reason && request.action == "invite") {
        name = GameName(name);
        if (name.empty()) reason = "target_unavailable";
    }
    if (!reason && !SendPartyPacket(request.action == "invite" ? kPartyInviteOperation : kPartyLeaveOperation, 0, name))
        reason = "send_unavailable";
    receipt = MapleControl::Value::Object({{"request_id", request.requestId},
                                           {"action", request.action},
                                           {"status", reason ? "rejected" : "dispatched"},
                                           {"reason", reason ? reason : ""}});
}
} // namespace NativeParty
} // namespace BeiDouBridge
