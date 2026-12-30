// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Original-client login/creation action lane.
//
// Every action revalidates the observed identity and page before calling one
// original client routine on the game thread. Unknown or changed state is
// reported as rejected; nothing is retried and no packet or field is forged.
#include "stdafx.h"
#include "LoginAction.h"
#include "LoginActionProtocol.h"
#include "NativeObservation.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <string>
#include <utility>
#include <vector>

namespace BeiDouBridge {
namespace LoginAction {
namespace {

// BeiDou Client V17, EXE SHA256
// 1198fa57ca5a7c489bae43ec13c69681d9cabe0f96762f3dc0357facf2e7d4df.
const std::uint32_t kLoginState = 0x00BEDED4;
const std::uint32_t kLoginVtable = 0x00AF6B24;
const std::uint32_t kWindowManager = 0x00BEC20C;
const std::uint32_t kWindowManagerVtable = 0x00B3F13C;
const std::uint32_t kActiveWindowList = 0x00BF1650;

const std::uint32_t kTermsVtable = 0x00AF79C8;
const std::uint32_t kGenderVtable = 0x00AF7298;
const std::uint32_t kLoginFormVtable = 0x00AF7940;
const std::uint32_t kWorldVtable = 0x00AF7A90;
const std::uint32_t kChannelVtable = 0x00AF7B4C;
const std::uint32_t kCharacterListVtable = 0x00AF6D90;
const std::uint32_t kAvatarWindow = 0x00BEDA4C;
const std::uint32_t kAvatarVtable = 0x00AF6F04;
const std::uint32_t kCategoryVtable = 0x00AF7360;
const std::uint32_t kNameVtable = 0x00AF7564;
const std::uint32_t kAppearanceVtable = 0x00AF777C;

const std::uint32_t kTermsButton = 0x00621B0D;
const std::uint32_t kWorldButton = 0x00624AE8;
const std::uint32_t kChannelButton = 0x00628978;
const std::uint32_t kCharacterListButton = 0x00601667;
const std::uint32_t kCategoryButton = 0x0061747F;
const std::uint32_t kNameButton = 0x006175EA;
const std::uint32_t kAppearanceButton = 0x006182E9;

const std::uint32_t kStepLogin = 0;
const std::uint32_t kStepWorld = 1;
const std::uint32_t kStepCharacterList = 2;
const std::uint32_t kStepCategory = 3;
const std::uint32_t kStepCreate = 4;

using SubmitLogin = int(__thiscall*)(void*, const char*, const char*);
using SendGender = void(__thiscall*)(void*, int);
using SelectChannel = void(__thiscall*)(void*, int, int);
using FocusCharacter = void(__thiscall*)(void*, int);
// CLogin::CheckName receives the client's reference-counted narrow string, not
// a raw char pointer; the name page builds one from the edit control first.
using CheckName = void(__thiscall*)(void*, std::uint32_t*);
using AssignString = void(__thiscall*)(void*, const char*, int);
using ReleaseString = void(__thiscall*)(void*);
using ButtonHandler = void(__thiscall*)(void*, int);

const auto submitLogin = reinterpret_cast<SubmitLogin>(0x005F6952);
const auto sendGender = reinterpret_cast<SendGender>(0x005FC68C);
const auto selectChannel = reinterpret_cast<SelectChannel>(0x005F6D6A);
const auto focusCharacter = reinterpret_cast<FocusCharacter>(0x0060599B);
const auto checkName = reinterpret_cast<CheckName>(0x005F7FE7);
const auto assignString = reinterpret_cast<AssignString>(0x00414617);
const auto releaseString = reinterpret_cast<ReleaseString>(0x004062DF);

struct LoginState {
    std::uint32_t login = 0;
    std::uint32_t step = 0;
    std::uint32_t transition = 0;
    std::uint32_t pending = 0;
};

struct WindowSpec {
    std::uint32_t vtable;
    std::uint32_t button;
    std::uint32_t ownerOffset;
    std::uint32_t step;
};

const WindowSpec windows[] = {
    {kTermsVtable, kTermsButton, 0, kStepLogin},
    {kWorldVtable, kWorldButton, 0x80, kStepWorld},
    {kChannelVtable, kChannelButton, 0xD4, kStepWorld},
    {kCharacterListVtable, kCharacterListButton, 0x70, kStepCharacterList},
    {kCategoryVtable, kCategoryButton, 0x6C, kStepCategory},
    {kNameVtable, kNameButton, 0x6C, kStepCreate},
    {kAppearanceVtable, kAppearanceButton, 0x6C, kStepCreate},
};

std::string Quote(const std::string& text) {
    std::string quoted = "\"";
    for (const char character : text) {
        switch (character) {
        case '"':
            quoted += "\\\"";
            break;
        case '\\':
            quoted += "\\\\";
            break;
        case '\n':
            quoted += "\\n";
            break;
        case '\r':
            quoted += "\\r";
            break;
        case '\t':
            quoted += "\\t";
            break;
        default:
            if (static_cast<unsigned char>(character) < 0x20) {
                const char digits[] = "0123456789abcdef";
                quoted += "\\u00";
                quoted += digits[(static_cast<unsigned char>(character) >> 4) & 0x0F];
                quoted += digits[static_cast<unsigned char>(character) & 0x0F];
            } else {
                quoted += character;
            }
        }
    }
    quoted += '"';
    return quoted;
}

bool WriteResult(const std::string& directory, const std::string& instance, const std::string& run,
                 const ProtocolRequest& request, const DispatchResult& result) {
    std::ostringstream out;
    out << "{\"protocol\":2,\"instance_id\":" << Quote(instance) << ",\"run_id\":" << Quote(run)
        << ",\"pid\":" << GetCurrentProcessId() << ",\"request_id\":" << Quote(request.requestId)
        << ",\"deadline_ms\":" << request.deadlineMs << ",\"action\":" << Quote(request.action) << ",\"status\":"
        << Quote(result.unknown      ? "unknown"
                 : result.dispatched ? "dispatched"
                                     : "rejected")
        << ",\"reason\":" << (result.reason.empty() ? "null" : Quote(result.reason)) << "}\n";
    const std::string bytes = out.str();
    const std::string temporary = directory + "\\login-action-result-" + request.requestId + ".tmp";
    const std::string target = directory + "\\login-action-result-" + request.requestId + ".json";
    const HANDLE file =
        CreateFileA(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    const bool complete =
        WriteFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &written, nullptr) && written == bytes.size();
    const bool closed = CloseHandle(file) != FALSE;
    return complete && closed && MoveFileExA(temporary.c_str(), target.c_str(), MOVEFILE_WRITE_THROUGH);
}

bool ReadRequest(const std::string& directory, ProtocolRequest& request) {
    const std::string path = directory + "\\login-action.txt";
    const std::string claimed = directory + "\\login-action-claimed.txt";
    if (!MoveFileExA(path.c_str(), claimed.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) return false;
    const HANDLE input = CreateFileA(claimed.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                     FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    if (input == INVALID_HANDLE_VALUE) {
        DeleteFileA(claimed.c_str());
        return false;
    }
    std::array<char, 4097> bytes{};
    DWORD length = 0;
    const bool complete = ReadFile(input, bytes.data(), 4096, &length, nullptr) != FALSE && length < 4096;
    const bool closed = CloseHandle(input) != FALSE;
    return complete && closed && ParseRequestLine(std::string(bytes.data(), length), request);
}

std::uint64_t UnixMilliseconds() {
    return static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch())
            .count());
}

bool Read32(const std::uint32_t address, std::uint32_t& value) {
    if (address == 0) return false;
    try {
        value = NativeObservation::Read<std::uint32_t>(address);
        return true;
    } catch (...) {
        return false;
    }
}

bool LoadLogin(LoginState& state) {
    std::uint32_t manager = 0, table = 0;
    if (!Read32(kWindowManager, manager) || manager == 0) return false;
    if (!Read32(manager, table) || table != kWindowManagerVtable) return false;
    if (!Read32(kLoginState, state.login) || state.login == 0) return false;
    if (!Read32(state.login, table) || table != kLoginVtable) return false;
    return Read32(state.login + 0x168, state.step) && Read32(state.login + 0x16C, state.transition)
           && Read32(state.login + 0x170, state.pending);
}

bool ActiveWindow(const std::uint32_t address, std::uint32_t& table) {
    if (!Read32(address, table)) return false;
    bool known = false, present = false;
    try {
        present = NativeObservation::WindowActive(address, known);
    } catch (...) {
        return false;
    }
    return present && known;
}

bool WindowOwner(const std::uint32_t address, const std::uint32_t offset, const std::uint32_t login) {
    if (offset == 0) return true;
    std::uint32_t owner = 0;
    return Read32(address + offset, owner) && owner == login;
}

bool ButtonSlot(const std::uint32_t address, const std::uint32_t expected) {
    std::uint32_t table = 0, handler = 0;
    return Read32(address, table) && Read32(table + 0x20, handler) && handler == expected;
}

bool RequireStep(const LoginState& state, const std::uint32_t step) {
    return state.step == step && state.transition == 0 && state.pending == 0;
}

bool PageWindow(const LoginState& state, const std::uint32_t address, const std::uint32_t vtable,
                const std::uint32_t ownerOffset) {
    std::uint32_t table = 0;
    return ActiveWindow(address, table) && table == vtable && WindowOwner(address, ownerOffset, state.login);
}

const WindowSpec* FindWindowSpec(const std::uint32_t vtable) {
    for (const auto& spec : windows)
        if (spec.vtable == vtable) return &spec;
    return nullptr;
}

bool UniqueActiveWindow(const std::uint32_t address, const std::uint32_t vtable) {
    std::uint32_t beforeCount = 0, beforeHead = 0, beforeTail = 0;
    if (!Read32(kActiveWindowList, beforeCount) || !Read32(kActiveWindowList + 4, beforeHead)
        || !Read32(kActiveWindowList + 8, beforeTail) || beforeCount > 256)
        return false;
    std::uint32_t node = beforeHead;
    std::uint32_t matches = 0;
    bool expected = false;
    for (std::uint32_t index = 0; index < beforeCount; ++index) {
        if (node < 12) return false;
        std::uint32_t window = 0, table = 0, next = 0;
        if (!Read32(node, window) || !Read32(window, table) || !Read32(node - 12, next)) return false;
        if (table == vtable) {
            ++matches;
            expected = expected || window == address;
        }
        if (next > UINT32_MAX - 16) return false;
        node = next == 0 ? 0 : next + 16;
    }
    std::uint32_t afterCount = 0, afterHead = 0, afterTail = 0;
    return node == 0 && matches == 1 && expected && Read32(kActiveWindowList, afterCount)
           && Read32(kActiveWindowList + 4, afterHead) && Read32(kActiveWindowList + 8, afterTail)
           && beforeCount == afterCount && beforeHead == afterHead && beforeTail == afterTail;
}

bool ObserveCharacterSelection(const std::uint32_t address, const std::uint32_t expectedIndex,
                               const std::uint32_t characterId, CharacterSelectionSnapshot& snapshot,
                               std::string& reason) {
    LoginState state;
    const WindowSpec* spec = FindWindowSpec(kCharacterListVtable);
    if (!LoadLogin(state) || !RequireStep(state, kStepCharacterList) || spec == nullptr
        || !UniqueActiveWindow(address, kCharacterListVtable)
        || !PageWindow(state, address, kCharacterListVtable, spec->ownerOffset)
        || !ButtonSlot(address, kCharacterListButton)) {
        reason = "character_page_not_active";
        return false;
    }
    std::uint32_t table = 0, owner = 0, handler = 0, characters = 0, count = 0, selected = 0;
    if (!Read32(address, table) || !Read32(address + spec->ownerOffset, owner) || !Read32(table + 0x20, handler)
        || !Read32(state.login + 0x194, characters) || characters == 0 || !Read32(characters - 4, count) || count == 0
        || count > 24 || !Read32(state.login + 0x190, selected)) {
        reason = "character_selection_unavailable";
        return false;
    }
    std::vector<std::uint32_t> characterIds;
    characterIds.reserve(count);
    for (std::uint32_t slot = 0; slot < count; ++slot) {
        std::uint32_t candidate = 0;
        if (!Read32(characters + slot * 0x2AC, candidate)) {
            reason = "character_list_unavailable";
            return false;
        }
        characterIds.push_back(candidate);
    }
    if (!CharacterSlotMatches(expectedIndex, characterIds, characterId)) {
        reason = "character_identity_changed";
        return false;
    }
    snapshot = {state.login, state.step, state.transition, state.pending,          address, table, owner,
                handler,     characters, selected,         std::move(characterIds)};
    return true;
}

bool Dispatch(const ProtocolRequest& request, std::string& reason, bool& invocationStarted) {
    LoginState state;
    if (!LoadLogin(state)) {
        reason = "login_state_unavailable";
        return false;
    }
    if (request.action == "submit_login") {
        std::uint32_t address = 0;
        std::string user, password;
        if (!AddressArgument(request.arguments[0], address) || !TextArgument(request.arguments[1], user)
            || !TextArgument(request.arguments[2], password) || user.empty() || password.empty()) {
            reason = "invalid_arguments";
            return false;
        }
        if (!RequireStep(state, kStepLogin)) {
            reason = "login_state_changed";
            return false;
        }
        std::uint32_t table = 0, account = 0, secret = 0;
        if (!ActiveWindow(address, table) || table != kLoginFormVtable || !WindowOwner(address, 0x80, state.login)) {
            reason = "login_form_not_active";
            return false;
        }
        if (!Read32(address + 0xCC, account) || account == 0 || !Read32(address + 0xD4, secret) || secret == 0) {
            reason = "login_form_edits_unavailable";
            return false;
        }
        invocationStarted = true;
        const int accepted = submitLogin(reinterpret_cast<void*>(state.login), user.c_str(), password.c_str());
        if (accepted == 0) {
            reason = "login_submit_not_accepted";
            return false;
        }
        return true;
    }
    if (request.action == "accept_terms") {
        std::uint32_t address = 0;
        if (!AddressArgument(request.arguments[0], address)) {
            reason = "invalid_arguments";
            return false;
        }
        std::uint32_t table = 0;
        if (!RequireStep(state, kStepLogin) || !ActiveWindow(address, table) || table != kTermsVtable
            || !ButtonSlot(address, kTermsButton)) {
            reason = "terms_page_not_active";
            return false;
        }
        invocationStarted = true;
        reinterpret_cast<ButtonHandler>(kTermsButton)(reinterpret_cast<void*>(address), 1);
        return true;
    }
    if (request.action == "select_gender") {
        std::uint32_t address = 0;
        int gender = 0;
        if (!AddressArgument(request.arguments[0], address) || !IntegerArgument(request.arguments[1], 1, gender)) {
            reason = "invalid_arguments";
            return false;
        }
        std::uint32_t table = 0;
        if (!RequireStep(state, kStepLogin) || !ActiveWindow(address, table) || table != kGenderVtable) {
            reason = "gender_page_not_active";
            return false;
        }
        invocationStarted = true;
        sendGender(reinterpret_cast<void*>(state.login), gender);
        return true;
    }
    if (request.action == "select_world") {
        std::uint32_t address = 0;
        int index = 0;
        if (!AddressArgument(request.arguments[0], address) || !IntegerArgument(request.arguments[1], 30, index)) {
            reason = "invalid_arguments";
            return false;
        }
        const WindowSpec* spec = FindWindowSpec(kWorldVtable);
        if (!RequireStep(state, kStepWorld) || spec == nullptr
            || !PageWindow(state, address, kWorldVtable, spec->ownerOffset) || !ButtonSlot(address, kWorldButton)) {
            reason = "world_page_not_active";
            return false;
        }
        std::uint32_t count = 0;
        if (!Read32(address + 0x84, count) || static_cast<std::uint32_t>(index) >= count) {
            reason = "world_selection_unavailable";
            return false;
        }
        invocationStarted = true;
        reinterpret_cast<ButtonHandler>(kWorldButton)(reinterpret_cast<void*>(address), 1000 + index);
        return true;
    }
    if (request.action == "select_channel") {
        int channelIndex = 0;
        std::uint32_t address = 0;
        if (!IntegerArgument(request.arguments[0], 40, channelIndex)
            || !AddressArgument(request.arguments[1], address)) {
            reason = "invalid_arguments";
            return false;
        }
        std::uint32_t table = 0, ready = 0;
        if (!RequireStep(state, kStepWorld) || !ActiveWindow(address, table) || table != kChannelVtable
            || !WindowOwner(address, 0xD4, state.login) || !Read32(address + 0xB8, ready) || ready != 0) {
            reason = "channel_page_not_active";
            return false;
        }
        std::uint32_t entry = 0, worldValue = 0, channels = 0, channelCount = 0;
        if (!Read32(address + 0xE0, entry) || entry == 0 || !Read32(entry, worldValue)
            || !Read32(entry + 0x1C, channels) || channels == 0 || !Read32(channels - 4, channelCount)
            || static_cast<std::uint32_t>(channelIndex) >= channelCount || channelCount > 40) {
            reason = "channel_list_unavailable";
            return false;
        }
        invocationStarted = true;
        selectChannel(reinterpret_cast<void*>(state.login), static_cast<int>(worldValue), channelIndex);
        return true;
    }
    if (request.action == "select_character" || request.action == "focus_character") {
        std::uint32_t address = 0;
        int index = 0;
        int characterId = 0;
        if (!AddressArgument(request.arguments[0], address) || !IntegerArgument(request.arguments[1], 23, index)
            || !IntegerArgument(request.arguments[2], INT32_MAX, characterId) || characterId == 0) {
            reason = "invalid_arguments";
            return false;
        }
        CharacterSelectionSnapshot observed;
        CharacterSelectionSnapshot final;
        if (!ObserveCharacterSelection(address, static_cast<std::uint32_t>(index),
                                       static_cast<std::uint32_t>(characterId), observed, reason)
            || !ObserveCharacterSelection(address, static_cast<std::uint32_t>(index),
                                          static_cast<std::uint32_t>(characterId), final, reason)
            || !SameCharacterSelectionSnapshot(observed, final)) {
            if (reason.empty()) reason = "character_identity_changed";
            return false;
        }
        const auto slot = static_cast<std::uint32_t>(index);
        if (request.action == "focus_character") {
            // V17 CUIAvatar::SelectCharacter (also used by Left/Right) takes an absolute slot.
            // It dereferences one of 15 avatar entries and updates the page and selection, not Start.
            std::uint32_t avatar = 0, capacity = 0, entry = 0;
            if (slot >= 15 || !Read32(kAvatarWindow, avatar) || !UniqueActiveWindow(avatar, kAvatarVtable)
                || !PageWindow(state, avatar, kAvatarVtable, 0x6C) || state.login != final.login
                || !Read32(avatar + 0x12C, capacity) || slot >= capacity || !Read32(avatar + 0x70 + slot * 4, entry)
                || entry != final.characterArray + slot * 0x2AC) {
                reason = "character_avatar_unavailable";
                return false;
            }
            return InvokeBeforeDeadline(request, UnixMilliseconds, invocationStarted, reason,
                                        [&] { focusCharacter(reinterpret_cast<void*>(avatar), index); });
        }
        if (final.selected != slot) {
            reason = "character_identity_changed";
            return false;
        }
        return InvokeBeforeDeadline(request, UnixMilliseconds, invocationStarted, reason, [&] {
            reinterpret_cast<ButtonHandler>(kCharacterListButton)(reinterpret_cast<void*>(address), 1000);
        });
    }
    if (request.action == "check_name") {
        std::uint32_t address = 0;
        std::string name;
        if (!AddressArgument(request.arguments[0], address) || !TextArgument(request.arguments[1], name) || name.empty()
            || name.size() > 12) {
            reason = "invalid_arguments";
            return false;
        }
        for (const char character : name)
            if (character < 0x20 || character > 0x7E) {
                reason = "invalid_arguments";
                return false;
            }
        if (!RequireStep(state, kStepCreate) || !PageWindow(state, address, kNameVtable, 0x6C)
            || !ButtonSlot(address, kNameButton)) {
            reason = "name_page_not_active";
            return false;
        }
        std::uint32_t value = 0;
        assignString(&value, name.c_str(), -1);
        invocationStarted = true;
        checkName(reinterpret_cast<void*>(state.login), &value);
        releaseString(&value);
        return true;
    }
    if (request.action == "ui_button") {
        std::uint32_t address = 0;
        int control = 0;
        if (!AddressArgument(request.arguments[0], address) || !IntegerArgument(request.arguments[1], 2000, control)) {
            reason = "invalid_arguments";
            return false;
        }
        std::uint32_t table = 0;
        if (!ActiveWindow(address, table)) {
            reason = "window_not_active";
            return false;
        }
        const WindowSpec* spec = FindWindowSpec(table);
        if (spec == nullptr) {
            reason = "window_not_supported";
            return false;
        }
        if (!RequireStep(state, spec->step) || !WindowOwner(address, spec->ownerOffset, state.login)
            || !ButtonSlot(address, spec->button)) {
            reason = "window_state_mismatch";
            return false;
        }
        invocationStarted = true;
        reinterpret_cast<ButtonHandler>(spec->button)(reinterpret_cast<void*>(address), control);
        return true;
    }
    reason = "unsupported_action";
    return false;
}

} // namespace

void Tick(const std::string& directory, const std::string& instance, const std::string& run) {
    static RequestGuard guard;
    ProtocolRequest request;
    if (!ReadRequest(directory, request)) return;
    bool invocationStarted = false;
    bool invocationUnknown = false;
    auto result =
        DispatchCurrentOnce(guard, request, instance, run, GetCurrentProcessId(), UnixMilliseconds(),
                            [&](const ProtocolRequest& claimed, std::string& reason) {
                                try {
                                    return Dispatch(claimed, reason, invocationStarted);
                                } catch (const NativeObservation::ReadError&) {
                                    reason = invocationStarted ? "native_action_result_unknown" : "native_read_failed";
                                } catch (...) {
                                    reason =
                                        invocationStarted ? "native_action_result_unknown" : "native_action_failed";
                                }
                                invocationUnknown = invocationStarted;
                                return false;
                            });
    if (invocationUnknown) {
        result.dispatched = false;
        result.unknown = true;
    }
    WriteResult(directory, instance, run, request, result);
}

} // namespace LoginAction
} // namespace BeiDouBridge
