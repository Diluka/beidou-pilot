// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Offline contract for the native login/creation action wire format. The
// protocol arguments are Base64 on the wire; every action must decode before
// parsing, so a raw address/integer must never be accepted.
#include "LoginActionProtocol.h"

#include <cassert>
#include <cstdint>
#include <string>

namespace {

using BeiDouBridge::LoginAction::AddressArgument;
using BeiDouBridge::LoginAction::CharacterSelectionSnapshot;
using BeiDouBridge::LoginAction::CharacterSlotMatches;
using BeiDouBridge::LoginAction::DecodeBase64;
using BeiDouBridge::LoginAction::DispatchCurrentOnce;
using BeiDouBridge::LoginAction::DispatchOnce;
using BeiDouBridge::LoginAction::Expired;
using BeiDouBridge::LoginAction::IntegerArgument;
using BeiDouBridge::LoginAction::InvokeBeforeDeadline;
using BeiDouBridge::LoginAction::ParseAddress;
using BeiDouBridge::LoginAction::ParseInteger;
using BeiDouBridge::LoginAction::ParseRequestLine;
using BeiDouBridge::LoginAction::ProtocolRequest;
using BeiDouBridge::LoginAction::RequestGuard;
using BeiDouBridge::LoginAction::SameCharacterSelectionSnapshot;
using BeiDouBridge::LoginAction::TextArgument;

std::string Encode(const std::string& text) {
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string encoded;
    std::size_t index = 0;
    while (index + 2 < text.size()) {
        const std::uint32_t chunk = (static_cast<unsigned char>(text[index]) << 16)
                                    | (static_cast<unsigned char>(text[index + 1]) << 8)
                                    | static_cast<unsigned char>(text[index + 2]);
        encoded += alphabet[(chunk >> 18) & 0x3F];
        encoded += alphabet[(chunk >> 12) & 0x3F];
        encoded += alphabet[(chunk >> 6) & 0x3F];
        encoded += alphabet[chunk & 0x3F];
        index += 3;
    }
    if (index + 1 == text.size()) {
        const std::uint32_t chunk = static_cast<unsigned char>(text[index]) << 16;
        encoded += alphabet[(chunk >> 18) & 0x3F];
        encoded += alphabet[(chunk >> 12) & 0x3F];
        encoded += "==";
    } else if (index + 2 == text.size()) {
        const std::uint32_t chunk =
            (static_cast<unsigned char>(text[index]) << 16) | (static_cast<unsigned char>(text[index + 1]) << 8);
        encoded += alphabet[(chunk >> 18) & 0x3F];
        encoded += alphabet[(chunk >> 12) & 0x3F];
        encoded += alphabet[(chunk >> 6) & 0x3F];
        encoded += '=';
    }
    return encoded;
}

void DecodeBase64AcceptsPaddedAndPlainValues() {
    std::string output;
    assert(DecodeBase64("-", output) && output.empty());
    assert(DecodeBase64("c2FtcGxldXNlcg==", output) && output == "sampleuser");
    assert(DecodeBase64("MHgxYjI5MGFkYw==", output) && output == "0x1b290adc");
    assert(DecodeBase64("YWJj", output) && output == "abc");
    assert(DecodeBase64("c2FtcGxlcGFzcw==", output) && output == "samplepass");
}

void DecodeBase64RejectsMalformedValues() {
    std::string output;
    assert(!DecodeBase64("", output));
    assert(!DecodeBase64("abc", output));
    assert(!DecodeBase64("ab=c", output));
    assert(!DecodeBase64("=abc", output));
    assert(!DecodeBase64("a=bc", output));
    assert(!DecodeBase64("ab!d", output));
    assert(!DecodeBase64("ab==c===", output));
}

void AddressParsingRejectsRawAndEncodedFormsDifferently() {
    std::uint32_t address = 0;
    assert(ParseAddress("0x1b290adc", address) && address == 0x1b290adcU);
    assert(ParseAddress("0X00010000", address) && address == 0x00010000U);
    assert(!ParseAddress("0x1b290adc0", address));
    assert(!ParseAddress("0xffff", address));
    assert(!ParseAddress("1b290adc", address));
    assert(!ParseAddress("0x1b290adg", address));
    // Regression: the wire carries Base64, so a raw argument must not parse.
    assert(!ParseAddress("MHgxYjI5MGFkYw==", address));
    assert(AddressArgument(Encode("0x1b290adc"), address) && address == 0x1b290adcU);
    assert(!AddressArgument("0x1b290adc", address));
}

void IntegerParsingIsBounded() {
    int value = 0;
    assert(ParseInteger("0", 1, value) && value == 0);
    assert(ParseInteger("1019", 2000, value) && value == 1019);
    assert(!ParseInteger("2001", 2000, value));
    assert(!ParseInteger("-1", 2000, value));
    assert(!ParseInteger("", 2000, value));
    assert(!ParseInteger("1a", 2000, value));
    assert(IntegerArgument(Encode("1000"), 2000, value) && value == 1000);
    assert(!IntegerArgument("1000", 2000, value));
}

void TextArgumentDecodesCredentialsAndNames() {
    std::string text;
    assert(TextArgument("-", text) && text.empty());
    assert(TextArgument(Encode("sampleuser"), text) && text == "sampleuser");
    assert(TextArgument(Encode("samplepass"), text) && text == "samplepass");
    assert(TextArgument(Encode("NativeXY"), text) && text == "NativeXY");
    assert(!TextArgument("not-base64", text));
}

void RequestLineRequiresRunPidDeadlineAndThreeArguments() {
    ProtocolRequest request;
    assert(ParseRequestLine("2 test-instance-1 test-run-1 1234 "
                            "2a06d6274c314252b87a80dc50cd058a 2000000000000 submit_login MHgxYjI5MGFkYw== "
                            "c2FtcGxldXNlcg== c2FtcGxlcGFzcw==",
                            request));
    assert(request.instance == "test-instance-1");
    assert(request.run == "test-run-1");
    assert(request.pid == 1234);
    assert(request.requestId == "2a06d6274c314252b87a80dc50cd058a");
    assert(request.deadlineMs == 2000000000000ULL);
    assert(request.action == "submit_login");
    assert(request.arguments[0] == "MHgxYjI5MGFkYw==");
    assert(request.arguments[1] == "c2FtcGxldXNlcg==");
    assert(request.arguments[2] == "c2FtcGxlcGFzcw==");
    assert(!Expired(request, 1999999999999ULL));
    assert(Expired(request, 2000000000000ULL));

    assert(ParseRequestLine("2 i r 1 00000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== - -", request));
    assert(request.arguments[1] == "-");

    assert(!ParseRequestLine("1 i r 1 00000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== - -", request));
    assert(!ParseRequestLine("2 i r 0 00000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== - -", request));
    assert(!ParseRequestLine("2 i r 1 00000000000000000000000000000000 0 accept_terms MHgxYjI5MGFkYw== - -", request));
    assert(!ParseRequestLine("2 i r 1 A0000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== - -", request));
    assert(!ParseRequestLine("2 i r 1 00000000000000000000000000000000", request));
    assert(!ParseRequestLine("2 i r 1 00000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== -", request));
    assert(!ParseRequestLine("2 i r 1 00000000000000000000000000000000 1 accept_terms MHgxYjI5MGFkYw== - - extra",
                             request));
    assert(!ParseRequestLine("", request));
}

void CharacterSlotRequiresExactIndexAndUniqueCid() {
    const std::vector<std::uint32_t> characters{6, 7, 8};
    assert(CharacterSlotMatches(1, characters, 7));
    assert(!CharacterSlotMatches(0, characters, 7));
    assert(!CharacterSlotMatches(1, characters, 8));
    assert(!CharacterSlotMatches(3, characters, 7));
    assert(!CharacterSlotMatches(1, std::vector<std::uint32_t>{7, 7}, 7));
}

void CharacterSelectionRejectsEveryFinalObservationChange() {
    const CharacterSelectionSnapshot observed{0x1000, 2,          0,      0, 0x2000,   0x00AF6D90,
                                              0x1000, 0x00601667, 0x3000, 1, {6, 7, 8}};
    assert(SameCharacterSelectionSnapshot(observed, observed));
    const auto changed = [&](auto mutate) {
        auto final = observed;
        mutate(final);
        assert(!SameCharacterSelectionSnapshot(observed, final));
    };
    changed([](auto& value) { value.step = 1; });
    changed([](auto& value) { value.transition = 1; });
    changed([](auto& value) { value.pending = 1; });
    changed([](auto& value) { value.window = 0x2004; });
    changed([](auto& value) { value.windowVtable = 0x00AF6D94; });
    changed([](auto& value) { value.windowOwner = 0x1004; });
    changed([](auto& value) { value.buttonHandler = 0x00601668; });
    changed([](auto& value) { value.characterArray = 0x3004; });
    changed([](auto& value) { value.selected = 2; });
    changed([](auto& value) { value.characters[1] = 9; });
}

void CharacterDispatchRequiresStableSelectionBeforeDeadline() {
    ProtocolRequest request;
    request.instance = "instance";
    request.run = "run";
    request.pid = 123;
    request.requestId = "00000000000000000000000000000004";
    request.deadlineMs = 1000;
    request.arguments = {Encode("0x12340000"), Encode("1"), Encode("7")};

    enum class Page { Selected, Unselected, Replaced, Unreadable, Expired, WrongAvatar, LockedSlot, WrongEntry };
    const auto check = [&](const char* action, Page page, bool expectFocus, bool expectStart) {
        request.action = action;
        RequestGuard guard;
        bool invocationStarted = false;
        int observations = 0;
        CharacterSelectionSnapshot state;
        state.login = 0x10000;
        constexpr std::uint32_t kAvatarWindow = 0x00BEDA4C, kAvatarVtable = 0x00AF6F04, avatar = 0x20000;
        const auto Read32 = [&](std::uint32_t at, std::uint32_t& value) {
            if (at == kAvatarWindow)
                value = avatar;
            else if (at == avatar + 0x12C)
                value = page == Page::LockedSlot ? 1 : 3;
            else if (at == avatar + 0x74)
                value = page == Page::WrongEntry ? 0x30000 : 0x302AC;
            else
                return false;
            return true;
        };
        const auto UniqueActiveWindow = [&](std::uint32_t at, std::uint32_t table) {
            return at == avatar && table == kAvatarVtable;
        };
        const auto PageWindow = [&](const auto& login, std::uint32_t at, std::uint32_t table, std::uint32_t offset) {
            return login.login == 0x10000 && at == avatar && table == kAvatarVtable && offset == 0x6C
                   && page != Page::WrongAvatar;
        };
        int focuses = 0;
        const auto focusCharacter = [&](void* window, int index) {
            assert(reinterpret_cast<std::uintptr_t>(window) == avatar && index == 1);
            ++focuses;
        };
        static int calls;
        calls = 0;
        using ButtonHandler = void (*)(void*, int);
        const ButtonHandler kCharacterListButton = [](void* window, int button) {
            assert(reinterpret_cast<std::uintptr_t>(window) == 0x12340000 && button == 1000);
            ++calls;
        };
        const auto ObserveCharacterSelection = [&](std::uint32_t address, std::uint32_t index, std::uint32_t character,
                                                   CharacterSelectionSnapshot& sample, std::string& reason) {
            assert(address == 0x12340000 && index == 1 && character == 7);
            ++observations;
            if (observations == 2 && page == Page::Unreadable) {
                reason = "character_selection_unavailable";
                return false;
            }
            sample.window = address;
            sample.login = state.login;
            sample.selected = page == Page::Unselected ? UINT32_MAX : index;
            sample.characters = {6, 7, 8};
            sample.characterArray = observations == 2 && page == Page::Replaced ? 0x40000 : 0x30000;
            return true;
        };
        const auto UnixMilliseconds = [&] { return observations == 2 && page == Page::Expired ? 1000u : 999u; };
        const auto dispatch = [&](const ProtocolRequest& request, std::string& reason) {
#include "select_character.inc"
            return false;
        };
        const auto result = DispatchCurrentOnce(guard, request, "instance", "run", 123, 999, dispatch);
        assert(observations == 2);
        assert(result.dispatched == (expectFocus || expectStart));
        assert(invocationStarted == result.dispatched && calls == expectStart && focuses == expectFocus);
        if (page == Page::Expired) assert(result.reason == "login_action_expired");
        if (page == Page::Replaced) assert(result.reason == "character_identity_changed");
        if (page == Page::Unreadable) assert(result.reason == "character_selection_unavailable");
    };
    check("select_character", Page::Selected, false, true);
    check("select_character", Page::Unselected, false, false);
    check("focus_character", Page::Unselected, true, false);
    for (const auto page : {Page::Replaced, Page::Unreadable, Page::Expired}) {
        check("select_character", page, false, false);
        check("focus_character", page, false, false);
    }
    for (const auto page : {Page::WrongAvatar, Page::LockedSlot, Page::WrongEntry})
        check("focus_character", page, false, false);
}

void WrongRunPidAndExpiredRequestsNeverDispatch() {
    int calls = 0;
    const auto dispatch = [&](const ProtocolRequest&, std::string&) {
        ++calls;
        return true;
    };
    ProtocolRequest request;
    request.instance = "instance";
    request.run = "run";
    request.pid = 123;
    request.deadlineMs = 1000;

    request.requestId = "00000000000000000000000000000001";
    RequestGuard wrongRunGuard;
    const auto wrongRun = DispatchCurrentOnce(wrongRunGuard, request, "instance", "other", 123, 999, dispatch);
    assert(!wrongRun.dispatched && wrongRun.reason == "login_action_identity_changed");

    request.requestId = "00000000000000000000000000000002";
    RequestGuard wrongPidGuard;
    const auto wrongPid = DispatchCurrentOnce(wrongPidGuard, request, "instance", "run", 124, 999, dispatch);
    assert(!wrongPid.dispatched && wrongPid.reason == "login_action_identity_changed");

    request.requestId = "00000000000000000000000000000003";
    RequestGuard expiredGuard;
    const auto expired = DispatchCurrentOnce(expiredGuard, request, "instance", "run", 123, 1000, dispatch);
    assert(!expired.dispatched && expired.reason == "login_action_expired");
    assert(calls == 0);
}

void RequestGuardConsumesEachRequestAtMostOnce() {
    RequestGuard guard;
    ProtocolRequest request;
    request.requestId = "2a06d6274c314252b87a80dc50cd058a";
    int calls = 0;
    const auto first = DispatchOnce(guard, request, [&](const ProtocolRequest&, std::string& reason) {
        ++calls;
        reason = "sent";
        return true;
    });
    const auto duplicate = DispatchOnce(guard, request, [&](const ProtocolRequest&, std::string&) {
        ++calls;
        return true;
    });
    assert(first.dispatched && first.reason == "sent");
    assert(!duplicate.dispatched && duplicate.reason == "login_action_duplicate_or_full");
    assert(calls == 1);
}

}

int main() {
    DecodeBase64AcceptsPaddedAndPlainValues();
    DecodeBase64RejectsMalformedValues();
    AddressParsingRejectsRawAndEncodedFormsDifferently();
    IntegerParsingIsBounded();
    TextArgumentDecodesCredentialsAndNames();
    RequestLineRequiresRunPidDeadlineAndThreeArguments();
    CharacterSlotRequiresExactIndexAndUniqueCid();
    CharacterSelectionRejectsEveryFinalObservationChange();
    CharacterDispatchRequiresStableSelectionBeforeDeadline();
    WrongRunPidAndExpiredRequestsNeverDispatch();
    RequestGuardConsumesEachRequestAtMostOnce();
    return 0;
}
