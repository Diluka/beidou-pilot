// SPDX-License-Identifier: AGPL-3.0-or-later
#include "NativeKeyUnion.h"
#include "NativeTickInput.h"
#include "TickRuntime.h"

#include <cstdlib>
#include <functional>
#include <iostream>
#include <string>
#include <utility>
#include <vector>

namespace {
using BeiDouBridge::NativeKeyInput;
using BeiDouBridge::NativeKeyUnion;
using BeiDouBridge::NativeTickAction;
using BeiDouBridge::NativeTickInput;
using MapleControl::ActionKind;
using MapleControl::ActionSlot;
constexpr unsigned Left = 37, Up = 38, Right = 39, Down = 40, Attack = 17, Jump = 18, Pickup = 90;
constexpr std::uint32_t User = 7;

void Check(bool condition, const char* message) {
    if (!condition) {
        std::cerr << message << '\n';
        std::exit(1);
    }
}

NativeKeyInput::Mask Keys(std::initializer_list<unsigned> keys) {
    NativeKeyInput::Mask mask{};
    for (auto key : keys) mask[key] = true;
    return mask;
}

struct Boundary {
    NativeKeyInput peer;
    NativeTickInput tick;
    NativeKeyUnion keys{&peer, &tick.movement, &tick[ActionSlot::Attack].action, &tick[ActionSlot::Jump].action,
                        &tick[ActionSlot::Pickup].action};
    std::uint64_t updates = 0;
    std::vector<std::pair<unsigned, bool>> events;
    std::function<bool(unsigned, bool)> onSend;

    NativeKeyInput::FlushResult Flush(NativeKeyInput& input) {
        return input.Flush(
            [&](unsigned key, bool down, std::uint64_t epoch) {
                return keys.Deliver(input, key, down, epoch, [&](unsigned physicalKey, bool physicalDown) {
                    events.emplace_back(physicalKey, physicalDown);
                    return !onSend || onSend(physicalKey, physicalDown);
                });
            },
            [&] { return updates; });
    }

    void Movement(std::initializer_list<unsigned> held) {
        tick.movement.Request(Keys(held), 0, User, 0);
        tick.MovementChanged(User);
    }

    void FlushTick() {
        Flush(tick.movement);
        tick.MovementFlushed(User, updates, false);
        for (const auto slot : {ActionSlot::Attack, ActionSlot::Jump, ActionSlot::Pickup}) {
            auto& lane = tick[slot];
            Flush(lane.action);
            if (lane.DispatchPending() && lane.action.Dispatched()) lane.TakeDispatch(updates);
            lane.ActionFlushed(User, updates, false);
        }
    }

    void Update(bool characterStep = true, bool dead = false) {
        if (characterStep) ++updates;
        peer.ConfirmRelease(User, updates, false);
        tick.Observe(User, User, updates, dead);
    }
};

void SingleProducer() {
    Boundary native;
    native.peer.Request(Keys({Left}), 60, User, 0);
    native.Flush(native.peer);
    Check(native.peer.Dispatched() && native.keys.Held(Left), "peer keydown not dispatched");
    native.peer.Request(Keys({Left}), 60, User, 1);
    native.Flush(native.peer);
    Check(native.events.size() == 1, "unchanged peer target flickered");
    native.peer.Release();
    native.Flush(native.peer);
    Check(native.events == std::vector<std::pair<unsigned, bool>>{{Left, true}, {Left, false}},
          "peer key event sequence changed");
    native.Update(false);
    Check(!native.peer.Released(), "render frame incorrectly acknowledged peer key release");
    native.Update();
    Check(native.peer.Released(), "actual character step did not acknowledge peer release");
}

void IndependentProducers() {
    for (bool releasePeerFirst : {false, true}) {
        Boundary native;
        native.peer.Request(Keys({Left, Attack}), 60, User, 0);
        native.Flush(native.peer);
        native.Movement({Left});
        native.tick[ActionSlot::Attack].action.Request(Keys({Attack}), 60, User, 0);
        native.FlushTick();
        Check(native.events.size() == 2, "shared key produced duplicate physical keydown");
        if (releasePeerFirst) {
            native.peer.Release();
            native.Flush(native.peer);
        } else {
            native.tick.ReleaseAll(User);
            native.FlushTick();
        }
        Check(native.keys.Held(Left) && native.keys.Held(Attack), "one producer released another producer's key");
        Check(native.events.size() == 2, "logical release emitted physical keyup while another engine held it");
        native.Update(false);
        Check(releasePeerFirst ? !native.peer.Released() : !native.tick.AllReleased(),
              "logical release skipped native consumption acknowledgement");
        native.Update();
        if (releasePeerFirst)
            Check(native.peer.Released() && native.tick.movement.Held()[Left],
                  "peer cancellation disturbed tick input");
        else {
            native.Update(); // full tick Release also fences the replacement-safe movement producer
            Check(native.tick.AllReleased() && native.peer.Held()[Left], "tick cancellation disturbed peer input");
        }
        if (releasePeerFirst) {
            native.tick.ReleaseAll(User);
            native.FlushTick();
        } else {
            native.peer.Release();
            native.Flush(native.peer);
        }
        Check(!native.keys.Held(Left) && !native.keys.Held(Attack), "last producer did not release all native keys");
        Check(native.events.size() == 4, "final producer failed to emit exactly one physical keyup per key");
    }
}

void ReentrantDown() {
    Boundary native;
    bool reentered = false;
    native.onSend = [&](unsigned key, bool down) {
        if (!reentered && key == Left && down) {
            reentered = true;
            native.Movement({Left});
            native.FlushTick();
            native.peer.Release();
            native.Flush(native.peer);
        }
        return true;
    };
    native.peer.Request(Keys({Left, Right}), 60, User, 0);
    native.Flush(native.peer);
    Check(reentered && native.events == std::vector<std::pair<unsigned, bool>>{{Left, true}},
          "reentrant keydown resumed stale keys or released the new owner");
    native.Update();
    Check(native.peer.Released() && native.tick.movement.Held()[Left], "reentrant logical release was not isolated");
}

void ReentrantUpAndFailure() {
    Boundary native;
    native.peer.Request(Keys({Left}), 60, User, 0);
    native.Flush(native.peer);
    bool reentered = false;
    native.onSend = [&](unsigned key, bool down) {
        if (!reentered && key == Left && !down) {
            reentered = true;
            native.Movement({Left});
            native.FlushTick();
            // The failed old callback must not roll back the newer native down.
            return false;
        }
        return true;
    };
    native.peer.Release();
    Check(native.Flush(native.peer).failed, "failed native keyup was not reported");
    native.onSend = {};
    native.Flush(native.peer);
    Check(native.events == std::vector<std::pair<unsigned, bool>>{{Left, true}, {Left, false}, {Left, true}},
          "old failed keyup released the reentrant producer or restored stale physical state");
    native.Update();
    Check(native.peer.Released() && native.tick.movement.Held()[Left],
          "failed keyup retry did not converge independently");
    native.tick.ReleaseAll(User);
    native.FlushTick();
    Check(native.events.back() == std::make_pair(Left, false), "last reentrant producer lost physical release");
}

void TickReleaseFence() {
    Boundary native;
    native.Movement({Left});
    Check(!native.tick.HeldKeysSettled(), "movement was acknowledged before native delivery");
    native.FlushTick();
    native.Update(false);
    Check(!native.tick.HeldKeysSettled(), "render-only frame acknowledged movement");
    native.Update();
    auto& lane = native.tick[ActionSlot::Attack];
    Check(native.tick.HeldKeysSettled() && lane.Released(), "held movement incorrectly occupies action slot");
    MapleControl::Action attack;
    attack.kind = ActionKind::Attack;
    lane.SetIntent(attack, User);
    lane.action.Request(Keys({Attack}), 0, User, 0);
    native.FlushTick();
    Check(!lane.Released(), "active action was reported released");
    native.tick.ReleaseAll(User);
    native.Movement({Right}); // another tick session restores its own intent
    native.FlushTick();
    native.Update(false);
    Check(!lane.Released() && !native.tick.HeldKeysSettled(), "replacement intent bypassed release fence");
    native.Update();
    native.Update();
    Check(lane.Released() && native.tick.HeldKeysSettled() && native.tick.movement.Held()[Right],
          "asynchronous Release cleared replacement movement or never acknowledged cleanup");
    Check(lane.Result().effect == "unknown" && lane.Result().settled == MapleControl::Fact::Unknown,
          "input release fabricated game effects or animation completion");

    native.Movement({});
    bool failUp = true;
    native.onSend = [&](unsigned key, bool down) { return key != Right || down || !failUp; };
    native.FlushTick();
    native.Update();
    Check(!native.tick.HeldKeysSettled(), "failed direction release was acknowledged");
    failUp = false;
    native.FlushTick();
    native.Update();
    Check(native.tick.HeldKeysSettled(), "successful direction release retry did not reach its character-step fence");
}

void ItemAndSkillSlots() {
    Boundary native;
    BeiDouBridge::NativeItemUse oldItem;
    BeiDouBridge::NativeSkillUse oldSkill;
    const BeiDouBridge::NativeItemUse::Item item{User, 1, 0x1234, 2, 2000000};
    auto& medicine = native.tick[ActionSlot::Item];
    auto& attack = native.tick[ActionSlot::Attack];
    MapleControl::Action medicineIntent, skillIntent;
    medicineIntent.kind = ActionKind::UseItem;
    medicineIntent.itemId = item.itemId;
    medicine.SetIntent(medicineIntent, User);
    oldItem.Request(item);
    medicine.item.Request(item);
    BeiDouBridge::NativeSkillUse::Skill skill;
    skill.character = User;
    skill.user = User;
    skill.sceneGeneration = 1;
    skill.skillId = 1001004;
    skillIntent.kind = ActionKind::Attack;
    skillIntent.skillId = skill.skillId;
    attack.SetIntent(skillIntent, User);
    oldSkill.Request(skill);
    attack.skill.Request(skill);
    attack.result.skillRequested = true;
    attack.action.Release(); // a native skill has no ordinary action key
    Check(!native.tick.AnyReleasePending(), "pulse keyup falsely suppressed full adapter cancellation");
    native.tick.ReleaseAll(User);
    Check(oldItem.Pending() && oldSkill.Pending(), "tick release changed coroutine item/skill lifecycle");
    Check(!medicine.item.Pending() && !attack.skill.Pending(), "tick release retained its native request");
    medicine.SetIntent(medicineIntent, User);
    medicine.item.Request(item);
    oldItem.Cancel();
    oldSkill.Cancel("old_cancelled");
    Check(medicine.item.Pending(), "coroutine cancellation changed the tick item slot");
    bool invoked = false;
    medicine.ConsumeItem(
        native.tick.itemThrottle, User, 1, 0x1234, 1, [&](const BeiDouBridge::NativeItemUse::Item& consumed) {
            Check(consumed.itemId == 2000000 && consumed.slot == 2, "ordinary recovery request lost its real slot");
            invoked = true;
            medicine.item.Request(item);
        });
    Check(invoked && medicine.item.Pending(), "reentrant ordinary recovery entry lost its newer request");
}

const MapleControl::Value& Field(const MapleControl::Value& object, const std::string& name) {
    for (const auto& member : object.Members())
        if (member.first == name) return member.second;
    static const MapleControl::Value unknown;
    return unknown;
}

// The shared runtime is real. Only the Windows memory/ABI boundary is replaced.
// Like AgentBridge, SetActionIntent replaces the current input; consumption
// happens strictly after Runtime.Tick, never on the Lua stack. Terminal cleanup
// may withdraw the final intent before the native boundary consumes it.
class DeferredNativeAdapter final : public MapleControl::TickAdapter {
public:
    DeferredNativeAdapter() {
        state.instanceId = "gui-tick-deferred";
        state.inGame = state.ready = state.characterKnown = state.positionKnown = state.mapKnown = true;
        state.character.id = User;
        state.character.values[6] = 100;
        state.character.known.fill(true);
        state.sceneGeneration = 1;
        state.mapId = 100030000;
        state.onGround = MapleControl::Fact::True;
        state.actionIdle = MapleControl::Fact::True;
    }

    const MapleControl::State& Observe() const override { return state; }

    bool Supports(MapleControl::ActionKind kind) const override {
        return kind == MapleControl::ActionKind::Jump || kind == MapleControl::ActionKind::Attack
               || kind == MapleControl::ActionKind::Pickup || kind == MapleControl::ActionKind::UseItem
               || kind == MapleControl::ActionKind::ReturnScroll || kind == MapleControl::ActionKind::Revive;
    }

    bool SupportsSkill() const override { return true; }

    bool SetActionIntent(ActionSlot slot, const MapleControl::Action& request, std::string& error) override {
        auto& lane = input[slot];
        if (request.kind == ActionKind::Stop) {
            lane.ReleaseAction();
            return true;
        }
        const auto& transaction = input[ActionSlot::Transaction];
        if (slot == ActionSlot::Transaction) {
            if (transaction.HasIntent() && transaction.Intent().sessionId == request.sessionId
                && transaction.SameIntent(transaction.Intent(), request))
                return true;
            if (transaction.HasIntent() || input.ContinuousActive()) {
                error = "transaction_input_busy";
                return false;
            }
        } else if (transaction.HasIntent()) {
            error = "transaction_input_busy";
            return false;
        }
        if (request.kind == ActionKind::Revive && rejectReviveAdmission) {
            error = "revive_dialog_unavailable";
            return false;
        }
        if (request.kind == ActionKind::Attack && BeiDouBridge::IsNativeKeyDownSkill(request.skillId)) {
            error = "unsupported: native_keydown_skill_release";
            return false;
        }
        if (request.kind == ActionKind::ReturnScroll) {
            if (const auto* reason = NativeTickInput::ReturnScrollBlockReason(state, input.movement.Active())) {
                error = reason;
                return false;
            }
        }
        if (!lane.SetIntent(request, User)) return true;
        const auto key = KeyFor(slot);
        if (key && (slot != ActionSlot::Attack || request.skillId == 0)) {
            lane.action.Request(Keys({key}), 0, User, frame);
        }
        return true;
    }

    const MapleControl::Action* ActiveAction() const override { return input[ActionSlot::Attack].ActiveAction(); }

    bool ActionIntentSettled(ActionSlot slot) const override { return input[slot].ActionIntentSettled(); }

    bool SetHeldKeys(const std::vector<std::string>& names, std::string& error) override {
        if (!names.empty() && input[ActionSlot::Transaction].HasIntent()) {
            error = "transaction_input_busy";
            return false;
        }
        NativeKeyInput::Mask held{};
        for (const auto& name : names)
            held[name == "left" ? Left : name == "right" ? Right : name == "up" ? Up : Down] = true;
        input.movement.Request(held, 0, User, frame);
        input.MovementChanged(User);
        return true;
    }

    bool HeldKeysSettled() const override { return input.HeldKeysSettled(); }

    MapleControl::ActionResult Result() const override {
        MapleControl::ActionResult result;
        result.controlReleased = Released();
        return result;
    }

    MapleControl::ActionResult Result(ActionSlot slot) const override { return input[slot].Result(); }

    void Release() override { input.ReleaseAll(User); }

    void ReleaseAction(ActionSlot slot) override { input[slot].ReleaseAction(); }

    bool Released() const override { return input.AllReleased(); }

    bool ReleasePending() const override { return input.AnyReleasePending(); }

    bool Logs(const std::string&, const std::vector<std::string>&) override { return true; }

    void Advance(MapleControl::TickRuntime& runtime, bool sceneChanged = false, bool characterStep = true) {
        ++frame;
        if (characterStep) ++updates;
        ++state.sequence;
        if (sceneChanged) ++state.sceneGeneration;
        auto& attack = input[ActionSlot::Attack];
        input.Observe(User, User, updates, state.dead == MapleControl::Fact::True);
        attack.ObserveAction(nativeAction);
        state.actionIdle = nativeAction.idle;
        runtime.Tick(sceneChanged);
        FlushKeys(input.movement);
        input.MovementFlushed(User, updates, false);
        for (const auto slot : {ActionSlot::Attack, ActionSlot::Jump, ActionSlot::Item, ActionSlot::Pickup}) {
            auto& lane = input[slot];
            const auto& intent = lane.Intent();
            const auto beforeKeys = nativeAction;
            const bool initial = !lane.Dispatched();
            if (const auto key = KeyFor(slot)) {
                FlushKeys(lane.action, &lane);
                if (lane.HasIntent() && (slot != ActionSlot::Attack || intent.skillId == 0)) {
                    if (slot == ActionSlot::Attack && initial && lane.Dispatched())
                        lane.NativeStarted(intent, lane.IntentRevision(), beforeKeys, nativeAction, true);
                    if (slot != ActionSlot::Jump) {
                        lane.RepeatDue(frame, repeatSettings, true);
                        if (lane.DispatchPending() && lane.Dispatched()
                            && (slot != ActionSlot::Attack || nativeAction.idle == MapleControl::Fact::True)) {
                            const auto before = nativeAction;
                            const auto request = lane.TakeDispatch(frame);
                            edges.emplace_back(key, true);
                            ++keyDowns;
                            if (slot == ActionSlot::Attack) {
                                if (ordinaryAttackAllowed) nativeAction = {MapleControl::Fact::False, 17};
                                lane.NativeStarted(request, lane.IntentRevision(), before, nativeAction, true);
                            }
                        }
                    }
                } else if (slot == ActionSlot::Attack && lane.HasIntent()) {
                    DeliverSkill(lane);
                }
            } else if (slot == ActionSlot::Item) {
                DeliverItem(lane);
            }
            lane.ActionFlushed(User, updates, false);
        }
        auto& transaction = input[ActionSlot::Transaction];
        if (transaction.DispatchPending() && input.ContinuousReleased()) {
            if (transaction.Intent().kind == ActionKind::ReturnScroll) {
                DeliverItem(transaction);
            } else if (transaction.Intent().kind == ActionKind::Revive && frame >= reviveDispatchFrame) {
                transaction.TakeDispatch(frame);
                if (rejectReviveDispatch) {
                    transaction.result.reason = "revive_dialog_unavailable";
                    transaction.result.effect = "rejected";
                } else {
                    ++reviveCalls;
                }
            }
        }
    }

    unsigned KeyFor(ActionSlot slot) const {
        if (slot == ActionSlot::Attack) return Attack;
        if (slot == ActionSlot::Jump) return Jump;
        return slot == ActionSlot::Pickup ? pickupKey : 0;
    }

    void FlushKeys(NativeKeyInput& source, NativeTickAction* lane = nullptr) {
        source.Flush(
            [&](unsigned key, bool down, std::uint64_t epoch) {
                if (down && lane && lane->DispatchPending() && !lane->Dispatched()) lane->TakeDispatch(frame);
                return keys.Deliver(source, key, down, epoch, [&](unsigned physicalKey, bool physicalDown) {
                    edges.emplace_back(physicalKey, physicalDown);
                    if (physicalDown) {
                        ++keyDowns;
                        if (lane == &input[ActionSlot::Attack] && ordinaryAttackAllowed)
                            nativeAction = {MapleControl::Fact::False, 17};
                    }
                    return true;
                });
            },
            [&] { return updates; });
    }

    void DeliverItem(NativeTickAction& lane) {
        const bool allowed = input.itemThrottle.Allowed(frame);
        lane.RepeatDue(frame, {}, allowed);
        if (lane.DispatchPending() && allowed) {
            const auto request = lane.TakeDispatch(frame);
            lane.item.Reset();
            if (request.kind == ActionKind::ReturnScroll) {
                if (const auto* reason = NativeTickInput::ReturnScrollBlockReason(state, input.movement.Active())) {
                    lane.result.reason = reason;
                    return;
                }
            }
            lane.item.Request({User, state.sceneGeneration, 0x1234, 2, request.itemId});
        }
        lane.ConsumeItem(input.itemThrottle, User, state.sceneGeneration, 0x1234, frame,
                         [&](const BeiDouBridge::NativeItemUse::Item& item) {
                             ++itemCalls;
                             itemEntries.emplace_back(item.itemId, frame);
                         });
    }

    void DeliverSkill(NativeTickAction& lane) {
        lane.RepeatDue(frame, repeatSettings, true);
        if (lane.DispatchPending() && lane.action.Released() && input.HeldKeysSettled()
            && (!lane.Dispatched() || nativeAction.idle == MapleControl::Fact::True)) {
            const auto request = lane.TakeDispatch(frame);
            BeiDouBridge::NativeSkillUse::Skill skill;
            skill.skillId = request.skillId;
            skill.character = skill.user = User;
            skill.sceneGeneration = state.sceneGeneration;
            skill.inputEpoch = lane.action.Epoch();
            skill.deadline = 10000;
            lane.skill.Request(skill);
            lane.result.skillRequested = true;
            lane.result.skill = lane.skill.Result();
        }
        if (lane.skill.Pending()) {
            BeiDouBridge::NativeSkillUse::Context context;
            context.character = context.user = User;
            context.sceneGeneration = state.sceneGeneration;
            context.inputEpoch = lane.action.Epoch();
            context.now = frame;
            const auto request = lane.Intent();
            const auto before = nativeAction;
            lane.skill.Consume(context, [&](std::uint32_t id, int& nativeResult, std::string&) {
                ++skillCalls;
                skillEntries.emplace_back(id, frame);
                nativeResult = skillAllowed ? 1 : 0;
                if (nativeResult != 0 && skillStartsAction) nativeAction = {MapleControl::Fact::False, 17};
                return true;
            });
            lane.result.skill = lane.skill.Result();
            lane.result.reason = lane.result.skill.reason;
            lane.NativeStarted(request, lane.IntentRevision(), before, nativeAction,
                               lane.result.skill.nativeResultKnown && lane.result.skill.nativeResult != 0,
                               lane.result.skill.nativeResultKnown);
        }
    }

    NativeTickInput input;
    NativeKeyUnion keys{&input.movement, &input[ActionSlot::Attack].action, &input[ActionSlot::Jump].action,
                        &input[ActionSlot::Pickup].action};
    MapleControl::State state;
    std::uint64_t frame = 0, updates = 0;
    unsigned pickupKey = Pickup;
    BeiDouBridge::NativeActionState nativeAction{MapleControl::Fact::True, -1};
    BeiDouBridge::NativeRepeatSettings repeatSettings;
    bool skillAllowed = true, skillStartsAction = false, ordinaryAttackAllowed = false;
    bool rejectReviveAdmission = false, rejectReviveDispatch = false;
    std::uint64_t reviveDispatchFrame = 0;
    unsigned itemCalls = 0, skillCalls = 0, keyDowns = 0, reviveCalls = 0;
    std::vector<std::pair<unsigned, bool>> edges;
    std::vector<std::pair<std::uint32_t, std::uint64_t>> itemEntries;
    std::vector<std::pair<std::uint32_t, std::uint64_t>> skillEntries;
};

void ActionOwnerCancellation() {
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("attacker",
                        "-- @tick.gear 4\nfunction main(c) if not c.state.sent then "
                        "c.game.player.attack(); c.state.sent=true end end",
                        1000, error),
          error.c_str());
    Check(runtime.Start("mover", "-- @tick.gear 4\nfunction main(c) c.game.player.move('right') end", 1000, error),
          error.c_str());
    native.Advance(runtime);
    Check(native.input[ActionSlot::Attack].action.Held()[Attack] && native.input.movement.Held()[Right],
          "fixtures did not own action and movement");
    const auto edgeCount = native.edges.size();
    runtime.Cancel("attacker", "cancelled");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    Check(native.edges.size() == edgeCount + 1 && native.edges.back() == std::make_pair(Attack, false),
          "cancelling action owner emitted another session's movement keyup/down");
    Check(native.input.movement.Held()[Right] && Field(runtime.CurrentStatus("mover"), "status").Text() == "running",
          "action cancellation stopped another session's movement");
    Check(Field(runtime.CurrentStatus("attacker"), "control_released").Boolean(),
          "cancelled action did not acknowledge its own release");
    runtime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
}

void SharedNativeKeyOwnership() {
    DeferredNativeAdapter native;
    native.pickupKey = Jump; // two logical producers sharing one physical binding in this fixture
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("jumper", R"lua(-- @tick.gear 4
function main(c) if c.tick.index == 1 then assert(c.game.player.jump()) end end
)lua",
                        1000, error),
          error.c_str());
    Check(runtime.Start("collector", R"lua(-- @tick.gear 4
function main(c)
    local p = c.game.player
    if c.tick.index == 1 then
        assert(p.move('right')); assert(p.move('up')); assert(p.pickup()); assert(p.attack())
    elseif c.tick.index == 3 then
        assert(p.pickup(false)); assert(p.skill(nil)); assert(p.move(nil, 'x'))
    end
end
)lua",
                        1000, error),
          error.c_str());
    native.Advance(runtime);
    const std::vector<std::pair<unsigned, bool>> initial{{Up, true}, {Right, true}, {Attack, true}, {Jump, true}};
    Check(native.edges == initial && native.input[ActionSlot::Jump].action.Held()[Jump]
              && native.input[ActionSlot::Pickup].action.Held()[Jump],
          "overlapping action owners did not converge to a single physical keydown");
    runtime.Cancel("jumper", "cancelled");
    native.Advance(runtime, false, false);
    Check(native.edges == initial && native.keys.Held(Jump), "old owner's release emitted a shared physical keyup");
    Check(!Field(runtime.CurrentStatus("jumper"), "control_released").Boolean(),
          "logical release skipped the character-step fence when another slot still held the key");
    native.Advance(runtime);
    Check(Field(runtime.CurrentStatus("jumper"), "control_released").Boolean(),
          "old owner waited for another slot to release its own shared key");
    auto expected = initial;
    expected.insert(expected.end(), {{Right, false}, {Attack, false}, {Jump, false}});
    Check(native.edges == expected && native.keys.Held(Up) && !native.keys.Held(Jump),
          "last owner failed to release the shared key once without changing the other axis");
    runtime.CancelAll("cleanup");
    native.Advance(runtime);
    native.Advance(runtime);
    Check(native.input.AllReleased(), "remaining axis did not release after cancel-all");
}

void HeldIntentUpdates() {
    for (bool existingOwner : {false, true}) {
        DeferredNativeAdapter axes;
        MapleControl::TickRuntime runtime(axes);
        std::string error;
        const auto* source =
            existingOwner
                ? "-- @tick.gear 4\nfunction main(c) c.state.n=(c.state.n or 0)+1; if c.state.n==2 then c.game.player.move('right') end end"
                : "-- @tick.gear 4\nfunction main(c) if not c.state.sent then c.game.player.move('right'); c.state.sent=true end end";
        Check(runtime.Start("new-owner", source, 1000, error), error.c_str());
        if (existingOwner) {
            Check(
                runtime.Start(
                    "old-owner",
                    "-- @tick.gear 4\nfunction main(c) c.state.n=(c.state.n or 0)+1; if c.state.n==1 then c.game.player.move('left') elseif c.state.n==2 then c.game.player.move(nil,'x') end end",
                    1000, error),
                error.c_str());
            axes.Advance(runtime);
        } else {
            Check(runtime.Start("non-owner", "-- @tick.gear 4\nfunction main(c) c.game.player.move(nil,'x') end", 1000,
                                error),
                  error.c_str());
        }
        axes.Advance(runtime);
        Check(axes.input.movement.Held()[Right], "another session's clear lost a same-tick write");
        runtime.CancelAll("cleanup");
        for (unsigned i = 0; i < 5; ++i) axes.Advance(runtime);
    }
    {
        DeferredNativeAdapter axes;
        MapleControl::TickRuntime runtime(axes);
        std::string error;
        Check(runtime.Start("x-owner", R"lua(-- @tick.gear 4
function main(c)
    c.state.n=(c.state.n or 0)+1
    if c.state.n==1 then assert(c.game.player.move('right'))
    elseif c.state.n==3 then assert(c.game.player.move(nil)) end
end
)lua",
                            1000, error),
              error.c_str());
        Check(runtime.Start("y-owner", R"lua(-- @tick.gear 4
function main(c) if not c.state.sent then assert(c.game.player.move('up')); c.state.sent=true end end
)lua",
                            1000, error),
              error.c_str());
        axes.Advance(runtime);
        auto status = runtime.CurrentStatus("x-owner");
        auto player = Field(status, "player");
        Check(Field(player, "moving_x").Text() == "right" && Field(player, "moving_y").Text() == "up"
                  && Field(player, "moving").Type() == MapleControl::Value::Kind::Null,
              "two axes must be held without inventing one direction");
        Check(axes.input.movement.Held()[Right] && axes.input.movement.Held()[Up], "both native keys must be held");
        axes.Advance(runtime);
        axes.Advance(runtime);
        status = runtime.CurrentStatus("y-owner");
        player = Field(status, "player");
        Check(Field(player, "moving_x").Type() == MapleControl::Value::Kind::Null
                  && Field(player, "moving_y").Text() == "up" && Field(player, "moving").Text() == "up",
              "clearing own axes must not clear another session's axis");
        runtime.Cancel("y-owner", "cleanup");
        runtime.Cancel("x-owner", "cleanup");
        for (unsigned i = 0; i < 5; ++i) axes.Advance(runtime);
        Check(!axes.input.movement.Held()[Right] && !axes.input.movement.Held()[Up]
                  && Field(runtime.CurrentStatus("y-owner"), "control_released").Boolean(),
              "axis cancellation must release keys and acknowledge owner");
    }
    {
        DeferredNativeAdapter axes;
        MapleControl::TickRuntime runtime(axes);
        std::string error;
        Check(runtime.Start("axis-clear", R"lua(-- @tick.gear 4
function main(c)
    c.state.n=(c.state.n or 0)+1
    if c.state.n==1 then c.game.player.move('left'); c.game.player.move('down')
    elseif c.state.n==2 then c.game.player.move(nil, 'x')
    elseif c.state.n==3 then c.game.player.stop() end
end
)lua",
                            1000, error),
              error.c_str());
        axes.Advance(runtime);
        Check(axes.input.movement.Held()[Left] && axes.input.movement.Held()[Down], "same tick must commit both axes");
        axes.Advance(runtime);
        Check(!axes.input.movement.Held()[Left] && axes.input.movement.Held()[Down],
              "axis clear changed the other axis");
        axes.Advance(runtime);
        Check(!axes.input.movement.Held()[Down], "stop did not clear both axes");
        runtime.CancelAll("cleanup");
        for (unsigned i = 0; i < 5; ++i) axes.Advance(runtime);
    }
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("held", "-- @tick.gear 4\nfunction main(c) c.game.player.skill(1001004) end", 1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 10; ++frame) native.Advance(runtime);
    const auto& attack = native.input[ActionSlot::Attack];
    Check(native.skillCalls == 1 && attack.HasIntent() && attack.ActionIntentSettled(),
          "same held skill was replayed or failed to settle after native consumption");
    runtime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    Check(!attack.HasIntent() && native.input.AllReleased() && native.skillCalls == 1,
          "cancel retained a historical held skill");

    DeferredNativeAdapter replaced;
    MapleControl::TickRuntime replacementRuntime(replaced);
    Check(replacementRuntime.Start("replace", R"lua(-- @tick.gear 4
function main(c)
    c.state.step = (c.state.step or 0) + 1
    if c.state.step == 1 then c.game.player.attack()
    elseif c.state.step == 2 then c.game.player.skill(2001002)
    elseif c.state.step == 3 then c.game.player.skill(nil) end
end
)lua",
                                   1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 10; ++frame) replaced.Advance(replacementRuntime);
    Check(replaced.skillCalls == 0 && replaced.keyDowns == 1 && !replaced.input[ActionSlot::Attack].HasIntent(),
          "withdrawn B was replayed after the old ordinary action key release");
    Check(replaced.edges == std::vector<std::pair<unsigned, bool>>{{Attack, true}, {Attack, false}},
          "replacement/clear manufactured stale action down edges");
    replacementRuntime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) replaced.Advance(replacementRuntime);
}

void ReviveIntent() {
    Boundary native;
    auto& input = native.tick;
    auto& attack = input[ActionSlot::Attack];
    auto& transaction = input[ActionSlot::Transaction];
    MapleControl::Action held;
    held.kind = ActionKind::Attack;
    attack.SetIntent(held, User);
    attack.action.Request(Keys({Attack}), 0, User, 0);
    native.FlushTick();
    Check(attack.action.Held()[Attack], "preexisting action key was not held for the revive transition");

    attack.ReleaseAction();
    MapleControl::Action request;
    request.kind = ActionKind::Revive;
    Check(transaction.SetIntent(request, User) && transaction.DispatchPending() && !transaction.ActionIntentSettled(),
          "revive intent must remain pending until its one native request");
    native.Update(false, true);
    Check(!input.ContinuousReleased() && attack.action.TransitionsPending(),
          "a dead character cannot skip physical keyup before revive");
    native.FlushTick();
    native.Update(false, true);
    Check(input.ContinuousReleased() && native.events.back() == std::make_pair(Attack, false),
          "revive waits for physical keyup but not a dead character update");
    const auto dispatched = transaction.TakeDispatch(100);
    Check(dispatched.kind == ActionKind::Revive && transaction.Result().dispatched
              && transaction.Result().effect == "unknown" && transaction.ActionIntentSettled(),
          "revive dispatch settles on native submission without waiting for a character animation");
    transaction.RepeatDue(10000, {true, 1, 1}, true);
    Check(!transaction.DispatchPending() && !transaction.SetIntent(request, User) && !transaction.DispatchPending(),
          "repeated revive intent does not rearm the one-shot request");
    transaction.ReleaseAction();
    Check(transaction.ActionIntentSettled(),
          "clearing an already-dispatched revive request does not wait on character updates");
    native.FlushTick();
    native.Update(false, true);
    Check(input.AllReleased(), "one-shot release requires only native empty-key cleanup, not a character update");
}

void ReviveRuntimeLifecycle() {
    // Keep this body aligned with recovery.py's GUI script; gear 4 makes each Advance a tick.
    const std::string script = R"lua(-- @tick.gear 4
local requested = false
local function main(context)
    if requested then
        local status = context.game.player.status().slots.transaction
        if status.feedback_session_id == context.tick.script_id then
            local reason = status.reason
            if reason == "character_unavailable" or reason == "already_alive"
                or reason == "revive_not_requestable" or reason == "revive_ui_unavailable"
                or reason == "revive_dialog_ambiguous" or reason == "revive_dialog_unavailable"
                or reason == "revive_layout_changed" then error(reason) end
            -- A cleared intent only advances to the read-only recovery check.
            if status.dispatched or reason == "native_input_cleared" then return "done" end
            if status.input_action ~= "revive" then error(reason or "revive_not_dispatched") end
        end
        if status.session_id ~= context.tick.script_id or status.input_action ~= "revive" then
            error("revive_not_dispatched")
        end
        return
    end
    local ok, reason = context.game.player.revive()
    if not ok then error(reason or "revive_request_rejected") end
    requested = true
end
return {main=main,context={}}
)lua";
    enum class Scenario { Delayed, AdmissionRejected, DeliveryRejected, SceneChanged };
    for (const auto scenario :
         {Scenario::Delayed, Scenario::AdmissionRejected, Scenario::DeliveryRejected, Scenario::SceneChanged}) {
        DeferredNativeAdapter native;
        native.state.character.values[6] = 0;
        native.state.dead = MapleControl::Fact::True;
        // Withhold delivery through two opportunities unless testing native rejection.
        native.reviveDispatchFrame = scenario == Scenario::Delayed || scenario == Scenario::SceneChanged ? 3 : 0;
        native.rejectReviveAdmission = scenario == Scenario::AdmissionRejected;
        native.rejectReviveDispatch = scenario == Scenario::DeliveryRejected;
        MapleControl::TickRuntime runtime(native);
        std::string error;
        Check(runtime.Start("revive-runtime", script, 1000, error), error.c_str());
        native.Advance(runtime, false, false);
        Check(native.reviveCalls == 0, "revive dispatched while delayed or rejected");
        if (scenario == Scenario::AdmissionRejected) {
            const auto status = runtime.CurrentStatus("revive-runtime");
            const auto& slot = Field(Field(Field(status, "player"), "slots"), "transaction");
            Check(Field(slot, "effect").Text() == "rejected" && !Field(slot, "dispatched").Boolean()
                      && Field(slot, "feedback_session_id").Text() == "revive-runtime",
                  "admission rejection must identify the owner and prove no dispatch");
        }
        native.Advance(runtime, scenario == Scenario::SceneChanged, false);
        if (scenario == Scenario::SceneChanged) {
            const auto status = runtime.CurrentStatus("revive-runtime");
            const auto& slot = Field(Field(Field(status, "player"), "slots"), "transaction");
            Check(Field(status, "status").Text() == "running", "scene transition must defer Lua observation");
            Check(Field(slot, "reason").Text() == "native_input_cleared"
                      && Field(slot, "feedback_session_id").Text() == "revive-runtime"
                      && !Field(slot, "dispatched").Boolean(),
                  "scene clear must identify the pending revive owner without claiming native dispatch");
            native.Advance(runtime, false, false);
            Check(Field(runtime.CurrentStatus("revive-runtime"), "status").Text() == "completed",
                  "revive did not leave its wait loop after observing the owned scene clear");
            native.Advance(runtime, false, false);
            Check(native.reviveCalls == 0, "revive replayed an old scene's pending input");
        } else if (scenario == Scenario::Delayed) {
            Check(Field(runtime.CurrentStatus("revive-runtime"), "status").Text() == "running",
                  "revive must wait across ticks for native dispatch");
            native.Advance(runtime, false, false);
            Check(native.reviveCalls == 1, "delayed revive did not dispatch");
            native.Advance(runtime, false, false);
            Check(Field(runtime.CurrentStatus("revive-runtime"), "status").Text() == "completed",
                  "revive did not complete after observing dispatch");
            native.Advance(runtime, false, false);
            Check(native.reviveCalls == 1, "completed revive dispatched again");
        } else {
            const auto status = runtime.CurrentStatus("revive-runtime");
            Check(Field(status, "status").Text() == "cancelled", "native rejection must fail the script");
            Check(Field(status, "error").Text().find("revive_dialog_unavailable") != std::string::npos,
                  "native rejection reason was not visible to its owning Lua session");
            Check(native.reviveCalls == 0, "rejected revive must not dispatch");
        }
    }
}

void RejectedAttackRecovery() {
    for (const bool useSkill : {false, true}) {
        DeferredNativeAdapter native;
        native.repeatSettings = {true, 250, 33};
        native.skillAllowed = false;
        native.skillStartsAction = true;
        MapleControl::TickRuntime runtime(native);
        std::string error;
        const auto source = std::string("-- @tick.gear 4\nfunction main(c) if not c.state.sent then ")
                            + (useSkill ? "c.game.player.skill(1001004)" : "c.game.player.attack()")
                            + "; c.state.sent=true end "
                            + (useSkill ? "if c.tick.index == 100 then local s=c.game.player.status(); "
                                          "assert(s.reason=='native_skill_rejected' and s.effect=='unknown' "
                                          "and s.dispatched and s.input_skill_id==1001004) end "
                                          "local s=c.game.player.status(); "
                                          "if s.reason=='native_skill_admitted' and not c.state.saw_admitted then "
                                          "assert(s.effect=='unknown' and s.dispatched and s.input_skill_id==1001004); "
                                          "c.state.saw_admitted=true; c.game.log('lua-saw-admitted') end "
                                        : "")
                            + "end";
        Check(runtime.Start("recover", source, 1000, error), error.c_str());
        for (unsigned frame = 0; frame < 100; ++frame) native.Advance(runtime);
        Check((useSkill ? native.skillCalls : native.keyDowns) == 1,
              "unstarted native attack was replayed before real repeat delay");
        if (useSkill) {
            const auto status = runtime.CurrentStatus("recover");
            const auto& player = Field(status, "player");
            Check(Field(status, "status").Text() == "running"
                      && Field(player, "reason").Text() == "native_skill_rejected"
                      && Field(player, "effect").Text() == "unknown" && Field(player, "dispatched").Boolean(),
                  "Lua and external player projections must report rejection without inventing an effect");
        }
        const auto first = useSkill ? native.skillEntries.front().second : 1;
        native.skillAllowed = native.ordinaryAttackAllowed =
            true; // Native MP/admission recovers; Lua does not rewrite.
        while (native.frame < first + 249) native.Advance(runtime);
        Check((useSkill ? native.skillCalls : native.keyDowns) == 1,
              "condition recovery bypassed native first-repeat setting");
        native.Advance(runtime);
        Check((useSkill ? native.skillCalls : native.keyDowns) == 2 && native.input.ActiveAction(),
              "persistent rejected input never recovered after native admission became legal");
        if (useSkill) {
            Check(native.skillEntries.back().second == first + 250,
                  "skill retry did not enter the native boundary at its real first-repeat time");
            native.Advance(runtime);
            const auto status = runtime.CurrentStatus("recover");
            const auto& player = Field(status, "player");
            Check(Field(status, "status").Text() == "running"
                      && Field(status, "log_tail").Dump().find("lua-saw-admitted") != std::string::npos,
                  "Lua must observe the admitted feedback and its unknown effect");
            Check(Field(player, "reason").Text() == "native_skill_admitted"
                      && Field(player, "effect").Text() == "unknown",
                  "admission must be visible without claiming a game effect");
        }
        runtime.CancelAll("cleanup");
        for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    }

    DeferredNativeAdapter noLock;
    noLock.repeatSettings = {true, 250, 33};
    noLock.nativeAction = {MapleControl::Fact::Unknown, -1};
    MapleControl::TickRuntime noLockRuntime(noLock);
    std::string error;
    Check(noLockRuntime.Start("no-lock",
                              "-- @tick.gear 4\nfunction main(c) if not c.state.sent then "
                              "c.game.player.skill(1001004); c.state.sent=true end end",
                              1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 600; ++frame) noLock.Advance(noLockRuntime);
    Check(noLock.skillCalls == 1, "successful no-lock hold was retried like a rejected skill");
    const auto noLockStatus = noLockRuntime.CurrentStatus("no-lock");
    const auto& noLockPlayer = Field(noLockStatus, "player");
    Check(Field(noLockPlayer, "reason").Text() == "native_skill_admitted"
              && Field(noLockPlayer, "phase").Text() == "unknown" && Field(noLockPlayer, "effect").Text() == "unknown",
          "admission without action observations must not invent an action phase or effect");
    noLockRuntime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) noLock.Advance(noLockRuntime);

    DeferredNativeAdapter cleared;
    cleared.repeatSettings = {true, 250, 33};
    cleared.skillAllowed = false;
    MapleControl::TickRuntime clearedRuntime(cleared);
    Check(clearedRuntime.Start("clear-retry",
                               "-- @tick.gear 4\nfunction main(c) "
                               "c.state.n=(c.state.n or 0)+1; if c.state.n==1 then c.game.player.skill(1001004) "
                               "elseif c.state.n==3 then c.game.player.skill(nil) end end",
                               1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 10; ++frame) cleared.Advance(clearedRuntime);
    cleared.skillAllowed = true;
    for (unsigned frame = 0; frame < 600; ++frame) cleared.Advance(clearedRuntime);
    Check(cleared.skillCalls == 1 && !cleared.input[ActionSlot::Attack].HasIntent(),
          "withdrawn B retried after its native condition recovered");
    clearedRuntime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) cleared.Advance(clearedRuntime);
}

void PotionIntentChurn() {
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("potions", R"lua(-- @tick.gear 4
function main(c)
    c.state.step = (c.state.step or 0) + 1
    local step = c.state.step
    if step == 1 or step == 103 or step == 105 then c.game.player.use_item(2000000)
    elseif step == 2 or step == 5 or step == 202 then c.game.player.use_item(2000001)
    elseif step == 3 or step == 102 then c.game.player.use_item(nil)
    elseif step == 4 or step == 104 then c.game.player.attack() end
end
)lua",
                        1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 102; ++frame) native.Advance(runtime);
    Check(native.keys.Held(Attack) && !native.input[ActionSlot::Item].HasIntent(),
          "clearing the medicine slot changed an independently held attack");
    while (native.frame < 202) native.Advance(runtime);
    Check(native.itemEntries
              == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2000000, 1}, {2000001, 101}, {2000000, 201}},
          "Lua potion replacement/clear/ordinary action churn reset the actual native-use guard");
    const auto& medicine = native.input[ActionSlot::Item];
    Check(medicine.Intent().itemId == 2000001 && medicine.DispatchPending(),
          "protected replacement potion was not retained as the current replaceable input");
    runtime.Cancel("potions", "cancel_during_potion_protection");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    Check(!runtime.Running() && native.input.AllReleased() && native.itemCalls == 3
              && Field(runtime.CurrentStatus("potions"), "control_released").Boolean(),
          "potion protection delayed cancellation/release or replayed cancelled medicine");
    for (unsigned frame = 0; frame < 110; ++frame) native.Advance(runtime);
    Check(native.itemCalls == 3, "cancelled potion was delivered after protection elapsed");
}

void PetFoodOnce() {
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("feed", R"lua(-- @tick.gear 4
function main(c)
    local p, step = c.game.player, c.tick.index
    if step == 1 or step == 3 or step == 201 or step == 403 then
        assert(p.use_item(2120000, 'once'))
    elseif step == 2 or step == 604 then
        assert(not p.status().slots.item.protected)
        assert(p.use_item(nil))
    elseif step == 302 then
        assert(p.use_item(2120000))
    end
end
)lua",
                        1000, error),
          error.c_str());
    const auto& item = native.input[ActionSlot::Item];
    native.Advance(runtime);
    Check(item.Intent().itemId == 2120000 && item.Result().dispatched, "pet food did not use the item slot");
    native.Advance(runtime);
    Check(!item.HasIntent(), "next tick did not withdraw pet food");
    while (native.frame < 604) native.Advance(runtime);
    Check(native.itemEntries
              == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2120000, 1},
                                                                      {2120000, 101},
                                                                      {2120000, 302},
                                                                      {2120000, 402},
                                                                      {2120000, 502}},
          "held food repeated, ordinary use stopped repeating, or a mode change reset the item guard");
    Check(runtime.Running() && !item.HasIntent(), "pet food clear failed or script ended unexpectedly");
    runtime.CancelAll("cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    Check(native.input.AllReleased(), "food left an outstanding release");
}

void PotionOwnerHandoff() {
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("first-dose", R"lua(-- @tick.gear 4
function main(c) if c.tick.index == 1 then assert(c.game.player.use_item(2000000)) end end
)lua",
                        1000, error),
          error.c_str());
    native.Advance(runtime);
    Check(runtime.Start("next-dose", R"lua(-- @tick.gear 4
function main(c)
    local p = c.game.player
    if c.tick.index == 1 then
        assert(p.use_item(2000000)); assert(p.attack()); assert(p.jump()); assert(p.pickup()); assert(p.move('left'))
    elseif c.tick.index == 2 then
        assert(p.skill(nil)); assert(p.jump(false)); assert(p.pickup(false))
    elseif c.tick.index == 3 then
        assert(p.skill(1001004))
    end
end
)lua",
                        1000, error),
          error.c_str());
    native.Advance(runtime);
    const auto& item = native.input[ActionSlot::Item];
    Check(native.keys.Held(Left) && native.keys.Held(Jump) && native.keys.Held(Pickup) && native.keys.Held(Attack),
          "medicine prevented the other continuous inputs from dispatching");
    Check(item.Intent().sessionId == "next-dose" && item.Result().sessionId == "first-dose" && item.Result().dispatched,
          "same-value handoff claimed an old native receipt for the new medicine owner");
    runtime.Cancel("first-dose", "cancelled");
    native.Advance(runtime);
    const auto status = runtime.CurrentStatus("next-dose");
    const auto& projected = Field(Field(Field(status, "player"), "slots"), "item");
    Check(Field(projected, "session_id").Text() == "next-dose"
              && Field(projected, "feedback_session_id").Text() == "first-dose",
          "the published desired and dispatched owners of a held dose were conflated");
    Check(native.keys.Held(Left) && !native.keys.Held(Attack) && !native.keys.Held(Jump) && !native.keys.Held(Pickup),
          "targeted continuous clears failed or interrupted movement during a protected dose");
    while (native.frame < 100) native.Advance(runtime);
    Check(native.skillCalls == 1 && native.skillEntries.front().first == 1001004,
          "the shared medicine guard blocked or replayed an independent native skill request");
    Check(native.itemEntries == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2000000, 1}}
              && item.Result().sessionId == "first-dose",
          "new medicine owner or unrelated slots reset the 100 ms native guard");
    native.Advance(runtime);
    Check(native.itemEntries == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2000000, 1}, {2000000, 101}}
              && item.Result().sessionId == "next-dose" && item.Result().effect == "unknown" && native.keys.Held(Left),
          "native medicine did not return feedback to its real owner at exactly 100 ms");
    runtime.CancelAll("cleanup");
    native.Advance(runtime);
    native.Advance(runtime);
    Check(native.input.AllReleased(), "medicine and direction were not released after cancellation");
}

void ReturnScrollReleaseGate() {
    for (const unsigned renderFrames : {1u, 125u}) {
        DeferredNativeAdapter native;
        MapleControl::TickRuntime runtime(native);
        std::string error;
        MapleControl::Action medicine, jump, pickup, scroll;
        medicine.kind = ActionKind::UseItem;
        medicine.itemId = 2000000;
        jump.kind = ActionKind::Jump;
        pickup.kind = ActionKind::Pickup;
        scroll.kind = ActionKind::ReturnScroll;
        scroll.itemId = 2030004;
        Check(native.SetActionIntent(ActionSlot::Item, medicine, error)
                  && native.SetActionIntent(ActionSlot::Jump, jump, error)
                  && native.SetActionIntent(ActionSlot::Pickup, pickup, error)
                  && native.SetHeldKeys({"right", "up"}, error),
              error.c_str());
        native.Advance(runtime);
        Check(native.itemCalls == 1 && native.keys.Held(Jump) && native.keys.Held(Pickup) && native.keys.Held(Right)
                  && native.keys.Held(Up),
              "return scroll gate fixture did not dispatch the dose and hold the continuous keys");
        Check(!native.SetActionIntent(ActionSlot::Transaction, scroll, error) && error == "transaction_input_busy",
              "a one-shot return scroll was admitted over live continuous input");
        native.ReleaseAction(ActionSlot::Jump);
        native.ReleaseAction(ActionSlot::Pickup);
        Check(native.SetHeldKeys({}, error), error.c_str());
        Check(!native.SetActionIntent(ActionSlot::Transaction, scroll, error)
                  && native.input[ActionSlot::Item].HasIntent(),
              "return scroll admitted over a held medicine or cleared its foreign slot");
        native.ReleaseAction(ActionSlot::Item);
        // Enter at the bridge boundary rather than through Lua, which also fences
        // transaction admission. The adapter can accept a logically empty target
        // before the physical key-ups and character consumption are acknowledged.
        Check(native.SetActionIntent(ActionSlot::Transaction, scroll, error), error.c_str());
        auto& transaction = native.input[ActionSlot::Transaction];
        for (unsigned i = 0; i < renderFrames; ++i) native.Advance(runtime, false, false);
        Check(transaction.DispatchPending() && !transaction.Result().dispatched && native.itemCalls == 1
                  && !native.keys.Held(Jump) && !native.keys.Held(Pickup) && !native.keys.Held(Right)
                  && !native.keys.Held(Up) && !native.input.ContinuousReleased(),
              "return scroll bypassed the physical release consumption fence");
        std::uint64_t expected = renderFrames == 1 ? 101 : 127;
        while (native.frame + 1 < expected) native.Advance(runtime);
        Check(native.itemCalls == 1, "return scroll bypassed the 100 ms guard shared with ordinary medicine");
        native.Advance(runtime);
        Check(native.itemEntries
                      == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2000000, 1}, {2030004, expected}}
                  && transaction.Result().dispatched && transaction.Result().effect == "unknown",
              "return scroll did not dispatch exactly once after both native gates opened");
    }
}

void ReturnScrollOnce() {
    DeferredNativeAdapter native;
    MapleControl::TickRuntime runtime(native);
    std::string error;
    Check(runtime.Start("return-scroll", R"lua(-- @tick.gear 4
function main(c)
    local ok, reason = c.game.player.return_scroll(2030004)
    assert(ok and (reason == nil or reason == 'already_requested'))
end
)lua",
                        1000, error),
          error.c_str());
    for (unsigned frame = 0; frame < 150; ++frame) native.Advance(runtime);
    Check(native.itemEntries == std::vector<std::pair<std::uint32_t, std::uint64_t>>{{2030004, 1}},
          "return scroll entered the potion repeat loop");
    const auto beforeScene = native.itemCalls;
    native.Advance(runtime, true);
    for (unsigned frame = 0; frame < 150; ++frame) native.Advance(runtime);
    Check(native.itemCalls == beforeScene, "scene change replayed the return scroll request");
    runtime.Cancel("return-scroll", "cleanup");
    for (unsigned frame = 0; frame < 5; ++frame) native.Advance(runtime);
    Check(native.input.AllReleased() && native.itemCalls == 1,
          "return scroll cancellation did not release control without replay");
}

void DeferredFinish(bool overrun) {
    const std::vector<std::string> actions{"use_item(2000000)", "skill(1001004)", "jump()", "attack()", "pickup()"};
    for (const auto& action : actions) {
        for (bool commit : {true, false}) {
            if (!overrun && !commit) continue;
            DeferredNativeAdapter native;
            MapleControl::TickRuntime runtime(native);
            std::string error;
            const std::string source = "-- @tick.gear 4\n-- @tick.budget_ms 1\n-- @tick.abort_commit "
                                       + std::string(commit ? "true" : "false") + "\nfunction main(c) c.game.player."
                                       + action + (overrun ? "; while true do end end" : "; return 'done' end");
            Check(runtime.Start("deferred", source, 1000, error), error.c_str());
            for (unsigned frame = 0; frame < 20 && runtime.Running(); ++frame) native.Advance(runtime);
            const auto status = runtime.CurrentStatus("deferred");
            Check(!runtime.Running() && Field(status, "control_released").Boolean(),
                  "deferred final action never completed and released its own input");
            Check(Field(status, "status").Text() == (overrun ? "cancelled" : "completed"),
                  "deferred final action changed session outcome");
            if (overrun) Check(Field(status, "reason").Text() == "tick_overrun", "lost tick budget failure reason");
            const auto expected = 0u;
            Check(native.itemCalls + native.skillCalls + native.keyDowns == expected,
                  "terminal held intent was replayed after its owner had already stopped");
            for (const auto slot : {ActionSlot::Attack, ActionSlot::Jump, ActionSlot::Item, ActionSlot::Pickup})
                Check(native.input[slot].Result().effect == "unknown", "deferred dispatch fabricated a game effect");
        }
    }
}
}

int main(int argc, char** argv) {
    if (argc != 2) return 2;
    const std::string test = argv[1];
    if (test == "single")
        SingleProducer();
    else if (test == "isolation")
        IndependentProducers();
    else if (test == "reentrant-down")
        ReentrantDown();
    else if (test == "reentrant-up")
        ReentrantUpAndFailure();
    else if (test == "release-fence")
        TickReleaseFence();
    else if (test == "slots")
        ItemAndSkillSlots();
    else if (test == "action-owner-cancel")
        ActionOwnerCancellation();
    else if (test == "shared-key-owner")
        SharedNativeKeyOwnership();
    else if (test == "held-updates")
        HeldIntentUpdates();
    else if (test == "revive") {
        ReviveIntent();
        ReviveRuntimeLifecycle();
    } else if (test == "attack-recovery")
        RejectedAttackRecovery();
    else if (test == "potion-churn")
        PotionIntentChurn();
    else if (test == "pet-food-once")
        PetFoodOnce();
    else if (test == "potion-handoff")
        PotionOwnerHandoff();
    else if (test == "return-scroll-gate")
        ReturnScrollReleaseGate();
    else if (test == "return-scroll")
        ReturnScrollOnce();
    else if (test == "deferred-done")
        DeferredFinish(false);
    else if (test == "deferred-overrun")
        DeferredFinish(true);
    else
        return 2;
    std::cout << test << ": passed\n";
}
