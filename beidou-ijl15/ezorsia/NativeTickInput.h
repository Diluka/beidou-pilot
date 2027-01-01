// SPDX-License-Identifier: AGPL-3.0-or-later
#pragma once

#include "NativeActionState.h"
#include "NativeKeyInput.h"
#include "NativeItemUse.h"
#include "NativeSkillUse.h"

#include <utility>

namespace BeiDouBridge {

// A client has one guard for every invocation of the original use-item entry.
// Commit only after validating the request, immediately before native entry.
class NativeItemThrottle {
public:
    bool Allowed(std::uint64_t now) const { return !dispatched || now - lastDispatch >= 100; }

    void Commit(std::uint64_t now) {
        lastDispatch = now;
        dispatched = true;
    }

private:
    std::uint64_t lastDispatch = 0;
    bool dispatched = false;
};

// Tick-only current action ownership. The latest held intent is not an animation
// queue. A native action already started is stored independently until the real
// Avatar one-time action becomes idle (or its character leaves).
struct NativeTickAction {
    NativeKeyInput action;
    NativeItemUse item;
    NativeSkillUse skill;
    MapleControl::ActionResult result;
    bool itemResult = false;

    static bool SameIntent(const MapleControl::Action& left, const MapleControl::Action& right) {
        return left.kind == right.kind && left.skillId == right.skillId && left.itemId == right.itemId
               && left.equipmentReference == right.equipmentReference
               && left.equipmentDestination == right.equipmentDestination && left.potionMp == right.potionMp
               && left.previousPotion == right.previousPotion && left.dropReference == right.dropReference
               && left.dropCount == right.dropCount && left.npcId == right.npcId && left.npcReply == right.npcReply
               && left.npcClosePage == right.npcClosePage
               && (left.kind != MapleControl::ActionKind::ShopTrade || left.shop == right.shop);
    }

    static const char* ReturnScrollBlockReason(const MapleControl::State& state, bool movementActive) {
        if (!state.ready || !state.characterKnown || !state.character.known[6] || state.character.values[6] <= 0)
            return "state_unavailable_or_dead";
        if (!state.mapKnown || state.mapId != 100030000) return "unsupported: verified return scroll source required";
        if (state.onGround != MapleControl::Fact::True) return "return_scroll_not_grounded";
        if (state.actionIdle != MapleControl::Fact::True || state.attacking == MapleControl::Fact::True)
            return "return_scroll_not_idle";
        if (movementActive) return "return_scroll_movement_active";
        return nullptr;
    }

    const MapleControl::Action& Intent() const { return intent; }

    std::uint64_t IntentRevision() const { return intentRevision; }

    bool HasIntent() const { return intent.kind != MapleControl::ActionKind::Stop; }

    bool DispatchPending() const { return dispatchPending; }

    bool Dispatched() const { return dispatched; }

    const MapleControl::Action* ActiveAction() const { return nativeActionActive ? &nativeAction : nullptr; }

    template <class Invoke>
    NativeItemUse::Consumption ConsumeItem(NativeItemThrottle& throttle, std::uint32_t character, std::uint64_t scene,
                                           std::uint32_t context, std::uint64_t now, const Invoke& invoke) {
        if (!throttle.Allowed(now)) return NativeItemUse::Consumption::None;
        return item.Consume(character, scene, context, [&](const NativeItemUse::Item& consumed) {
            throttle.Commit(now);
            invoke(consumed);
        });
    }

    // Call only after admission validation. Same-value writes preserve both the
    // native keydown and all repeat/consumption clocks.
    static bool OneShot(MapleControl::ActionKind kind) {
        using MapleControl::ActionKind;
        return kind == ActionKind::Revive || kind == ActionKind::AutoAp || kind == ActionKind::SkillUp
               || kind == ActionKind::Equip || kind == ActionKind::ReturnScroll || kind == ActionKind::SetPetPotion
               || kind == ActionKind::ShopTrade || kind == ActionKind::DropItem || kind == ActionKind::NpcTalk
               || kind == ActionKind::NpcReply;
    }

    bool SetIntent(const MapleControl::Action& request, std::uint32_t user) {
        const bool oneShotBoundary =
            OneShot(request.kind) || (OneShot(intent.kind) && request.kind == MapleControl::ActionKind::Stop);
        if (SameIntent(intent, request)) {
            // One-shot actions never transfer ownership across sessions.
            if (OneShot(request.kind) && intent.sessionId != request.sessionId) return false;
            // Transfer the held intent without relabeling an earlier native
            // dispatch, replaying a keydown, or restarting any clock.
            intent.sessionId = request.sessionId;
            if (HasIntent() && !dispatched) result.sessionId = request.sessionId;
            return false;
        }
        const bool clearing = request.kind == MapleControl::ActionKind::Stop;
        auto feedbackOwner = clearing ? intent.sessionId : request.sessionId;
        skill.Cancel("native_skill_replaced");
        item.Reset();
        if (!action.Released()) action.Release(!oneShotBoundary);
        intent = request;
        ++intentRevision;
        dispatchPending = HasIntent();
        dispatched = false;
        repeatOnIdle = true;
        retryUnstartedAttack = false;
        repeated = false;
        itemResult =
            request.kind == MapleControl::ActionKind::UseItem || request.kind == MapleControl::ActionKind::ReturnScroll;
        result = {};
        // A withdrawal acknowledges the retired intent without claiming a dispatch.
        result.sessionId = std::move(feedbackOwner);
        result.reason = clearing ? "native_input_cleared" : "native_input_held";
        if (oneShotBoundary) {
            actionUser = user;
            actionPending = false;
            actionReady = false;
        } else {
            ActionChanged(user);
        }
        return true;
    }

    void ObserveAction(const NativeActionState& state, bool characterExited = false) {
        if (characterExited) {
            nativeActionActive = false;
            observedAction = {};
            return;
        }
        // Only an observed busy -> idle boundary can repeat an attack/skill.
        // A successful skill with no one-time action is conservatively one use
        // per hold. Unknown reads never manufacture an idle boundary.
        if (state.idle == MapleControl::Fact::True) {
            nativeActionActive = false;
            if (observedAction.idle == MapleControl::Fact::False && dispatched && repeatOnIdle
                && intent.kind == MapleControl::ActionKind::Attack)
                dispatchPending = true;
        }
        observedAction = state;
    }

    void RepeatDue(std::uint64_t now, const NativeRepeatSettings& settings, bool itemAllowed) {
        if (!dispatched || dispatchPending) return;
        if (intent.kind == MapleControl::ActionKind::UseItem) {
            // Food is a single serving, including while Lua awaits the two game effects.
            if (itemAllowed && !NativeItemUse::IsPetFood(intent.itemId)) dispatchPending = true;
        } else if (settings.known
                   && (intent.kind == MapleControl::ActionKind::Pickup
                       || (intent.kind == MapleControl::ActionKind::Attack && retryUnstartedAttack
                           && observedAction.idle == MapleControl::Fact::True))) {
            // Narrow CInputSystem::GenerateRepeatEvent 0x59B2D2 port: initial
            // delay, then interval; at most one current event, no catch-up.
            // An attack that never started can recover without another Lua
            // write, but only when a fresh native observation really is idle.
            const auto delay = repeated ? settings.intervalMs : settings.firstDelayMs;
            if (now - lastDispatch >= delay) {
                dispatchPending = true;
                repeated = true;
            }
        }
    }

    // Consume before entering a reentrant native call. A replacement/cancel
    // invalidates this revision; it must not revive or relabel the old request.
    MapleControl::Action TakeDispatch(std::uint64_t now) {
        dispatchPending = false;
        if (dispatched) repeated = true;
        dispatched = true;
        lastDispatch = now;
        result.sessionId = intent.sessionId;
        if (intent.kind == MapleControl::ActionKind::Attack && intent.skillId != 0) {
            // Reentry may invalidate the receipt. Until NativeStarted can verify
            // it, neither an idle edge nor the repeat timer may replay the call.
            repeatOnIdle = false;
            retryUnstartedAttack = false;
        }
        return intent;
    }

    // A modal gate can advance the frame without retiring the consumed drop or equip. Only before
    // MoveInventoryItem may we tell that same owner the request definitely did not run.
    bool CheckInventoryGate(std::uint64_t revision, bool sameFrame) {
        using MapleControl::ActionKind;
        if (revision != intentRevision || (intent.kind != ActionKind::DropItem && intent.kind != ActionKind::Equip)
            || !dispatched || result.dispatched || result.effect != "unknown")
            return false;
        if (!sameFrame) {
            result.reason = intent.kind == ActionKind::Equip ? "equip_gate_interrupted" : "drop_gate_interrupted";
            result.effect = "rejected";
        }
        return sameFrame;
    }

    void NativeStarted(const MapleControl::Action& request, std::uint64_t revision, const NativeActionState& before,
                       const NativeActionState& after, bool admitted, bool nativeResultKnown = true) {
        if (revision != intentRevision) return;
        const bool started = admitted && before.idle != MapleControl::Fact::Unknown
                             && after.idle == MapleControl::Fact::False
                             && (before.idle == MapleControl::Fact::True || before.index != after.index);
        if (started && request.kind == MapleControl::ActionKind::Attack) {
            nativeAction = request;
            nativeActionActive = true;
        }
        // Native success alone does not prove B replaced the still-visible A.
        // A successful no-new-lock skill is one use per hold, including when an
        // older A remains busy. Unknown attribution also stays conservative.
        if (request.skillId != 0) repeatOnIdle = started || (nativeResultKnown && !admitted);
        if (request.kind == MapleControl::ActionKind::Attack)
            retryUnstartedAttack = !started && (request.skillId == 0 || (nativeResultKnown && !admitted));
        ObserveAction(after);
    }

    bool ActionIntentSettled() const {
        return !(OneShot(intent.kind) ? dispatchPending : actionPending) && !action.TransitionsPending()
               && (HasIntent() || action.Released()) && !skill.Pending() && !item.Pending();
    }

    void ActionFlushed(std::uint32_t updatedCharacter, std::uint64_t characterUpdates, bool oldCharacterExited) {
        if (!actionPending || action.TransitionsPending() || dispatchPending || skill.Pending() || item.Pending())
            return;
        if (!actionReady) {
            actionAtUpdate = characterUpdates;
            actionReady = true;
        }
        if (oldCharacterExited || (updatedCharacter == actionUser && characterUpdates > actionAtUpdate))
            actionPending = false;
    }

    void ReleaseAction() {
        MapleControl::Action clear;
        if (!SetIntent(clear, actionUser)) {
            skill.Cancel("native_skill_cancelled");
            item.Cancel();
            if (action.Active()) action.Release();
        }
    }

    void Observe(std::uint32_t user, std::uint32_t updatedCharacter, std::uint64_t characterUpdates,
                 bool oldCharacterExited) {
        action.ConfirmRelease(updatedCharacter, characterUpdates,
                              oldCharacterExited || user != action.ReleaseCharacter());
        ActionFlushed(updatedCharacter, characterUpdates, oldCharacterExited || user != actionUser);
    }

    // A started animation does not keep an input-release fence open.
    bool Released() const { return !HasIntent() && ActionIntentSettled(); }

    bool ReleasePending() const { return !HasIntent() && !ActionIntentSettled(); }

    MapleControl::ActionResult Result() const {
        auto value = result;
        const bool skillIntent = intent.kind == MapleControl::ActionKind::Attack && intent.skillId != 0;
        if (!HasIntent())
            value.dispatched = false;
        else if (itemResult)
            value.dispatched = item.Dispatched();
        else if (intent.kind == MapleControl::ActionKind::ShopTrade || intent.kind == MapleControl::ActionKind::DropItem
                 || intent.kind == MapleControl::ActionKind::Equip || intent.kind == MapleControl::ActionKind::NpcTalk
                 || intent.kind == MapleControl::ActionKind::NpcReply)
            // Consuming an intent prevents replay. Failed slot checks never dispatched a request.
            value.dispatched = dispatched && result.dispatched;
        else if (OneShot(intent.kind))
            value.dispatched = dispatched;
        else if (skillIntent)
            value.dispatched = value.skillRequested && value.skill.nativeResultKnown;
        else
            value.dispatched = action.Dispatched();
        value.controlReleased = Released();
        return value;
    }

private:
    void ActionChanged(std::uint32_t user) {
        actionUser = user;
        actionPending = true;
        actionReady = false;
    }

    MapleControl::Action intent;
    MapleControl::Action nativeAction;
    NativeActionState observedAction;
    std::uint64_t intentRevision = 0;
    std::uint64_t lastDispatch = 0;
    bool dispatchPending = false;
    bool dispatched = false;
    bool repeatOnIdle = true;
    bool retryUnstartedAttack = false;
    bool repeated = false;
    bool nativeActionActive = false;
    bool actionPending = false;
    bool actionReady = false;
    std::uint32_t actionUser = 0;
    std::uint64_t actionAtUpdate = 0;
};

// The client owns one directional producer and one item throttle. The attack
// pivot retains native action tracking; the other lanes only own their intents.
struct NativeTickInput : NativeTickAction {
    NativeKeyInput movement;
    NativeItemThrottle itemThrottle;

    NativeTickAction& operator[](MapleControl::ActionSlot slot) {
        const auto index = static_cast<std::size_t>(slot);
        return index == 0 ? static_cast<NativeTickAction&>(*this) : otherSlots[index - 1];
    }

    const NativeTickAction& operator[](MapleControl::ActionSlot slot) const {
        const auto index = static_cast<std::size_t>(slot);
        return index == 0 ? static_cast<const NativeTickAction&>(*this) : otherSlots[index - 1];
    }

    bool ContinuousActive() const {
        if (movement.Active() || HasIntent()) return true;
        for (const auto& slot : otherSlots)
            if (&slot != &(*this)[MapleControl::ActionSlot::Transaction] && slot.HasIntent()) return true;
        return false;
    }

    bool DirectionReleased() const { return movement.Released() && HeldKeysSettled(); }

    bool ContinuousReleased() const {
        if (!DirectionReleased() || !Released()) return false;
        for (const auto& slot : otherSlots)
            if (&slot != &(*this)[MapleControl::ActionSlot::Transaction] && !slot.Released()) return false;
        return true;
    }

    bool AllReleased() const {
        return ContinuousReleased() && (*this)[MapleControl::ActionSlot::Transaction].Released();
    }

    bool AnyIntent() const { return ContinuousActive() || (*this)[MapleControl::ActionSlot::Transaction].HasIntent(); }

    bool AnyReleasePending() const {
        if (ReleasePending() || movement.ReleasePending()) return true;
        for (const auto& slot : otherSlots)
            if (slot.ReleasePending()) return true;
        return false;
    }

    void ReleaseAll(std::uint32_t user) {
        Release(user);
        for (auto& slot : otherSlots) slot.ReleaseAction();
    }

    bool ItemDispatchAllowed(std::uint64_t now) const { return itemThrottle.Allowed(now); }

    template <class Invoke>
    NativeItemUse::Consumption ConsumeItem(std::uint32_t character, std::uint64_t scene, std::uint32_t context,
                                           std::uint64_t now, const Invoke& invoke) {
        return NativeTickAction::ConsumeItem(itemThrottle, character, scene, context, now, invoke);
    }

    void RepeatDue(std::uint64_t now, const NativeRepeatSettings& settings) {
        NativeTickAction::RepeatDue(now, settings, itemThrottle.Allowed(now));
    }

    void MovementChanged(std::uint32_t user) {
        movementUser = user;
        movementPending = true;
        movementReady = false;
        movementNeedsUpdate = movement.Active() || Any(movement.Owned());
    }

    bool HeldKeysSettled() const { return !movementPending && !movement.TransitionsPending(); }

    bool ReturnScrollInputReleased() const {
        return movement.Released() && !movement.TransitionsPending() && action.Released()
               && !action.TransitionsPending();
    }

    void MovementFlushed(std::uint32_t updatedCharacter, std::uint64_t characterUpdates, bool oldCharacterExited) {
        if (!movementPending || movement.TransitionsPending()) return;
        if (!movementReady) {
            movementAtUpdate = characterUpdates;
            movementReady = true;
        }
        if (!movementNeedsUpdate || oldCharacterExited
            || (updatedCharacter == movementUser && characterUpdates > movementAtUpdate))
            movementPending = false;
    }

    void Release(std::uint32_t user) {
        releaseNeedsUpdate = Any(movement.Owned()) || Any(action.Owned());
        ReleaseAction();
        releaseUser = user;
        releasePending = true;
        releaseReady = false;
        movement.Release();
        MovementChanged(user);
    }

    void Observe(std::uint32_t user, std::uint32_t updatedCharacter, std::uint64_t characterUpdates,
                 bool oldCharacterExited) {
        movement.ConfirmRelease(updatedCharacter, characterUpdates,
                                oldCharacterExited || user != movement.ReleaseCharacter());
        NativeTickAction::Observe(user, updatedCharacter, characterUpdates, oldCharacterExited);
        for (auto& slot : otherSlots) slot.Observe(user, updatedCharacter, characterUpdates, oldCharacterExited);
        MovementFlushed(updatedCharacter, characterUpdates, oldCharacterExited || user != movementUser);
        oldCharacterExited = oldCharacterExited || user != releaseUser;
        if (!releasePending || movement.TransitionsPending() || action.TransitionsPending()) return;
        if (!releaseReady) {
            releaseAtUpdate = characterUpdates;
            releaseReady = true;
        }
        if ((!releaseNeedsUpdate || oldCharacterExited
             || (user == releaseUser && updatedCharacter == releaseUser && characterUpdates > releaseAtUpdate))
            && action.Released() && ActionIntentSettled())
            releasePending = false;
    }

    // Held movement is a different producer. A started animation does not hold
    // this release fence: only actual input/pending native consumption does.
    bool Released() const { return NativeTickAction::Released() && !releasePending; }

    // Pending skill/item delivery is not itself cancellation. Only an explicit
    // clear/release may suppress the runtime's release request.
    bool ReleasePending() const { return releasePending || NativeTickAction::ReleasePending(); }

private:
    static bool Any(const NativeKeyInput::Mask& mask) {
        return std::any_of(mask.begin(), mask.end(), [](bool held) { return held; });
    }

    static_assert(static_cast<std::size_t>(MapleControl::ActionSlot::Attack) == 0, "Attack is the first lane");
    std::array<NativeTickAction, static_cast<std::size_t>(MapleControl::ActionSlot::Count) - 1> otherSlots;
    bool movementPending = false;
    bool movementReady = false;
    bool movementNeedsUpdate = false;
    std::uint32_t movementUser = 0;
    std::uint64_t movementAtUpdate = 0;
    bool releasePending = false;
    bool releaseReady = false;
    bool releaseNeedsUpdate = false;
    std::uint32_t releaseUser = 0;
    std::uint64_t releaseAtUpdate = 0;
};
}
