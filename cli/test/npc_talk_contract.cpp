// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NpcTalkProtocol.h"
#include "Observation.h"
#include "Win32InputProtocol.h"

#include <cassert>
#include <cstdint>
#include <cstring>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>

namespace NpcContract {
using namespace BeiDouBridge::NpcTalk;

Request RequestLineBindsNativeIdentityAndTarget() {
    Request request;
    assert(Parse("1 instance run 364 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1000000002 1032001 -7 -77\n", request));
    assert(request.instance == "instance" && request.run == "run" && request.pid == 364);
    assert(request.deadlineMs == 2000 && request.scene == 17 && request.character == 7);
    assert(request.npcObject == 1000000002 && request.npcTemplate == 1032001);
    assert(request.npcX == -7 && request.npcY == -77);
    const std::string talk = " instance run 364 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1 2 3 4";
    Request invalid;
    assert(!Parse("1" + talk + " extra", invalid));
    assert(!Parse("99" + talk, invalid));
    using namespace BeiDouBridge;
    NativeShopLifecycle::Request shop;
    const std::string shopLine = " instance run 2a06d6274c314252b87a80dc50cd058a 17 7 0 1 2 0 0 0 0 2000";
    assert(NativeShopLifecycle::Parse("1" + shopLine, shop));
    assert(shop.scene == 17 && shop.character == 7 && shop.npcObject == 1 && shop.npcTemplate == 2);
    assert(!NativeShopLifecycle::Parse("1" + shopLine + " extra", shop));
    assert(!NativeShopLifecycle::Parse("99" + shopLine, shop));
    assert(!Parse("1 instance run 0 2a06d6274c314252b87a80dc50cd058a 2000 17 7 1 2 3 4", invalid));
    assert(!Parse("1 instance run 364 2A06D6274C314252B87A80DC50CD058A 2000 17 7 1 2 3 4", invalid));
    return request;
}

void RequestIsConsumedAtMostOnce() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    RequestGuard guard;
    int calls = 0;
    const auto first = DispatchOnce(guard, request, 1000, [&](const Request&) {
        ++calls;
        return Result{Status::Sent, "sent"};
    });
    const auto duplicate = DispatchOnce(guard, request, 1000, [&](const Request&) {
        ++calls;
        return Result{Status::Sent, "sent"};
    });
    assert(first.status == Status::Sent);
    assert(duplicate.status == Status::Rejected && duplicate.reason == "npc_talk_duplicate");
    assert(calls == 1);
}

void InvalidIdentityDoesNotConsumeAndExpiredEntriesArePruned() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    RequestGuard guard;
    int calls = 0;
    if (IdentityMatches(request, "instance", "run", 999))
        DispatchOnce(guard, request, 1000, [&](const Request&) {
            ++calls;
            return Result{Status::Sent, "sent"};
        });
    assert(calls == 0 && guard.seen.empty());

    for (std::uint32_t index = 0; index < 4096; ++index) {
        std::ostringstream id;
        id << std::hex << std::setfill('0') << std::setw(32) << index;
        request.requestId = id.str();
        request.deadlineMs = 2000;
        assert(guard.Consume(request, 1000) == ConsumeResult::Consumed);
    }
    request.requestId = "ffffffffffffffffffffffffffffffff";
    assert(guard.Consume(request, 1000) == ConsumeResult::Full);
    request.deadlineMs = 3000;
    assert(guard.Consume(request, 2000) == ConsumeResult::Consumed);
}

void FinalDeadlineBlocksInvocationAfterAdmission() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    request.deadlineMs = 1000;
    bool invocationStarted = false;
    int calls = 0;
    const auto result =
        InvokeBeforeDeadline(request, [] { return std::uint64_t{1000}; }, invocationStarted, [&] { ++calls; });
    assert(result.status == Status::Rejected && result.reason == "npc_talk_expired");
    assert(!invocationStarted && calls == 0);
}

void FinalFenceRejectsSceneUserNpcOrWindowChange() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    request.deadlineMs = 3000;
    AdmissionFence admitted{17, 9, {0, 10, 20}, {1, 2, {3, 4, 5}, 6, 7, {-7, -77}}};
    for (int changed = 0; changed < 4; ++changed) {
        auto final = admitted;
        if (changed == 0) ++final.scene;
        if (changed == 1) ++final.user;
        if (changed == 2) ++final.windows[1];
        if (changed == 3) ++final.npc.coordinates[0];
        bool invocationStarted = false;
        int calls = 0;
        const auto result = InvokeWithFinalFence(
            request, admitted, final, [] { return std::uint64_t{2000}; }, invocationStarted, [&] { ++calls; });
        assert(result.status == Status::Rejected && result.reason == "npc_talk_final_state_changed");
        assert(!invocationStarted && calls == 0);
    }
}

void SharedNpcIdentityAndInvokeOrderRemainExact() {
    NpcIdentity before{1, 2, {3, 4, 5}, 6, 7, {-7, -77}};
    auto after = before;
    assert(SameNpcIdentity(before, after));
    after.coordinates[0] = -6;
    assert(!SameNpcIdentity(before, after));

    std::vector<std::string> events;

    struct Reference {
        int value;
    };

    InvokeNpcTalk(
        9, Reference{10},
        [&](Reference* reference) {
            events.push_back("add-ref");
            ++reference->value;
        },
        [&](int user, Reference reference) {
            events.push_back("talk");
            assert(user == 9 && reference.value == 11);
        });
    assert(events == std::vector<std::string>({"add-ref", "talk"}));
}

void UnknownResultIsDistinctFromRejected() {
    auto request = RequestLineBindsNativeIdentityAndTarget();
    const auto encoded = EncodeResult(request, {Status::Unknown, "npc_talk_result_unknown"});
    assert(encoded.find("\"status\":\"unknown\"") != std::string::npos);
    assert(encoded.find("\"pid\":364") != std::string::npos);
    assert(encoded.find("\"npc_object_id\":1000000002") != std::string::npos);
}
} // namespace NpcContract

namespace ModalInput {
using MapleControl::Value;
using HWND = const char*;
using HANDLE = int;
using DWORD = std::uint32_t;

enum {
    GENERIC_READ,
    DELETE,
    FILE_SHARE_READ,
    OPEN_EXISTING,
    FILE_FLAG_DELETE_ON_CLOSE,
    INVALID_HANDLE_VALUE,
    ERROR_SHARING_VIOLATION,
    ERROR_ACCESS_DENIED
};

std::string directory, line, instanceId = "instance", runId = "run";
std::uint64_t nowMs = 0, sceneGeneration = 17;

DWORD GetCurrentProcessId() {
    return 364;
}

DWORD GetLastError() {
    return 0;
}

std::uint64_t GetTickCount64() {
    return nowMs;
}

std::uint64_t UnixMilliseconds() {
    return nowMs;
}

HANDLE CreateFileA(const char*, int, int, void*, int, int, void*) {
    return line.empty() ? INVALID_HANDLE_VALUE : 1;
}

bool ReadFile(HANDLE, char* bytes, int, DWORD* size, void*) {
    *size = line.size();
    std::memcpy(bytes, line.data(), line.size());
    return true;
}

void CloseHandle(HANDLE) {
    line.clear();
}

struct NativeNpcTalkAdmission {
    BeiDouBridge::NpcTalk::Request request;
    BeiDouBridge::NpcTalk::AdmissionFence fence;
};

struct NativeContext {
    bool loginStage = false;
    unsigned user = 1;
} currentNative;

struct State {
    bool ready = true, characterKnown = true;
    MapleControl::Fact dead = MapleControl::Fact::False;

    struct {
        unsigned id = 7;
    } character;
} previousState;

State CaptureState(NativeContext& native) {
    native = currentNative;
    return previousState;
}

struct {
    bool busy = false;

    bool Controlling() const { return busy; }

    bool Released() const { return !busy; }

    bool Held(unsigned) const { return false; }

    bool Owned(unsigned) const { return false; }
} tickRuntime, tickAdapter, nativeKeys;

bool NativeShopLifecycleInputIdle(const State&) {
    return !tickRuntime.Controlling() && tickAdapter.Released();
}

namespace NativeObservation {
MapleControl::Observation observation;

MapleControl::Observation Collect(const std::string& domain) {
    assert(domain == "dialog");
    return observation;
}

bool CashShopWindowPresent() {
    return true;
}
}

std::array<unsigned, 256> scanCodes{};

void dispatchInput(unsigned, unsigned, unsigned) {
    assert(false);
}

HWND original = "game", current = original;

HWND FindClientGameWindow() {
    return current;
}

std::vector<int> steps;

bool PostScriptCenterClick(int, int, int step, HWND window) {
    assert(window == original);
    steps.push_back(step);
    return true;
}

BeiDouBridge::Win32Input::Result result;

void WriteWin32InputResult(const BeiDouBridge::Win32Input::Request&, const BeiDouBridge::Win32Input::Result& reply) {
    result = reply;
}

#include "modal_input.inc"

void CheckFocusedDialog() {
    using BeiDouBridge::Win32Input::Status;
    NativeNpcTalkAdmission modal;
    modal.request = NpcContract::RequestLineBindsNativeIdentityAndTarget();
    modal.fence.user = currentNative.user;
    const auto choice =
        Value::Object({{"link_id", 3},
                       {"click_validation", "verified-observed-case"},
                       {"game_rect", Value::Object({{"left", 100}, {"top", 110}, {"right", 140}, {"bottom", 130}})}});
    const auto button =
        Value::Object({{"control_id", 8193}, {"game_x", 200}, {"game_y", 220}, {"width", 20}, {"height", 24}});
    auto& dialog = NativeObservation::observation.data;
    dialog = Value::Object({{"dialog_open", true},
                            {"focused_talk_dialog_open", true},
                            {"registered_talk_count", 0},
                            {"dialog_address", "0xa"},
                            {"focused_window", Value::Object({{"address", "0xa"}})},
                            {"npc_id", modal.request.npcTemplate},
                            {"choices", Value::Array({choice})},
                            {"buttons", Value::Array({button})}});
    auto submit = [&](char id, std::string version = "1", std::string target = "120 120") {
        line = version + " instance run 364 " + std::string(32, id) + " 2000 17 7 " + target;
        result = {};
        assert(TickWin32Input(&modal) && line.empty());
        return result.reason;
    };
    assert(submit('1', "2", "13 1") == "win32_input_state_changed");
    assert(submit('2', "1", "10 10") == "win32_input_window_unavailable");
    dialog["focused_talk_dialog_open"] = false;
    assert(submit('3') == "win32_input_window_unavailable");
    dialog["focused_talk_dialog_open"] = true;
    dialog["npc_id"] = 42;
    assert(submit('4') == "win32_input_window_unavailable");
    dialog["npc_id"] = modal.request.npcTemplate;
    previousState.ready = false;
    assert(submit('5') == "win32_input_state_changed");
    previousState.ready = true;
    tickRuntime.busy = true;
    assert(submit('6') == "win32_input_state_changed");
    tickRuntime.busy = false;
    assert(steps.empty() && submit('7').empty());
    assert(TickWin32Input(&modal));
    nowMs += 50;
    dialog["focused_window"]["address"] = "0xb";
    assert(TickWin32Input(&modal) && result.status == Status::Rejected && steps == std::vector<int>{0});
    dialog["focused_window"]["address"] = "0xa";
    steps.clear();
    assert(submit('8').empty());
    assert(TickWin32Input(&modal));
    nowMs += 50;
    assert(TickWin32Input(&modal));
    nowMs += 50;
    assert(TickWin32Input(&modal) && result.status == Status::Sent && steps == std::vector<int>({0, 1, 2}));
    assert(submit('8') == "win32_input_duplicate");
    steps.clear();
    assert(submit('9', "1", "210 230").empty());
    assert(TickWin32Input(&modal));
    nowMs += 50;
    assert(TickWin32Input(&modal));
    nowMs = 2000;
    current = "other";
    dialog = {};
    assert(TickWin32Input() && result.status == Status::Unknown && steps == std::vector<int>({0, 1, 2}));
    assert(!TickWin32Input());
}
} // namespace ModalInput

int main() {
    using namespace NpcContract;
    ModalInput::CheckFocusedDialog();
    RequestIsConsumedAtMostOnce();
    InvalidIdentityDoesNotConsumeAndExpiredEntriesArePruned();
    FinalDeadlineBlocksInvocationAfterAdmission();
    FinalFenceRejectsSceneUserNpcOrWindowChange();
    SharedNpcIdentityAndInvokeOrderRemainExact();
    UnknownResultIsDistinctFromRejected();
    return 0;
}
