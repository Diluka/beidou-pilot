// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeKeyBindings.h"
#include "NativeTickInput.h"

#include <array>
#include <cassert>
#include <cstdlib>
#include <limits>
#include <vector>

namespace {
using BeiDouBridge::NativeActionState;
using MapleControl::ActionKind;
using MapleControl::ActionSlot;
using MapleControl::Fact;

constexpr std::uint32_t SkillId = 2001004;
constexpr std::uint64_t FirstDelay = 750, Interval = 112;
std::uint64_t sequence = 1, sceneGeneration = 4, characterUpdates = 0, inputEvents = 0;
std::uint32_t updatedCharacter = 42;

struct {
    std::uint32_t user = 42;
    bool loginStage = false;
} currentNative;

MapleControl::State previousState;
BeiDouBridge::NativeTickInput tickInput;
NativeActionState nativeAction{Fact::True, -1};
std::vector<std::uint64_t> calls;
std::uint64_t now = 0;
enum class Outcome { Rejected, Admitted, Unknown } outcome = Outcome::Rejected;

BeiDouBridge::NativeRepeatSettings CaptureNativeRepeat() {
    return {true, FirstDelay, Interval};
}

NativeActionState CaptureNativeAction(std::uint32_t) {
    return nativeAction;
}

bool InvokeNativeSkill(std::uint32_t skillId, int& result, std::string& error) {
    assert(skillId == SkillId);
    calls.push_back(now);
    if (outcome == Outcome::Unknown) {
        error = "character_changed";
        return false;
    }
    result = outcome == Outcome::Admitted ? 1 : 0;
    if (result) nativeAction = {Fact::False, 17};
    return true;
}

// These symbols belong to other action routes, which this nonzero-skill fixture must never enter.
struct InputSystem;
constexpr unsigned VK_LCONTROL = 162, VK_RCONTROL = 163, VK_CONTROL = 17;
constexpr unsigned VK_LSHIFT = 160, VK_RSHIFT = 161, VK_SHIFT = 16;
constexpr unsigned VK_LMENU = 164, VK_RMENU = 165, VK_MENU = 18;
std::array<unsigned int, 256> scanCodes{};

unsigned int inputModifiers(InputSystem*) {
    std::abort();
}

void dispatchInput(unsigned int, unsigned int, unsigned int) {
    std::abort();
}

bool SendOwnedKey(BeiDouBridge::NativeKeyInput&, unsigned int, bool, std::uint64_t, BeiDouBridge::NativeTickAction*,
                  std::uint64_t) {
    std::abort();
}

bool BindingKey(BeiDouBridge::NativeBindingType, std::uint32_t, unsigned int&, std::string&) {
    std::abort();
}

template <class T> bool ReadAt(std::uintptr_t, T&) {
    std::abort();
}

bool DeliverTickItem(BeiDouBridge::NativeTickAction&, std::uint64_t, std::uint64_t) {
    std::abort();
}

#include "deliver_tick_action.inc"

void Step(std::uint64_t at) {
    now = at;
    ++sequence;
    ++characterUpdates;
    tickInput.Observe(currentNative.user, updatedCharacter, characterUpdates, false);
    tickInput[ActionSlot::Attack].ObserveAction(nativeAction);
    assert(DeliverTickAction(ActionSlot::Attack, sequence, now));
}
}

int main() {
    previousState.character.id = 7;
    auto& attack = tickInput[ActionSlot::Attack];
    MapleControl::Action request;
    request.kind = ActionKind::Attack;
    request.skillId = SkillId;
    request.sessionId = "first";
    assert(attack.SetIntent(request, currentNative.user));

    Step(100);
    assert(attack.Result().skill.nativeResultKnown && attack.Result().reason == "native_skill_rejected");
    request.sessionId = "second";
    assert(!attack.SetIntent(request, currentNative.user));
    Step(849);
    assert(calls == std::vector<std::uint64_t>{100});
    assert(attack.Result().sessionId == "first");

    Step(850);
    assert((calls == std::vector<std::uint64_t>{100, 850}));
    assert(attack.Result().sessionId == "second" && attack.Result().reason == "native_skill_rejected");

    Step(961);
    assert(calls.size() == 2);
    outcome = Outcome::Admitted;
    Step(962);
    assert((calls == std::vector<std::uint64_t>{100, 850, 962}));
    assert(attack.Result().skill.dispatched && attack.Result().reason == "native_skill_admitted");
    assert(attack.Result().effect == "unknown");

    // An unknown retry must not inherit permission from the preceding known rejection.
    attack.ReleaseAction();
    nativeAction = {Fact::True, -1};
    outcome = Outcome::Rejected;
    assert(attack.SetIntent(request, currentNative.user));
    Step(2'000);
    assert(attack.Result().skill.nativeResultKnown);
    outcome = Outcome::Unknown;
    Step(2'750);
    assert(!attack.Result().skill.nativeResultKnown && !attack.Result().dispatched);
    assert(attack.Result().reason == "character_changed" && attack.Result().effect == "unknown");
    nativeAction = {Fact::False, 17};
    Step(3'000);
    nativeAction = {Fact::True, -1};
    Step(3'100);
    Step(10'000);
    assert((calls == std::vector<std::uint64_t>{100, 850, 962, 2'000, 2'750}));
}
