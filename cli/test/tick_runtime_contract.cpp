// SPDX-License-Identifier: AGPL-3.0-or-later
#include "../../beidou-ijl15/ezorsia/NativeChatReply.h"
#include "../../beidou-ijl15/ezorsia/NativeCombatRewards.h"
#include "../../beidou-ijl15/ezorsia/NativeMobHp.h"
#include "../../beidou-ijl15/ezorsia/NativeRemoteAttackView.h"
#include "TickRuntime.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <map>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {
using namespace MapleControl;

void Check(bool condition, const std::string& message) {
    if (!condition) {
        std::cerr << message << '\n';
        std::exit(1);
    }
}

Value Field(const Value& object, const std::string& name) {
    for (const auto& member : object.Members())
        if (member.first == name) return member.second;
    return {};
}

Observation Terrain(std::uint32_t mapId, int x) {
    return {
        "ok",
        Value::Object({{"map_id", mapId},
                       {"source", "local-IMG-contract"},
                       {"footholds",
                        Value::Array({Value::Object(
                            {{"id", 7}, {"x1", x}, {"y1", 0}, {"x2", x + 100}, {"y2", 0}, {"prev", 0}, {"next", 0}})})},
                       {"ropes", Value::Array({Value::Object({{"index", 1}, {"x", x + 50}, {"y1", -50}, {"y2", 0}})})},
                       {"portals", Value::Array({Value::Object({{"index", 12},
                                                                {"name", "same"},
                                                                {"x", x + 10},
                                                                {"y", 90},
                                                                {"type", 10},
                                                                {"target_map_id", mapId},
                                                                {"target_name", "same-target"},
                                                                {"script", ""}}),
                                                 Value::Object({{"name", "same"}, {"y", x + 99}})})},
                       {"navigation", Value::Object({{"marker", x}})}}),
        {}};
}

class NativeBoundary : public TickAdapter {
public:
    NativeBoundary() {
        state.instanceId = "tick-contract";
        state.inGame = state.ready = state.mapKnown = state.characterKnown = state.positionKnown = true;
        state.sceneGeneration = 1;
        state.characterUpdatesKnown = true;
        state.mapId = 50000;
        state.character.id = 1;
        state.character.name = "contract";
        state.character.known.fill(true);
        state.character.values[6] = 100;
        state.actionIdle = Fact::True;
        state.monstersKnown = true;
        Monster monster;
        monster.objectId = 7;
        monster.templateId = 100100;
        monster.templateKnown = true;
        monster.name = "snail";
        monster.SetPosition(12, 3);
        monster.active = true;
        monster.hpPercent = 100;
        monster.hpSequence = 1;
        state.monsters.push_back(monster);
    }

    const State& Observe() const override { return state; }

    Fact AttackTerrain(std::uint32_t skill, std::uint32_t object, bool facingLeft, std::int32_t far) const override {
        ++queries["attack_terrain"];
        const bool magic = (skill == 2001004 || skill == 2301005) && far == 0;
        const bool arrow = (skill == 3001005 || skill == 3111006) && far == 420;
        const bool gun = (skill == 5001003 && far == 215) || (skill == 0 && far == 200);
        if (object != 7 || (!magic && !arrow && !gun)) return Fact::Unknown;
        return facingLeft ? Fact::False : Fact::True;
    }

    Observation ObserveDomain(const std::string& domain) const override {
        ++queries[domain];
        if (onDomain) onDomain(domain);
        if (domain == "terrain") {
            const auto found = terrains.find(state.mapId);
            return found == terrains.end() ? Observation{"unavailable", {}, "local_terrain_missing"} : found->second;
        }
        if (domain == "character")
            return {"ok",
                    Value::Object({{"buffs", {}},
                                   {"buffs_available", false},
                                   {"unavailable", Value::Array({"native_buff_details_unavailable"})}}),
                    {}};
        if (domain == "scene") {
            if (!nativeNpcDomain) return {"ok", {}, {}};
            if (state.npcsKnown) {
                auto npcs = Value::Array();
                for (const auto& npc : state.npcs) {
                    auto row = npc.MotionDocument();
                    row["object_id"] = npc.objectId;
                    row["template_id"] = npc.templateId;
                    row["name"] = npc.name;
                    row["ref"] = "native-npc-reference";
                    npcs.Add(row);
                }
                return {"ok", Value::Object({{"npcs", npcs}}), {}};
            }
            return {
                "ok", Value::Object({{"npcs", Value::Array({Value::Object({{"id", 99}, {"name", "guide"}})})}}), {}};
        }
        if (domain == "dialog") return {"ok", Value::Object({{"dialog_open", dialogOpen}}), {}};
        if (domain == "inventory") {
            auto item = Value::Object({{"item_id", 2000000}, {"quantity", 2}, {"drop_ref", "opaque-stack"}});
            return {"ok", Value::Object({{"items", Value::Array({item})}}), {}};
        }
        if (domain == "combat_rewards") return {"ok", {}, {}};
        if (domain == "quests") return {"unavailable", {}, "quest_sample_missing"};
        return {"unsupported", {}, "unsupported_observation_domain"};
    }

    bool Supports(ActionKind kind) const override {
        if (kind == ActionKind::UseItem) return supportsItems;
        if (kind == ActionKind::ReturnScroll) return supportsReturnScroll;
        return true;
    }

    bool SupportsSkill() const override { return supportsSkills; }

    bool rejectAutoAp = false;
    bool dialogOpen = false;

    bool SetActionIntent(ActionSlot slot, const Action& requested, std::string& error) override {
        if (requested.kind == ActionKind::Stop && slot != currentSlot) return true;
        currentSlot = slot;
        ++intentCalls;
        if (rejectAutoAp && requested.kind == ActionKind::AutoAp) {
            error = "auto_ap_confirmation_pending";
            return false;
        }
        const bool changed = desired.kind != requested.kind || desired.skillId != requested.skillId
                             || desired.itemId != requested.itemId;
        desired = requested;
        if (!changed) return true;
        result.dispatched = false;
        slotResults[static_cast<std::size_t>(slot)] = {};
        armed = desired.kind != ActionKind::Stop;
        actionReleaseTicks = 2; // Native acknowledgement, not the animation timer.
        result.controlReleased = false;
        if (armed) {
            requests.push_back(requested);
            events.push_back("intent");
            if (onIntent) onIntent();
        } else {
            ++releases;
            events.push_back("release_action");
            if (onRelease) onRelease();
        }
        return true;
    }

    bool ActionIntentSettled() const { return actionReleaseTicks == 0; }

    bool ActionIntentSettled(ActionSlot) const override { return ActionIntentSettled(); }

    const Action* ActiveAction() const override { return actionActive ? &active : nullptr; }

    ActionResult Result() const override { return result; }

    ActionResult Result(ActionSlot slot) const override { return slotResults[static_cast<std::size_t>(slot)]; }

    void Release() override {
        ReleaseAction();
        actionActive = false;
        state.actionIdle = Fact::True;
        if (!directions.empty()) {
            directions.clear();
            directionTicks = 1;
        }
    }

    void ReleaseAction(ActionSlot) override { ReleaseAction(); }

    void ReleaseAction() {
        ++releases;
        events.push_back("release_action");
        desired = {};
        armed = false;
        actionReleaseTicks = 2;
        result.controlReleased = false;
        if (onRelease) onRelease();
    }

    bool Released() const override {
        return !actionActive && desired.kind == ActionKind::Stop && ActionIntentSettled();
    }

    bool ReleasePending() const override { return !ActionIntentSettled(); }

    bool SetHeldKeys(const std::vector<std::string>& keys, std::string& error) override {
        ++heldCalls;
        if (rejectClear && keys.empty()) {
            error = "keyup_not_accepted";
            return false;
        }
        if (keys == directions) return true;
        directions = keys;
        directionTicks = 1;
        changes.push_back(keys);
        events.push_back(keys.empty() ? "held:none" : "held:" + keys.front());
        return true;
    }

    bool HeldKeysSettled() const override { return directionTicks == 0; }

    bool Logs(const std::string& id, const std::vector<std::string>& lines) override {
        events.push_back("logs");
        for (const auto& line : lines) logs.push_back(id + ":" + line);
        if (onLogs) onLogs();
        return true;
    }

    void Advance() {
        if (calibration) {
            const bool right = std::find(directions.begin(), directions.end(), "right") != directions.end();
            const bool left = std::find(directions.begin(), directions.end(), "left") != directions.end();
            if (right) state.x += 1.0;
            if (left) state.x -= 1.0;
            // One real ordinary jump per held jump intent: airborne for a few
            // host steps, then landing restores the native ground fact.
            if (!calibrationJumping && !calibrationLanded && desired.kind == ActionKind::Jump) {
                calibrationJumping = true;
                calibrationAirTicks = 0;
            }
            if (calibrationJumping) {
                ++calibrationAirTicks;
                if (calibrationAirTicks < 8) {
                    state.onGround = Fact::False;
                    state.y -= 4.0;
                } else {
                    calibrationJumping = false;
                    calibrationLanded = true;
                    state.onGround = Fact::True;
                }
            } else {
                state.onGround = Fact::True;
            }
        }
        state.character.positionKnown = state.positionKnown;
        if (state.positionKnown) state.character.SetPosition(state.x, state.y);
        ++state.sequence;
        if (advanceCharacter) ++state.characterUpdates;
        if (calibration) {
            auto& physics = state.character.physics;
            physics.known = true;
            physics.updateIdKnown = true;
            physics.updateId = state.characterUpdates;
            physics.stepMsKnown = true;
            physics.stepMs = 30;
            physics.positionKnown = true;
            physics.x = state.x;
            physics.y = state.y;
            physics.velocityKnown = true;
            physics.velocityX = 0;
            physics.velocityY = calibrationJumping ? -300.0 + 60.0 * calibrationAirTicks : 0.0;
            physics.onGround = state.onGround;
        }
        // A native consumer may admit the current held input when A finishes.
        // Clearing/replacing B removes it here; there is no history to replay.
        if (armed
            && (desired.kind == ActionKind::Revive || desired.kind == ActionKind::AutoAp
                || desired.kind == ActionKind::SkillUp || desired.kind == ActionKind::Equip
                || desired.kind == ActionKind::ReturnScroll || desired.kind == ActionKind::SetPetPotion
                || desired.kind == ActionKind::ShopTrade || desired.kind == ActionKind::DropItem
                || desired.kind == ActionKind::NpcTalk || desired.kind == ActionKind::NpcReply)) {
            armed = false;
            delivered.push_back(desired);
            result.dispatched = true;
            result.sessionId = desired.sessionId;
            result.shopQuote = desired.kind == ActionKind::ShopTrade && !desired.shop.selling ? desired.shop.price : 0;
            result.reason = desired.kind == ActionKind::Revive         ? "revive_request_dispatched"
                            : desired.kind == ActionKind::ReturnScroll ? "return_scroll_request_dispatched"
                                                                       : "native_dispatched";
            result.effect = "unknown";
        } else if (armed && allowStart && !actionActive) {
            active = desired;
            armed = false;
            actionActive = startsAnimation;
            if (startsAnimation) state.actionIdle = Fact::False;
            delivered.push_back(active);
            result.dispatched = true;
            result.sessionId = active.sessionId;
            result.reason = "native_dispatched";
        }
        if (result.dispatched) slotResults[static_cast<std::size_t>(currentSlot)] = result;
        if (directionTicks > 0) --directionTicks;
        if (actionReleaseTicks > 0 && --actionReleaseTicks == 0)
            result.controlReleased = desired.kind == ActionKind::Stop;
    }

    void Complete() {
        actionActive = false;
        state.actionIdle = Fact::True;
        result.reason = "native_completed";
    }

    State state;
    mutable std::map<std::string, int> queries;
    std::map<std::uint32_t, Observation> terrains;
    bool supportsItems = true, supportsReturnScroll = true, supportsSkills = true, rejectClear = false,
         nativeNpcDomain = true;
    bool calibration = false;
    bool calibrationJumping = false, calibrationLanded = false;
    int calibrationAirTicks = 0;
    bool actionActive = false, advanceCharacter = true, armed = false, allowStart = true;
    bool startsAnimation = true;
    int actionReleaseTicks = 0, directionTicks = 0, releases = 0, intentCalls = 0, heldCalls = 0;
    Action desired, active;
    ActionResult result;
    ActionSlot currentSlot = ActionSlot::Attack;
    std::array<ActionResult, static_cast<std::size_t>(ActionSlot::Count)> slotResults{};
    std::vector<Action> requests, delivered;
    std::vector<std::vector<std::string>> changes;
    std::vector<std::string> directions, events, logs;
    std::function<void()> onIntent, onRelease, onLogs;
    std::function<void(const std::string&)> onDomain;
};

class SlotBoundary final : public NativeBoundary {
public:
    bool SetActionIntent(ActionSlot slot, const Action& action, std::string& error) override {
        const auto index = static_cast<std::size_t>(slot);
        if (slot == ActionSlot::Item && rejectItem && action.kind != ActionKind::Stop) {
            error = "item_rejected";
            return false;
        }
        intents[index] = action;
        feedback[index] = {};
        feedback[index].sessionId = action.sessionId;
        feedback[index].effect = "unknown";
        feedback[index].reason = "accepted";
        return true;
    }

    bool ActionIntentSettled(ActionSlot slot) const override { return slot != ActionSlot::Item || itemSettled; }

    ActionResult Result(ActionSlot slot) const override { return feedback[static_cast<std::size_t>(slot)]; }

    void ReleaseAction(ActionSlot slot) override { intents[static_cast<std::size_t>(slot)] = {}; }

    std::array<Action, static_cast<std::size_t>(ActionSlot::Count)> intents{};
    std::array<ActionResult, static_cast<std::size_t>(ActionSlot::Count)> feedback{};
    bool rejectItem = false, itemSettled = true;
};

std::string Source(const std::string& body, TickGear gear = TickGear::Native) {
    return "-- @tick.gear " + std::to_string(static_cast<int>(gear)) + "\n" + body;
}

void Start(TickRuntime& runtime, const std::string& id, const std::string& source, std::uint32_t limit = 0) {
    std::string error;
    Check(runtime.Start(id, source, limit, error), "start " + id + ": " + error);
    Check(Field(runtime.CurrentStatus(id), "error").Type() == Value::Kind::Null,
          "successful admission must not project an error");
}

void Step(NativeBoundary& native, TickRuntime& runtime, bool sceneChanged = false) {
    native.Advance();
    runtime.Tick(sceneChanged);
}

void StatusIs(const TickRuntime& runtime, const std::string& id, const std::string& status,
              const std::string& reason = {}) {
    const auto value = runtime.CurrentStatus(id);
    Check(Field(value, "status").Text() == status, "unexpected status for " + id + ": " + value.Dump());
    if (!reason.empty()) Check(Field(value, "reason").Text() == reason, "unexpected reason: " + value.Dump());
}

void Drain(NativeBoundary& native, TickRuntime& runtime, const std::string& id, const std::string& status,
           const std::string& reason = {}) {
    for (int i = 0; i < 8 && Field(runtime.CurrentStatus(id), "status").Text() == "running"; ++i) Step(native, runtime);
    StatusIs(runtime, id, status, reason);
    Check(Field(runtime.CurrentStatus(id), "control_released").Boolean(),
          "terminal session must confirm its own release");
}

void Declarations() {
    TickConfig config;
    std::string error;
    Check(ParseTickConfig("function main() end", config, error),
          "a script without declarations uses the tick defaults: " + error);
    Check(ParseTickConfig("\n -- title\n-- @tick.budget_ms .5\n-- @tick.overrun skip\n-- @tick.abort_commit false\n"
                          "function main() end",
                          config, error),
          error);
    Check(config.budgetMs == .5 && config.skipOverrun && !config.abortCommit && config.gear == TickGear::ThirtyHz,
          "decimal budgets and explicit policies must not be truncated; default decision gear is 3");
    Check(ParseTickConfig("-- @tick.budget_instructions 2147483647", config, error)
              && config.budgetInstructions == 2147483647,
          "instruction budgets use the native hook count range");
    for (int gear = 1; gear <= 4; ++gear)
        Check(ParseTickConfig("-- @tick.gear " + std::to_string(gear) + " -- cadence", config, error)
                  && static_cast<int>(config.gear) == gear,
              "each exact gear token must retain its selected value");
    for (const std::string& token : std::vector<std::string>{"", "0", "5", "01", "+1", "-1", "1.0", ".1", "1e0", "NaN",
                                                             "inf", "true", "1 2", "１", std::string(5000, '9')})
        Check(!ParseTickConfig("-- @tick.gear " + token, config, error) && !error.empty(),
              "gear must be an exact supported ASCII token");
    const std::vector<std::string> invalid{"-- @tick.gear 1\n-- @tick.gear 1",
                                           "-- @tick.budget_ms 0",
                                           "-- @tick.budget_ms -1",
                                           "-- @tick.budget_ms 1e2",
                                           "-- @tick.budget_ms +1",
                                           "-- @tick.budget_ms NaN",
                                           "-- @tick.budget_ms inf",
                                           "-- @tick.budget_instructions 1\n-- @tick.budget_ms 1",
                                           "-- @tick.budget_ms 1\n-- @tick.budget_instructions 1",
                                           "-- @tick.budget_instructions 1\n-- @tick.budget_instructions 1",
                                           "-- @tick.budget_instructions 0",
                                           "-- @tick.budget_instructions 01",
                                           "-- @tick.budget_instructions 1.5",
                                           "-- @tick.budget_instructions +1",
                                           "-- @tick.budget_instructions -1",
                                           "-- @tick.budget_instructions 2147483648",
                                           "-- @tick.budget_instructions " + std::string(5000, '9'),
                                           "-- @tick.overrun Skip",
                                           "-- @tick.abort_commit 1",
                                           "-- @tick.unknown true",
                                           "-- @tick.budget_ms 1\n-- @tick.budget_ms 2"};
    for (const auto& text : invalid)
        Check(!ParseTickConfig(text, config, error) && !error.empty(), "must reject declaration: " + text);
    Check(ParseTickConfig("--- @tick.gear 2--说明\nfunction main() end", config, error)
              && config.gear == TickGear::TwentyHz,
          "documentation-style line comments must select the tick configuration as the CLI does");
    Check(ParseTickConfig("---[[\n-- @tick.gear 2\nfunction main() end", config, error)
              && config.gear == TickGear::TwentyHz,
          "three-dash comments are not Lua long comments");
    Check(ParseTickConfig("local x = 1\n-- @tick.gear 9", config, error),
          "body comments cannot declare metadata; the defaults apply");
    Check(ParseTickConfig("--[=[\n-- @tick.gear 1\n]=]\n-- @tick.gear 2\nreturn", config, error)
              && config.gear == TickGear::TwentyHz,
          "long-comment contents are not metadata");
    Check(ParseTickConfig("local text = [[\n-- @tick.gear 9\n]]", config, error),
          "Lua string contents are not metadata");
    Check(ParseTickConfig("-- @tick.gear 1\n-- @tick.budget_ms 2.5", config, error) && config.gear == TickGear::TenHz
              && config.budgetMs == 2.5,
          "tick declarations are optional and stand alone");
    Check(ParseTickConfig("-- @tick.budget_ms 4294967296.25", config, error) && config.budgetMs == 4294967296.25,
          "large finite decimal budget must remain a double");
}

Value TickField(const TickRuntime& runtime, const std::string& id, const std::string& name) {
    return Field(Field(runtime.CurrentStatus(id), "tick"), name);
}

void Cadence() {
    using Clock = std::chrono::steady_clock;
    NativeBoundary native;
    auto now = Clock::time_point(std::chrono::seconds(100));
    TickRuntime runtime(native, [&] { return now; });
    const std::string body = R"lua(
function main(c)
  c.state.calls=(c.state.calls or 0)+1
  assert(c.tick.index==c.state.calls and c.tick.gear>=1 and c.tick.gear<=4)
  local elapsed=math.floor((c.tick.time-100)*1000+0.5)
  assert(c.game.character.x==elapsed and c.game.world.x==elapsed)
  assert(c.game.scene.monsters[1].x==elapsed+1 and c.game.scene.drops[1].x==elapsed+2)
  assert(c.game.inventory.status=='ok')
  if c.state.previous then assert(math.abs(c.tick.delta-(c.tick.time-c.state.previous))<1e-10)
  else assert(c.tick.delta==0) end
  c.state.previous=c.tick.time
  if c.tick.gear==4 and c.tick.index==2 then return 'done' end
end
)lua";
    Start(runtime, "default", body);
    Start(runtime, "slow", Source(body, TickGear::TenHz));
    Start(runtime, "medium", Source(body, TickGear::TwentyHz));
    Start(runtime, "native", Source(body));
    native.state.dropsKnown = true;
    native.state.drops.emplace_back();
    native.queries.clear();
    for (int elapsed = 0; elapsed <= 200; ++elapsed) {
        now = Clock::time_point(std::chrono::seconds(100)) + std::chrono::milliseconds(elapsed);
        native.state.x = elapsed;
        native.state.monsters[0].SetPosition(elapsed + 1, 3);
        native.state.drops[0].SetPosition(elapsed + 2, 4);
        Step(native, runtime);
    }
    Check(TickField(runtime, "default", "gear").Number() == 3 && TickField(runtime, "slow", "gear").Number() == 1
              && TickField(runtime, "medium", "gear").Number() == 2
              && TickField(runtime, "native", "gear").Number() == 4,
          "status must retain the same effective gear as the callback context");
    Check(TickField(runtime, "default", "index").Number() == 7 && TickField(runtime, "slow", "index").Number() == 3
              && TickField(runtime, "medium", "index").Number() == 5
              && TickField(runtime, "native", "index").Number() == 2,
          "independent gears must follow 30/10/20Hz and native cadence without cumulative phase drift");
    StatusIs(runtime, "native", "completed", "script_returned");
    for (const auto& id : {"default", "slow", "medium"}) StatusIs(runtime, id, "running");
    for (const auto& domain : {"character", "world", "scene", "inventory"})
        Check(native.queries[domain] == 10, "due sessions must share exactly one current core/lazy sample per frame");
    const auto profile = runtime.Profile();
    Check(Field(profile, "active_frames").Number() == 201 && Field(Field(profile, "observe"), "samples").Number() == 201
              && Field(Field(profile, "refresh_core"), "samples").Number() == 10
              && Field(Field(profile, "lua"), "samples").Number() == 17,
          "non-due frames advance lifecycle and observation, not main or core refresh");
    now += std::chrono::milliseconds(1);
    native.state.x = 201;
    native.Advance();
    Start(runtime, "initialization",
          "local initial=game.character.x; assert(initial==201)\n"
          "function main(c) assert(initial==c.game.character.x); return 'done' end");
    Check(TickField(runtime, "initialization", "index").Number() == 0 && native.queries["character"] == 11
              && Field(Field(runtime.Profile(), "refresh_core"), "samples").Number() == 10,
          "Start must freshly sample legal initialization reads, without invoking main or counting a host refresh");
    Step(native, runtime);
    StatusIs(runtime, "initialization", "completed", "script_returned");

    Start(runtime, "tick-context-id",
          "function main(c) assert(c.tick.script_id == 'tick-context-id'); return 'done' end");
    Step(native, runtime);
    StatusIs(runtime, "tick-context-id", "completed", "script_returned");
}

void CadencePhase() {
    using Clock = std::chrono::steady_clock;
    NativeBoundary native;
    const auto origin = Clock::time_point(std::chrono::seconds(100));
    auto now = origin;
    TickRuntime runtime(native, [&] { return now; });
    Start(runtime, "fast",
          Source(R"lua(function main(c)
  assert(c.game.inventory.status=='ok')
  if c.tick.index==4 then assert(c.game.character.x==500) end
end)lua",
                 TickGear::TwentyHz));
    Start(runtime, "slow",
          Source(R"lua(function main(c)
  assert(c.game.inventory.status=='ok')
  if c.tick.index==3 then assert(c.game.character.x==500) end
end)lua",
                 TickGear::TenHz));
    bool slowRead = false;
    native.onDomain = [&](const std::string& domain) {
        if (domain == "inventory" && slowRead) {
            slowRead = false;
            now += std::chrono::milliseconds(375); // Inside main's C binding, not Commit or Logs.
            native.state.x = 999;
        }
    };
    native.queries.clear();
    Step(native, runtime);
    now = origin + std::chrono::milliseconds(50);
    slowRead = true;
    Step(native, runtime);
    Check(TickField(runtime, "fast", "index").Number() == 2 && TickField(runtime, "slow", "index").Number() == 1,
          "an earlier main cannot make a non-due session join the fixed frame-start due set");
    Step(native, runtime); // now=425ms: only slow is due; fast skipped all intervals through its own return.
    Check(TickField(runtime, "fast", "index").Number() == 2 && TickField(runtime, "slow", "index").Number() == 2,
          "a long callback must not burst to catch up on the immediately following update");
    now = origin + std::chrono::milliseconds(449);
    Step(native, runtime);
    Check(TickField(runtime, "fast", "index").Number() == 2, "next absolute fast phase is 450ms");
    now = origin + std::chrono::milliseconds(450);
    Step(native, runtime);
    Check(TickField(runtime, "fast", "index").Number() == 3,
          "next phase is not callback-return time plus one period (475ms)");
    now = origin + std::chrono::milliseconds(500);
    native.state.x = 500;
    slowRead = true;
    Step(native, runtime); // Both due; slow sees the same 500ms core, but starts at 875ms.
    Check(std::abs(TickField(runtime, "fast", "time").Number() - 100.5) < 1e-10
              && std::abs(TickField(runtime, "slow", "time").Number() - 100.875) < 1e-10
              && std::abs(TickField(runtime, "slow", "delta").Number() - .45) < 1e-10,
          "each callback time/delta must include the real delay caused by earlier callbacks");
    Step(native, runtime);
    now = origin + std::chrono::milliseconds(899);
    Step(native, runtime);
    Check(TickField(runtime, "fast", "index").Number() == 4 && TickField(runtime, "slow", "index").Number() == 3
              && native.queries["character"] == 5 && native.queries["inventory"] == 5,
          "no catch-up callbacks or stale-core reads may occur before the next future phase");
    now = origin + std::chrono::milliseconds(900);
    Step(native, runtime);
    Check(TickField(runtime, "fast", "index").Number() == 5 && TickField(runtime, "slow", "index").Number() == 4
              && std::abs(TickField(runtime, "fast", "delta").Number() - .4) < 1e-10
              && std::abs(TickField(runtime, "slow", "delta").Number() - .025) < 1e-10,
          "missed periods are skipped without incrementing index or substituting nominal delta");
    Check(TickField(runtime, "fast", "overruns").Number() == 0 && TickField(runtime, "slow", "overruns").Number() == 0,
          "advancing scheduling time inside main must not advance the real execution-budget clock");
    NativeBoundary budgetNative;
    TickRuntime budgeted(budgetNative, [&] { return now; }); // Scheduling time stays frozen for both infinite loops.
    std::string error;
    Check(!budgeted.Start("frozen-init", Source("-- @tick.budget_ms 1\nwhile true do end"), 0, error),
          "a frozen scheduling clock cannot disable initialization's real-time budget");
    StatusIs(budgeted, "frozen-init", "rejected", "tick_overrun");
    Start(budgeted, "frozen-main", Source("-- @tick.budget_ms 1\nfunction main(c) while true do end end"));
    Step(budgetNative, budgeted);
    StatusIs(budgeted, "frozen-main", "cancelled", "tick_overrun");
    Check(TickField(budgeted, "frozen-main", "overruns").Number() == 1
              && Field(budgeted.CurrentStatus("frozen-main"), "last_resume_us").Number() >= 1000
              && Field(Field(budgeted.Profile(), "lua"), "max_us").Number() >= 1000,
          "budget hooks, post-call duration and profiling must all use actual wall time, not the scheduling seam");
}

void CadenceLifecycle() {
    using Clock = std::chrono::steady_clock;
    const auto origin = Clock::time_point(std::chrono::seconds(100));
    {
        NativeBoundary native;
        auto now = origin;
        TickRuntime runtime(native, [&] { return now; });
        Start(
            runtime, "owner",
            Source(
                "function main(c) if c.tick.index==1 then c.game.player.move('right'); c.game.player.attack() end end",
                TickGear::TenHz));
        Step(native, runtime);
        now += std::chrono::milliseconds(1);
        Start(runtime, "successor",
              Source("function main(c) if c.tick.index==1 then assert(c.game.player.skill(1001004)) end end",
                     TickGear::TwentyHz));
        Step(native, runtime);
        Check(native.delivered.size() == 1 && native.delivered[0].skillId == 0 && native.desired.skillId == 1001004,
              "non-due A remains active while a new session replaces its input with B");
        native.Complete();
        now += std::chrono::milliseconds(1);
        Step(native, runtime);
        Check(native.delivered.size() == 2 && native.ActiveAction()->skillId == 1001004
                  && native.directions == std::vector<std::string>{"right"},
              "native consumption advances held B without another Lua callback");
        runtime.Cancel("successor", "explicit_cancel");
        Step(native, runtime);
        Step(native, runtime);
        StatusIs(runtime, "successor", "cancelled", "explicit_cancel");
        Check(native.actionActive && native.ActionIntentSettled() && native.desired.kind == ActionKind::Stop,
              "a non-due cancelled session waits for input release, not its already-started animation");
        native.rejectClear = true;
        runtime.Cancel("owner", "explicit_cancel");
        Step(native, runtime);
        StatusIs(runtime, "owner", "running", "explicit_cancel");
        Check(!Field(runtime.CurrentStatus("owner"), "control_released").Boolean(),
              "a rejected key-up cannot confirm cancellation between callbacks");
        native.rejectClear = false;
        Step(native, runtime);
        StatusIs(runtime, "owner", "running");
        Step(native, runtime);
        StatusIs(runtime, "owner", "cancelled", "explicit_cancel");
        Check(Field(runtime.CurrentStatus("owner"), "control_released").Boolean()
                  && TickField(runtime, "owner", "index").Number() == 1
                  && TickField(runtime, "successor", "index").Number() == 1
                  && Field(Field(runtime.Profile(), "refresh_core"), "samples").Number() == 2,
              "release and final status progress without another main or core read");
    }
    {
        NativeBoundary native;
        auto now = origin;
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "deadline", Source("function main(c) c.game.player.attack() end", TickGear::TenHz), 20);
        Step(native, runtime);
        now += std::chrono::milliseconds(20);
        Step(native, runtime);
        StatusIs(runtime, "deadline", "running", "time_limit");
        Check(native.desired.kind == ActionKind::Stop && native.actionActive,
              "a non-due deadline clears held input without interrupting the native animation");
        Step(native, runtime);
        Step(native, runtime);
        StatusIs(runtime, "deadline", "cancelled", "time_limit");
        Check(Field(runtime.CurrentStatus("deadline"), "control_released").Boolean()
                  && TickField(runtime, "deadline", "index").Number() == 1
                  && Field(Field(runtime.Profile(), "refresh_core"), "samples").Number() == 1,
              "deadline cancellation terminates on native release, without waiting for main or animation");
    }
    {
        NativeBoundary native;
        auto now = origin;
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "scene",
              Source(R"lua(function main(c)
  if c.tick.index==1 then c.game.player.move('right'); c.game.player.attack()
  else assert(c.game.world.scene_generation==2 and c.game.scene.map_id==50000)
       assert(c.game.player.status().input_action==nil) end
end)lua",
                     TickGear::TenHz));
        Step(native, runtime);
        now += std::chrono::milliseconds(1);
        ++native.state.sceneGeneration;
        Step(native, runtime);
        native.Complete();
        Step(native, runtime);
        Check(native.directions.empty() && native.desired.kind == ActionKind::Stop
                  && TickField(runtime, "scene", "index").Number() == 1
                  && Field(Field(runtime.Profile(), "refresh_core"), "samples").Number() == 1,
              "non-due same-map scene changes clear direction and action without refreshing Lua");
        now = origin + std::chrono::milliseconds(100);
        Step(native, runtime);
        Check(native.directions.empty() && native.requests.size() == 1 && native.delivered.size() == 1
                  && TickField(runtime, "scene", "index").Number() == 2,
              "the next due callback sees the new scene without replaying old input");
        StatusIs(runtime, "scene", "running");
    }
}

void Entry() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "wrapped", Source(R"lua(
local function main(c)
  assert(c.game == game and game.sleep == nil and game.tasks == nil and game.state == nil)
  assert(c.options.distance == 5 and c.route[1] == 50001 and c.scene.map_id == 50000)
  c.state.count = (c.state.count or 0) + 1
  assert(c.state.count == c.tick.index)
  assert(c.tick.time > 0 and c.tick.delta >= 0 and c.tick.scene_generation == 1)
  if c.tick.index == 3 then return {done=true} end
end
return {main=main, context={options={distance=5}, route={50001}, scene={
  instance_id='tick-contract',character_id=1,map_id=50000,scene_generation=1}}}
)lua"));
    Step(native, runtime);
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, "wrapped", "completed", "script_returned");
    Check(Field(runtime.CurrentStatus("wrapped"), "resumes").Number() == 3, "main must run exactly once per frame");
    Start(runtime, "raw", Source("function main(c) assert(c.options==nil); return 'done' end"));
    Step(native, runtime);
    StatusIs(runtime, "raw", "completed");
    std::string error;
    for (const auto& anchor :
         {"instance_id='other'", "character_id=2", "map_id=2", "scene_generation=2", "character_id='1'"}) {
        const std::string id = "bad-" + std::to_string(runtime.Statuses().Elements().size());
        Check(!runtime.Start(id, Source("return {main=function() end,context={scene={" + std::string(anchor) + "}}}"),
                             0, error)
                  && error.find("strategy_context_changed") != std::string::npos,
              "must validate initial CLI scene identity: " + error);
    }
    Check(!runtime.Start("missing", Source("return {}"), 0, error), "missing entry must fail at admission");
    Check(runtime.CurrentStatus("absent").Type() == Value::Kind::Null, "unknown session is null");
}

void SceneContinuity() {
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    native.terrains[50001] = Terrain(50001, 20);
    native.terrains[50002] = Terrain(50002, 30);
    TickRuntime runtime(native);
    Start(runtime, "route", Source(R"lua(
local maps, generations, xs = {50000,50001,50002,50002,50002}, {1,2,3,4,4}, {10,20,30,40,40}
local function main(c)
  local s, i = c.scene, c.tick.index
  assert(s.instance_id==c.game.world.instance_id and s.character_id==c.game.character.id)
  assert(s.map_id==maps[i] and s.map_id==c.game.world.map_id)
  assert(s.scene_generation==generations[i] and s.scene_generation==c.tick.scene_generation)
  assert(s.scene_generation==c.game.world.scene_generation)
  assert(s.terrain.status=='available' and s.terrain.source=='local-IMG-contract')
  assert(s.terrain.footholds[1].x1==xs[i] and s.terrain.ropes[1].x==xs[i]+50)
  assert(#s.terrain.portals==2 and s.terrain.portals[1].index==12)
  assert(s.terrain.portals[1].name=='same' and s.terrain.portals[1].x==xs[i]+10)
  assert(s.terrain.portals[1].target_map_id==maps[i] and s.terrain.portals[1].target_name=='same-target')
  assert(s.terrain.portals[1].script=='' and s.terrain.portals[2].name=='same')
  assert(s.terrain.portals[2].index==nil and s.terrain.portals[2].x==nil and s.terrain.portals[2].y==xs[i]+99)
  assert(s.terrain.navigation.marker==xs[i])
  assert(c.options.goal==50002 and c.route[2]==50001 and c.custom.label=='keep')
  c.state.calls=(c.state.calls or 0)+1
  assert(c.state.calls==i)
  if i==1 then c.state.self=c.state; c.state.route_index=2
  else
    assert(c.state.self==c.state and c.state.route_index==2)
    assert(c.state.previous.map_id==maps[i-1] and c.state.previous.scene_generation==generations[i-1])
    assert(c.state.previous.terrain.footholds[1].x1==xs[i-1])
    assert(c.state.previous.terrain.portals[1].x==xs[i-1]+10)
    if i==5 then assert(c.state.previous==s) else assert(c.state.previous~=s) end
  end
  c.state.previous=s
  if i==5 then return 'done' end
end
return {main=main,context={options={goal=50002},route={50000,50001,50002},custom={label='keep'},scene={
  instance_id='tick-contract',character_id=1,map_id=50000,scene_generation=1,
  terrain={status='available',source='stale-caller',footholds={{x1=-999}},ropes={}}}}}
)lua"));
    Check(native.queries["terrain"] == 0, "admission must not parse static resources before a stable consumer");
    Step(native, runtime);
    for (std::uint32_t map : {50001, 50002}) {
        native.state.mapId = map;
        ++native.state.sceneGeneration;
        Step(native, runtime);
        Step(native, runtime);
        StatusIs(runtime, "route", "running");
    }
    native.terrains[50002] = Terrain(50002, 40);
    ++native.state.sceneGeneration; // Same map re-entered, new local scene lifetime.
    Step(native, runtime);
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, "route", "completed", "script_returned");
    Check(native.queries["terrain"] == 4 && TickField(runtime, "route", "index").Number() == 5,
          "two map changes and same-map reentry must refresh terrain without restarting route state");
}

void SceneCadence() {
    using Clock = std::chrono::steady_clock;
    const auto origin = Clock::time_point(std::chrono::seconds(100));
    auto now = origin;
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    native.terrains[50001] = Terrain(50001, 20);
    TickRuntime runtime(native, [&] { return now; });
    const std::string body = R"lua(function main(c)
  assert(c.game.terrain==nil and c.game.scene.terrain==nil)
  assert(c.scene.map_id==c.game.world.map_id and c.scene.scene_generation==c.tick.scene_generation)
  assert(c.scene.terrain.status=='available')
  assert(c.scene.terrain.footholds[1].x1==(c.scene.map_id==50000 and 10 or 20))
  c.state.calls=(c.state.calls or 0)+1
  assert(c.state.calls==c.tick.index)
end)lua";
    Start(runtime, "slow",
          Source(body + R"lua(
local original=main
function main(c)
  original(c)
  if c.tick.index==1 then c.game.player.move('right'); c.game.player.attack() end
end)lua",
                 TickGear::TenHz));
    Start(runtime, "fast", Source(body, TickGear::TwentyHz));
    Step(native, runtime);
    Check(native.queries["terrain"] == 1 && native.requests.size() == 1,
          "all initial consumers must share one local static read");
    now += std::chrono::milliseconds(1);
    native.state.mapId = 50001;
    ++native.state.sceneGeneration;
    Step(native, runtime);
    Check(native.directions.empty() && native.releases == 1 && native.queries["terrain"] == 1,
          "a non-due transition must release old input without reading new terrain");
    native.state.ready = native.state.mapKnown = native.state.characterKnown = false;
    Step(native, runtime);
    native.state.ready = native.state.mapKnown = native.state.characterKnown = true;
    Step(native, runtime);
    Check(native.queries["terrain"] == 1 && TickField(runtime, "slow", "index").Number() == 1
              && TickField(runtime, "fast", "index").Number() == 1,
          "unready and non-due stable frames cannot invoke Lua or parse terrain");
    now = origin + std::chrono::milliseconds(50);
    Step(native, runtime);
    Check(native.queries["terrain"] == 2 && TickField(runtime, "fast", "index").Number() == 2
              && TickField(runtime, "slow", "index").Number() == 1,
          "the first stable due consumer must obtain the new local map");
    now = origin + std::chrono::milliseconds(100);
    Step(native, runtime);
    Start(runtime, "newcomer", Source(body));
    Step(native, runtime);
    Check(native.queries["terrain"] == 2 && native.requests.size() == 1 && native.delivered.size() == 1
              && native.directions.empty(),
          "later and newly admitted consumers share the current scene without replaying old input");
    Step(native, runtime, true); // An explicit host transition also invalidates an otherwise equal identity.
    Check(native.queries["terrain"] == 2 && TickField(runtime, "newcomer", "index").Number() == 1,
          "an explicit transition cannot read terrain or invoke its native-gear main");
    Step(native, runtime);
    Check(native.queries["terrain"] == 3 && native.requests.size() == 1
              && TickField(runtime, "newcomer", "index").Number() == 2,
          "the next stable consumer must replace a transition-invalidated scene without replay");
    runtime.CancelAll("explicit_cancel");
    Step(native, runtime);
}

void SceneHeldIntents() {
    using Clock = std::chrono::steady_clock;
    const auto origin = Clock::time_point(std::chrono::seconds(100));
    auto now = origin;
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    native.terrains[50001] = Terrain(50001, 20);
    TickRuntime runtime(native, [&] { return now; });
    Start(runtime, "scene-input",
          Source(R"lua(function main(c)
  local p, s = c.game.player, c.scene
  local status = p.status()
  assert(s.map_id==c.game.world.map_id and s.scene_generation==c.tick.scene_generation)
  assert(s.terrain.status=='available')
  c.state.calls=(c.state.calls or 0)+1
  if c.tick.index==1 then
    assert(s.map_id==50000 and s.terrain.footholds[1].x1==10)
    c.state.first=s
    p.move('up'); p.skill(1001004)
  else
    assert(c.state.calls==c.tick.index and s.map_id==50001 and s.terrain.footholds[1].x1==20)
    assert(c.state.first.map_id==50000 and c.state.first.scene_generation==1)
    assert(c.state.first.terrain.footholds[1].x1==10)
    if c.tick.index==2 then
      assert(status.input_action==nil and status.moving==nil)
      assert(status.busy==true and status.skill_id==1001004)
      p.move('left'); p.skill(1001005)
    elseif c.tick.index==3 then
      assert(status.input_skill_id==1001005 and status.skill_id==1001004)
      p.skill(nil); p.move(nil)
    else
      assert(status.input_action==nil and status.action==nil and status.busy==false)
      return 'done'
    end
  end
end)lua",
                 TickGear::TenHz));
    Step(native, runtime);
    now = origin + std::chrono::milliseconds(8);
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.active.skillId == 1001004,
          "the external native consumer must establish A before the scene changes");
    native.state.mapId = 50001;
    ++native.state.sceneGeneration;
    now = origin + std::chrono::milliseconds(16);
    Step(native, runtime);
    Check(native.desired.kind == ActionKind::Stop && native.directions.empty() && native.actionActive
              && native.active.skillId == 1001004 && native.queries["terrain"] == 1,
          "a non-due scene transition must withdraw input, not rewrite A or read terrain");
    now = origin + std::chrono::milliseconds(100);
    Step(native, runtime);
    Check(native.queries["terrain"] == 2 && native.desired.skillId == 1001005
              && native.directions == std::vector<std::string>{"left"} && native.active.skillId == 1001004,
          "new-map planning may hold B while native A remains independently busy");
    now = origin + std::chrono::milliseconds(108);
    Step(native, runtime);
    now = origin + std::chrono::milliseconds(200);
    Step(native, runtime);
    Check(native.desired.kind == ActionKind::Stop && native.directions.empty() && native.actionActive,
          "withdrawing new-map B must not interrupt native A");
    now = origin + std::chrono::milliseconds(208);
    Step(native, runtime);
    native.Complete(); // Only the native boundary decides that A has ended.
    now = origin + std::chrono::milliseconds(216);
    Step(native, runtime);
    now = origin + std::chrono::milliseconds(300);
    Step(native, runtime);
    Drain(native, runtime, "scene-input", "completed", "script_returned");
    Check(native.requests.size() == 2 && native.delivered.size() == 1
              && TickField(runtime, "scene-input", "index").Number() == 4,
          "scene refresh must preserve route state without replaying withdrawn B after A ends");
}

void SceneUnavailable() {
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    native.terrains[50001] = {"unavailable",
                              Value::Object({{"message", "IMG missing"},
                                             {"details", Value::Object({{"map_id", 50001}})},
                                             {"footholds", Value::Array({Value::Object({{"x1", -999}})})},
                                             {"ropes", Value::Array()}}),
                              "local_terrain_missing"};
    native.terrains[50002] = {"unsupported", {}, "local_reference_map"}; // No data map identity is required.
    native.terrains[50003] = {"error", Value::Object({{"message", "IMG unreadable"}}), "local_read_failed"};
    native.terrains[50004] = Terrain(99999, 90); // A resource result cannot relabel another map's geometry.
    native.terrains[50005] = {"ok", Value::Object({{"footholds", Value::Array()}, {"ropes", Value::Array()}}), {}};
    TickRuntime runtime(native);
    Start(runtime, "missing", Source(R"lua(function main(c)
  local s=c.scene
  assert(s.map_id==c.game.world.map_id and s.scene_generation==c.game.world.scene_generation)
  if s.map_id==50000 then assert(s.terrain.status=='available')
  else
    assert(s.terrain.footholds==nil and s.terrain.ropes==nil)
    assert(type(s.terrain.error)=='string' and #s.terrain.error>0)
    if s.map_id==50001 then
      assert(s.terrain.status=='unavailable' and s.terrain.error=='local_terrain_missing')
      assert(s.terrain.message=='IMG missing' and s.terrain.details.map_id==50001)
    elseif s.map_id==50002 then assert(s.terrain.status=='unsupported' and s.terrain.error=='local_reference_map')
    elseif s.map_id==50003 then assert(s.terrain.status=='error' and s.terrain.message=='IMG unreadable')
    else assert(s.terrain.status=='unavailable') end
  end
  c.state.calls=(c.state.calls or 0)+1
  assert(c.state.calls==c.tick.index)
end)lua"));
    Step(native, runtime);
    for (std::uint32_t map = 50001; map <= 50005; ++map) {
        native.state.mapId = map;
        ++native.state.sceneGeneration;
        Step(native, runtime);
        Step(native, runtime);
        Step(native, runtime); // Explicit failure remains visible; no per-tick retries.
        StatusIs(runtime, "missing", "running");
    }
    Check(native.queries["terrain"] == 6 && TickField(runtime, "missing", "index").Number() == 11,
          "unavailable/reference/error/mismatched results must stay explicit without caller fallback or retries");
    runtime.CancelAll("explicit_cancel");

    NativeBoundary unknown;
    unknown.state.mapKnown = false;
    unknown.terrains[50000] = Terrain(50000, 10);
    TickRuntime waiting(unknown);
    Start(waiting, "unknown-map", Source(R"lua(function main(c)
  if c.tick.index==1 then
    assert(c.scene.map_id==nil and c.game.world.map_id==nil)
    assert(c.scene.terrain.status=='unavailable' and c.scene.terrain.footholds==nil)
    c.state.waited=true
  else
    assert(c.state.waited and c.scene.map_id==50000 and c.scene.terrain.status=='available')
    return 'done'
  end
end)lua"));
    Step(unknown, waiting);
    Check(unknown.queries["terrain"] == 0, "an unknown current map cannot authorize reading a stale numeric map ID");
    unknown.state.mapKnown = true;
    Step(unknown, waiting);
    StatusIs(waiting, "unknown-map", "completed");
    Check(unknown.queries["terrain"] == 1, "a known current identity must replace the explicit unavailable scene");

    for (const auto& change : {"instance", "character"}) {
        NativeBoundary io;
        io.terrains[50000] = Terrain(50000, 10);
        io.terrains[50001] = Terrain(50001, 20);
        TickRuntime engine(io);
        Start(engine, change, Source("function main(c) assert(c.scene.terrain.status=='available') end"));
        Step(io, engine);
        if (std::string(change) == "instance")
            io.state.instanceId = "other";
        else
            io.state.character.id = 2;
        io.state.mapId = 50001;
        ++io.state.sceneGeneration;
        Step(io, engine);
        Step(io, engine);
        StatusIs(engine, change, "cancelled", std::string(change) + "_changed");
        Check(io.queries["terrain"] == 1 && TickField(engine, change, "index").Number() == 1,
              "scene refresh cannot turn an instance/character change into a continuing session");
    }
}

void SceneScript(const std::string& path) {
    std::ifstream input(path);
    Check(static_cast<bool>(input), "scene script input required");
    const std::string source{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    native.terrains[50001] = Terrain(50001, 20);
    TickRuntime runtime(native);
    Start(runtime, "script-scene", source);
    Step(native, runtime);
    Check(native.directions == std::vector<std::string>{"up"}, "script must begin its route in the first scene");
    native.state.mapId = 50001;
    ++native.state.sceneGeneration;
    Step(native, runtime);
    Check(native.directions.empty() && TickField(runtime, "script-scene", "index").Number() == 1,
          "scene transition cannot invoke main or retain the old portal input");
    Step(native, runtime);
    Drain(native, runtime, "script-scene", "completed", "script_returned");
    Check(native.queries["terrain"] == 2 && TickField(runtime, "script-scene", "index").Number() == 2,
          "compiled and direct entries must cross scenes in one unchanged native session");
}

void RemoteAttackDomain() {
    using namespace BeiDouBridge::NativeRemoteAttacks;

    struct RemoteBoundary final : NativeBoundary {
        Window window;
        bool installed = false;

        Observation ObserveDomain(const std::string& domain) const override {
            if (domain != "remote_attacks") return NativeBoundary::ObserveDomain(domain);
            ++queries[domain];
            return TickView(window, state, installed);
        }
    } native;

    TickRuntime runtime(native);
    const auto script = Source(R"lua(
function main(c)
  local i=c.tick.index
  if i==1 then return end
  local w=c.game.remote_attacks
  assert(w==game.remote_attacks)
  if i==2 then assert(w.status=='unsupported' and w.events==nil); return end
  if i==3 then assert(w.status=='unavailable' and w.events==nil); return end
  assert(w.status=='ok' and w.map_id==game.world.map_id and w.scene_generation==game.world.scene_generation)
  if i==4 then
    assert(#w.events==0 and w.first_seq==1 and w.last_seq==0)
  elseif i==5 then
    assert(w.first_seq==2 and w.last_seq==129 and #w.events==128)
    for j,event in ipairs(w.events) do assert(event.seq==j+1) end
    local e=w.events[1]
    assert(e.character_id==7 and e.age_ms==250 and e.parsed==true)
    local n=0; for k in pairs(e) do n=n+1 end; assert(n==4)
    assert(not pcall(function() e.seq=5 end))
    assert(w.events[128].character_id==nil and w.events[128].parsed==false)
    c.state.old=w
  else
    assert(w.map_id==50001 and w.scene_generation==2 and #w.events==0)
    assert(w.first_seq==130 and w.last_seq==129 and c.state.old.events[1].seq==2)
    return 'done'
  end
end
)lua");
    Start(runtime, "remote-a", script);
    Start(runtime, "remote-b", script);
    Step(native, runtime);
    Check(native.queries["remote_attacks"] == 0, "unused remote window must not be projected");
    Step(native, runtime);
    native.installed = true;
    Step(native, runtime);
    native.window.Bind(native.state.sceneGeneration);
    Step(native, runtime);
    Attack attack;
    attack.kind = Kind::Magic;
    attack.character = 7;
    attack.parsed = true;
    attack.skill = 2001004;
    attack.targets.push_back({9, {500}});
    native.state.observedAtMs = 1250;
    for (int i = 0; i < 128; ++i) native.window.Record(attack, 1000);
    const unsigned char incomplete[]{0xBC, 0};
    native.window.Record(Parse(incomplete, sizeof(incomplete)), 1100);
    Step(native, runtime);
    native.state.mapId = 50001;
    native.window.Bind(++native.state.sceneGeneration);
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, "remote-a", "completed", "script_returned");
    StatusIs(runtime, "remote-b", "completed", "script_returned");
    Check(native.queries["remote_attacks"] == 5, "both Lua sessions must share one remote window per reading frame");
}

void Domains() {
    RemoteAttackDomain();
    NativeBoundary native;
    native.terrains[50000] = Terrain(50000, 10);
    TickRuntime runtime(native);
    Step(native, runtime);
    Check(native.queries.empty(), "an unused tick engine cannot collect domains or burden the coroutine path");
    Start(runtime, "domains", Source(R"lua(
function main(c)
  local g=c.game
  assert(type(print)=="function" and type(pcall)=="function" and type(xpcall)=="function")
  assert(type(load)=="function" and type(loadfile)=="function" and type(dofile)=="function")
  assert(type(require)=="function" and type(package)=="table" and type(io)=="table" and type(os)=="table")
  assert(type(debug)=="table" and type(coroutine)=="table" and type(rawset)=="function")
  assert(type(setmetatable)=="function" and type(getmetatable)=="function")
  assert(g.character == g.character and g.inventory == g.inventory)
  assert(g.character.id==1 and g.character.hp==100 and g.character.buffs==nil)
  assert(g.character.buffs_available==false)
  assert(g.world.map_id==50000 and g.world.dead==nil and g.world.position.x==g.world.x)
  assert(g.scene.monsters[1].object_id==7 and #g.scene.monsters==1 and g.scene.npcs[1].id==99)
  assert(g.scene.players==nil and g.scene.drops==nil)
  assert(g.inventory.items[1].quantity==2 and g.quests.status=='unavailable')
  assert(g.quests.error=='quest_sample_missing' and g.chat.status=='unsupported')
  local n=0; for key,value in pairs(g.scene.monsters[1]) do n=n+1 end; assert(n>0)
  if c.tick.index==1 then c.state.old=g.world; assert(g.world.x==1)
  else assert(c.state.old.x==1 and g.world.x==2); return 'done' end
end
)lua"));
    native.queries.clear();
    native.state.x = 1;
    Step(native, runtime);
    for (const auto& name : {"character", "world", "scene", "inventory", "quests", "chat"})
        Check(native.queries[name] == 1, std::string("one sample per frame/access: ") + name);
    Check(native.queries["shop"] == 0, "unused low-frequency domains must not be collected");
    native.state.x = 2;
    Step(native, runtime);
    StatusIs(runtime, "domains", "completed");
    const auto finishedQueries = native.queries;
    Step(native, runtime);
    Check(native.queries == finishedQueries, "terminal sessions cannot retain per-frame observation work");
    Check(native.queries["inventory"] == 2 && native.queries["character"] == 2, "fresh frame invalidates domain cache");
    Start(runtime, "dead-facts", Source(R"lua(function main(c)
  local dead=c.game.world.dead
  if c.tick.index==1 then assert(dead==true)
  elseif c.tick.index==2 then assert(dead==false)
  elseif c.tick.index==3 then assert(dead==nil); return 'done' end
end)lua"));
    native.state.dead = Fact::True;
    Step(native, runtime);
    StatusIs(runtime, "dead-facts", "running");
    native.state.dead = Fact::False;
    Step(native, runtime);
    StatusIs(runtime, "dead-facts", "running");
    native.state.dead = Fact::Unknown;
    Step(native, runtime);
    StatusIs(runtime, "dead-facts", "completed", "script_returned");
    const std::vector<std::string> writes{"game.character.hp=0",
                                          "game.scene.monsters_complete=true",
                                          "game.scene.drops_complete=true",
                                          "game.scene.monsters[1].x=0",
                                          "game.scene.monsters[1]={}",
                                          "table.insert(game.scene.monsters,{})",
                                          "game.player.move=false",
                                          "c.game={}",
                                          "c.scene={}",
                                          "c.scene.map_id=0",
                                          "c.scene.terrain.status='available'",
                                          "c.scene.terrain.footholds[1].x1=0",
                                          "table.insert(c.scene.terrain.ropes,{})",
                                          "c.scene.terrain.portals[1].x=0",
                                          "table.insert(c.scene.terrain.portals,{})",
                                          "local f,t=pairs(c.scene); t.map_id=0",
                                          "c.tick.index=0",
                                          "local f,t=pairs(game.character); t.hp=0"};
    for (std::size_t index = 0; index < writes.size(); ++index) {
        const std::string id = "readonly-" + std::to_string(index);
        Start(runtime, id, Source("function main(c) " + writes[index] + " end"));
        Step(native, runtime);
        StatusIs(runtime, id, "cancelled", "script_error");
    }
}

void IndependentSlots() {
    SlotBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "slot-owner", Source(R"lua(function main(c)
      local p=c.game.player
      if c.tick.index==1 then
        assert(p.jump()); assert(p.skill(1001004)); assert(p.use_item(2000000)); assert(p.pickup())
        local s=p.status(); assert(s.input_action==nil)
        assert(s.slots.jump.input_action=='jump' and s.slots.attack.input_skill_id==1001004)
        assert(s.slots.item.input_item_id==2000000 and s.slots.pickup.input_action=='pickup')
      elseif c.tick.index==2 then
        assert(p.jump(false)); assert(p.use_item(nil))
      end
    end)lua"));
    Step(native, runtime);
    Check(native.intents[0].skillId == 1001004 && native.intents[1].kind == ActionKind::Jump
              && native.intents[2].itemId == 2000000 && native.intents[3].kind == ActionKind::Pickup,
          "independent drafts must all commit");
    auto status = runtime.CurrentStatus("slot-owner");
    auto slots = Field(Field(status, "player"), "slots");
    Check(Field(Field(slots, "attack"), "session_id").Text() == "slot-owner"
              && Field(Field(slots, "item"), "effect").Text() == "unknown",
          "external projection must preserve owner and unknown effect");
    Step(native, runtime);
    Check(native.intents[0].skillId == 1001004 && native.intents[1].kind == ActionKind::Stop
              && native.intents[2].kind == ActionKind::Stop && native.intents[3].kind == ActionKind::Pickup,
          "slot clear must not clear unrelated slots");
    runtime.Cancel("slot-owner", "cleanup");
    Check(Field(runtime.CurrentStatus("slot-owner"), "control_released").Boolean(),
          "slot owner must release all slots");

    SlotBoundary contested;
    TickRuntime shared(contested);
    Start(shared, "writer", Source("function main(c) if c.tick.index==1 then c.game.player.use_item(2000000) end end"));
    Start(shared, "other", Source("function main(c) if c.tick.index==1 then c.game.player.use_item(nil) end end"));
    Step(contested, shared);
    Check(contested.intents[2].itemId == 2000000, "foreign same-tick clear lost owner's draft");
    shared.Cancel("other", "cleanup");
    Check(contested.intents[2].itemId == 2000000, "foreign cancellation cleared another owner");
    shared.Cancel("writer", "cleanup");
    Check(contested.intents[2].kind == ActionKind::Stop, "owner cancellation did not clear item");

    // Movement protection is per axis and must not block the item slot.
    SlotBoundary movementNative;
    TickRuntime movementRuntime(movementNative);
    Start(movementRuntime, "movement-owner", Source(R"lua(function main(c)
      if c.tick.index==1 then assert(c.game.player.move('left', 'protected')) end
    end)lua"));
    Start(movementRuntime, "movement-contender", Source(R"lua(function main(c)
      if c.tick.index==1 then
        local ok, reason=c.game.player.move('right')
        assert(not ok and reason=='input_slot_protected')
        assert(c.game.player.move('up'))
        assert(c.game.player.use_item(2000000))
        assert(not c.tick.await_slot('move_x'))
      end
    end)lua"));
    Step(movementNative, movementRuntime);
    StatusIs(movementRuntime, "movement-owner", "running", "");
    StatusIs(movementRuntime, "movement-contender", "running", "");
    Check(movementNative.intents[2].itemId == 2000000, "movement protection blocked item");
    movementRuntime.Cancel("movement-owner", "cleanup");
    movementRuntime.Cancel("movement-contender", "cleanup");

    // A protected draft must block another session in the very same frame.
    SlotBoundary protectedNative;
    TickRuntime protectedRuntime(protectedNative);
    Start(protectedRuntime, "protected-owner", Source(R"lua(function main(c)
      if c.tick.index==1 then assert(c.game.player.use_item(2000000, 'protected')) end
    end)lua"));
    Start(protectedRuntime, "protected-contender", Source(R"lua(function main(c)
      if c.tick.index==1 then
        local ok, reason=c.game.player.use_item(2000001)
        assert(not ok and reason=='input_slot_protected')
        assert(c.game.player.jump())
      end
      if not c.tick.await_slot('item') then return end
      if c.tick.index>1 then assert(c.game.player.use_item(2000001)) end
    end)lua"));
    Step(protectedNative, protectedRuntime);
    Check(protectedNative.intents[2].itemId == 2000000 && protectedNative.intents[1].kind == ActionKind::Jump,
          "protected item must retain ownership without blocking jump");
    StatusIs(protectedRuntime, "protected-owner", "running", "");
    StatusIs(protectedRuntime, "protected-contender", "running", "");
    Step(protectedNative, protectedRuntime);
    Check(protectedNative.intents[2].itemId == 2000000, "waiting callback must not replace protected item");
    protectedRuntime.Cancel("protected-owner", "cleanup");
    Step(protectedNative, protectedRuntime);
    Check(protectedNative.intents[2].itemId == 2000001, "waiter must resume after owner release");
    protectedRuntime.Cancel("protected-contender", "cleanup");

    SlotBoundary transaction;
    TickRuntime exclusive(transaction);
    Start(exclusive, "busy", Source(R"lua(function main(c)
      if c.tick.index==1 then
        assert(c.game.player.attack())
        local ok, reason=c.game.player.auto_ap()
        assert(not ok and reason=='input_busy')
      end
    end)lua"));
    Step(transaction, exclusive);
    Check(transaction.intents[0].kind == ActionKind::Attack && transaction.intents[4].kind == ActionKind::Stop,
          "transaction must reject a same-frame competing draft without clearing it");
    exclusive.Cancel("busy", "cleanup");

    SlotBoundary rejecting;
    rejecting.rejectItem = true;
    rejecting.feedback[2].dispatched = true;
    rejecting.feedback[2].effect = "old_effect";
    rejecting.feedback[2].sessionId = "old-owner";
    TickRuntime isolated(rejecting);
    Start(
        isolated, "isolated",
        Source(
            "function main(c) if c.tick.index==1 then c.game.player.attack(); c.game.player.use_item(2000000) end end"));
    Step(rejecting, isolated);
    const auto rejected = Field(Field(isolated.CurrentStatus("isolated"), "player"), "slots");
    Check(rejecting.intents[0].kind == ActionKind::Attack && rejecting.intents[2].kind == ActionKind::Stop
              && Field(Field(rejected, "item"), "reason").Text() == "item_rejected"
              && Field(Field(rejected, "item"), "feedback_session_id").Text() == "isolated"
              && !Field(Field(rejected, "item"), "dispatched").Boolean()
              && Field(Field(rejected, "item"), "effect").Text() == "unknown",
          "rejected item must not clear attack or attribute stale success to its owner");
    isolated.Cancel("isolated", "cleanup");
}

void ProtectedMovementLifecycle() {
    for (const std::string boundary : {"cancel", "expiry", "scene", "native_refusal"}) {
        SlotBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        const bool otherAxis = boundary != "native_refusal";
        Start(runtime, "protector", Source(R"lua(function main(c)
          if c.tick.index==1 or c.tick.index==2 then assert(c.game.player.move('left', 'protected')) end
        end)lua"));
        Start(runtime, "waiter", Source(R"lua(function main(c)
          if not c.tick.await_slot('move_x') then return end
          assert(c.game.player.move('right'))
        end)lua"));
        if (otherAxis)
            Start(runtime, "other", Source(R"lua(function main(c)
          assert(c.tick.await_slot('move_y'))
          assert(c.game.player.move('up'))
          assert(c.game.player.use_item(2000000))
        end)lua"));
        const auto resumes = [&](const char* id) { return Field(runtime.CurrentStatus(id), "resumes").Number(); };
        const auto x = [&] {
            return Field(Field(Field(runtime.CurrentStatus("waiter"), "player"), "slots"), "move_x");
        };
        Step(native, runtime);
        Check(Field(x(), "protected").Boolean() && Field(x(), "session_id").Text() == "protector"
                  && Field(runtime.CurrentStatus("waiter"), "waiting_slot").Text() == "move_x",
              "waiter is suspended only on the protected X axis");
        if (otherAxis) {
            Check(native.directions == std::vector<std::string>({"left", "up"}) && native.intents[2].itemId == 2000000,
                  "Y and item remain active while X is protected");
        }
        now += std::chrono::milliseconds(600);
        Step(native, runtime);
        Check(resumes("waiter") == 1, "waiter does not consume more callbacks before release");
        if (boundary == "expiry") {
            now += std::chrono::milliseconds(400);
            Step(native, runtime);
        } else if (boundary == "scene") {
            ++native.state.sceneGeneration;
            Step(native, runtime, true);
        } else {
            native.rejectClear = boundary == "native_refusal";
            runtime.Cancel("protector", "explicit_cancel");
        }
        Check(Field(x(), "protection_releasing").Boolean(), "protected X drains at " + boundary);
        if (boundary != "scene" && otherAxis)
            Check(native.directions == std::vector<std::string>{"up"}, "only X is released at " + boundary);
        runtime.Tick(); // Deliberately do not advance the native key-up acknowledgement.
        Check(resumes("waiter") == 1, "waiter cannot run ahead of native release at " + boundary);
        if (boundary == "native_refusal") {
            Check(native.directions == std::vector<std::string>{"left"}, "refused release is still not acknowledged");
            native.rejectClear = false;
            runtime.Tick();
            Check(resumes("waiter") == 1, "accepting a queued key-up still does not acknowledge it");
        }
        Step(native, runtime);
        Check(resumes("waiter") == 2 && Field(x(), "session_id").Text() == "waiter"
                  && !Field(x(), "protection_releasing").Boolean(),
              "the waiter takes its slot only after native release at " + boundary);
    }
    for (const std::string ending : {"error('failed')", "while true do end", "return 'done'"}) {
        NativeBoundary native;
        TickRuntime runtime(native);
        Start(runtime, "discarded",
              "-- @tick.overrun skip\n-- @tick.budget_ms 8\nfunction main(c) "
              "assert(c.game.player.move('left', 'protected')); "
                  + ending + " end");
        Start(runtime, "next",
              Source("function main(c) assert(c.tick.await_slot('move_x')); "
                     "assert(c.game.player.move('right')) end"));
        Step(native, runtime);
        Check(native.directions == std::vector<std::string>{"right"}, "discarded protected move cannot block X");
        StatusIs(runtime, "next", "running");
    }
}

void ProtectedItemLifecycle() {
    const auto item = static_cast<std::size_t>(ActionSlot::Item);
    for (const std::string ending : {"expiry", "cancel", "reject", "scene", "error"}) {
        SlotBoundary native;
        native.itemSettled = false;
        native.rejectItem = ending == "reject";
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "protector",
              Source("function main(c)\n"
                     " if c.tick.index == 1 or (c.tick.index == 2 and '"
                     + ending
                     + "' == 'expiry') then "
                       "assert(c.game.player.use_item(2000000, 'protected')) end\n"
                       " if c.tick.index == 2 and '"
                     + ending
                     + "' == 'error' then error('broken') end\n"
                       "end"));
        Start(runtime, "consumer", Source(R"lua(function main(c)
          if not c.tick.await_slot('item') then return end
          assert(c.game.player.use_item(2000001))
        end)lua"));
        Start(runtime, "other", Source("function main(c) assert(c.game.player.jump()) end"));
        const auto resumes = [&](const char* id) { return Field(runtime.CurrentStatus(id), "resumes").Number(); };
        const auto protection = [&] {
            return Field(Field(Field(runtime.CurrentStatus("consumer"), "player"), "slots"), "item");
        };
        Step(native, runtime);
        Check(resumes("consumer") == 1 && resumes("other") == 1, "consumers reach their first callback");
        Check(Field(protection(), "protected").Boolean() == (ending != "reject"), "committed protection status");
        now += std::chrono::milliseconds(600);
        Step(native, runtime);
        if (ending == "expiry") now += std::chrono::milliseconds(400);
        if (ending == "cancel") runtime.Cancel("protector", "explicit_cancel");
        if (ending == "scene") ++native.state.sceneGeneration;
        Step(native, runtime, ending == "scene");
        Check(resumes("consumer") == 1 && resumes("other") >= 2, "only the dependent callback suspends: " + ending);
        Check(native.intents[item].kind == ActionKind::Stop && Field(protection(), "protection_releasing").Boolean(),
              "release drains even with no Lua consumer allowed to run: " + ending);
        Step(native, runtime);
        Check(resumes("consumer") == 1, "waiter must not wake before confirmed native release: " + ending);
        native.rejectItem = false;
        native.itemSettled = true;
        Step(native, runtime);
        Check(resumes("consumer") == 2 && native.intents[item].itemId == 2000001,
              "confirmed release wakes the waiter without replaying the old item: " + ending);
        Check(!Field(protection(), "protected").Boolean() && !Field(protection(), "protection_releasing").Boolean(),
              "ordinary successor has no inherited protection");
    }
    {
        SlotBoundary native;
        TickRuntime runtime(native);
        Start(runtime, "owner", Source(R"lua(function main(c)
          if c.tick.index == 1 then assert(c.game.player.use_item(2000000, 'protected')) end
        end)lua"));
        Start(runtime, "overskip",
              "-- @tick.gear 4\n-- @tick.overrun skip\n-- @tick.budget_ms 8\n"
              R"lua(function main(c)
          if c.tick.index == 1 then assert(not c.tick.await_slot('item')); while true do end end
          c.game.log('continued-after-discarded-wait')
        end)lua");
        Step(native, runtime);
        Check(Field(runtime.CurrentStatus("overskip"), "waiting_slot").Type() == Value::Kind::Null,
              "overrun cannot commit a wait");
        Step(native, runtime);
        Check(Field(runtime.CurrentStatus("overskip"), "resumes").Number() == 2
                  && native.intents[item].itemId == 2000000,
              "discarded wait cannot suspend a later callback");
    }
    for (const std::string ending : {"error('failed')", "while true do end", "return 'done'"}) {
        SlotBoundary native;
        TickRuntime runtime(native);
        Start(runtime, "discarded",
              "-- @tick.overrun skip\n-- @tick.budget_ms 8\nfunction main(c) "
              "assert(c.game.player.use_item(2000000, 'protected')); "
                  + ending + " end");
        Start(runtime, "next",
              Source("function main(c) assert(c.tick.await_slot('item')); "
                     "assert(c.game.player.use_item(2000001)) end"));
        Step(native, runtime);
        Check(native.intents[item].itemId == 2000001, "discarded protected intent must not block a later consumer");
        StatusIs(runtime, "next", "running");
    }
}

void SceneListCompleteness() {
    NativeBoundary native;
    TickRuntime runtime(native);
    native.state.monsters.clear();
    native.state.monstersComplete = Fact::True;
    native.state.dropsKnown = true;
    native.state.dropsComplete = Fact::False;
    Start(runtime, "scene-list-facts", Source(R"lua(function main(c)
  local scene = c.game.scene
  if c.tick.index == 1 then
    assert(#scene.monsters == 0 and scene.monsters_complete == true)
    assert(#scene.drops == 0 and scene.drops_complete == false)
  elseif c.tick.index == 2 then
    assert(scene.monsters == nil and scene.monsters_complete == false)
    assert(#scene.drops == 0 and scene.drops_complete == true)
  else
    assert(scene.monsters == nil and scene.monsters_complete == nil)
    assert(scene.drops == nil and scene.drops_complete == nil)
    return 'done'
  end
end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "scene-list-facts", "running");
    native.state.monstersKnown = false;
    native.state.monstersComplete = Fact::False;
    native.state.dropsComplete = Fact::True;
    Step(native, runtime);
    StatusIs(runtime, "scene-list-facts", "running");
    native.state.monstersComplete = Fact::Unknown;
    native.state.dropsKnown = false;
    native.state.dropsComplete = Fact::Unknown;
    Step(native, runtime);
    StatusIs(runtime, "scene-list-facts", "completed", "script_returned");
}

void MobHpFacts() {
    using BeiDouBridge::NativeMobHp;
    const NativeMobHp::Scene first{1, 2, 3, 4}, second{1, 2, 3, 5};
    NativeMobHp hp;
    hp.Bind(first);
    hp.Record(first, 100, 7, 0);
    hp.Record(second, 100, 7, 100);
    hp.Record(first, 100, 7, 101);
    Check(hp.Find(100, 7).sequence == 0, "zero, invalid and other-scene updates are not HP samples");
    hp.Record(first, 100, 7, 85);
    hp.Record(first, 100, 7, 85);
    hp.Record(first, 100, 7, 70);
    const auto observed = hp.Find(100, 7, 1);
    Check(observed.percent == 70 && observed.sequence == 2, "duplicate percentages do not increment");
    hp.Record(first, 100, 7, 0);
    hp.Record(first, 100, 7, 0);
    Check(hp.Find(100, 7).sequence == 0, "zero makes the visible sample unknown, not dead or stale");
    hp.Record(first, 100, 7, 70);
    Check(hp.Find(100, 7).sequence == 4, "the first valid sample after a clear cannot alias the earlier sample");
    Check(hp.Find(101, 7).sequence == 0 && hp.Find(100, 8).sequence == 0, "object identity must match both keys");
    hp.Prune(1);
    Check(hp.Find(100, 7).sequence == 4, "a present object retains its sample");
    hp.Prune(2);
    Check(hp.Find(100, 7).sequence == 0, "a departed object leaves no stale sample");
    hp.Record(first, 100, 7, 55);
    hp.Record(first, 100, 8, 50);
    Check(hp.Find(100, 7).sequence == 0 && hp.Find(100, 8).sequence == 1, "recycled addresses start a new series");
    hp.Bind(second);
    Check(hp.Find(100, 8).sequence == 0, "a scene change clears all HP samples");

    NativeBoundary native;
    auto& monster = native.state.monsters.front();
    monster.hpPercent = observed.percent;
    monster.hpSequence = observed.sequence;
    monster.attackRectKnown = true;
    monster.attackRect = {-12, -25, 18, 4};
    monster.templateFacts.canFly = Fact::False;
    monster.templateFacts.undead = Fact::False;
    native.state.character.magicOriginIsCaster = Fact::True;
    Monster peer;
    peer.objectId = 8;
    peer.templateId = monster.templateId;
    peer.templateKnown = true;
    peer.templateFacts = monster.templateFacts;
    native.state.monsters.push_back(peer);
    Monster flyer;
    flyer.objectId = 9;
    flyer.templateId = 2300100;
    flyer.templateKnown = true;
    flyer.templateFacts.canFly = Fact::True;
    flyer.templateFacts.undead = Fact::True;
    native.state.monsters.push_back(flyer);
    auto& broken = native.state.monsters.emplace_back();
    broken.templateKnown = true;
    broken.templateId = 1000001;
    broken.templateFacts.error = {"missing_file", 1000002};
    TickRuntime runtime(native);
    Start(runtime, "mob-hp", Source(R"lua(function main(c)
  local target, peer = c.game.scene.monsters[1], c.game.scene.monsters[2]
  assert(target.object_id == 7 and target.hp_percent == 70 and target.hp_sequence == 2)
  assert(target.hp_source == 'server_mob_hp')
  assert(peer.object_id == 8 and peer.template_id == target.template_id)
  assert(peer.hp_percent == nil and peer.hp_sequence == nil and peer.hp_source == nil)
  assert(peer.attack_rect == nil and target.attack_rect.top == -25 and target.attack_rect.right == 18)
  assert(target.can_fly == false and peer.can_fly == false)
  assert(c.game.scene.monsters[3].can_fly == true and c.game.scene.monsters[4].can_fly == nil)
  assert(target.undead == false and peer.undead == false)
  assert(c.game.scene.monsters[3].undead == true and c.game.scene.monsters[4].undead == nil)
  local broken = c.game.scene.monsters[4]
  assert(target.template_error == nil and broken.template_id == 1000001)
  assert(broken.template_error.code == 'missing_file' and broken.template_error.template_id == 1000002)
  assert(c.game.character.magic_origin_is_caster == true)
  assert(not pcall(c.game.attack_terrain, 2001004, '7', 'right'))
  assert(not pcall(c.game.attack_terrain, 2001004, 7, 'up'))
  assert(c.game.attack_terrain(2001004, 7, 'left') == false)
  assert(c.game.attack_terrain(2001004, 7, 'right') == true)
  assert(c.game.attack_terrain(2001004, 8, 'right') == nil)
  assert(not pcall(c.game.attack_terrain, 3001005, 7, 'right', '420'))
  assert(not pcall(c.game.attack_terrain, 3001005, 7, 'right', 0))
  assert(c.game.attack_terrain(3001005, 7, 'right', 420) == true)
  assert(c.game.attack_terrain(3001005, 7, 'right') == nil)
  assert(c.game.attack_terrain(2301005, 7, 'left') == false)
  assert(c.game.attack_terrain(3111006, 7, 'right', 420) == true)
  assert(c.game.attack_terrain(3111006, 7, 'left', 420) == false)
  assert(c.game.attack_terrain(3111006, 7, 'right', 420) == nil) -- only one ray left
  assert(c.game.attack_terrain(2301005, 7, 'right') == true)
  assert(c.game.attack_terrain(2001004, 7, 'right') == nil)
  return 'done'
end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "mob-hp", "completed", "script_returned");
    Check(native.queries["attack_terrain"] == 9 && native.intentCalls == 0 && native.heldCalls == 0,
          "only bounded read-only queries reach the adapter; each bow query with a range consumes two slots");

    native.state.character.attackProfile = {true, 1492000, "gun", 9, 4};
    Start(runtime, "gun-terrain", Source(R"lua(function main(c)
  local profile = c.game.character.attack_profile
  assert(profile.weapon_id == 1492000 and profile.family == 'gun' and profile.action_set == 9 and profile.move_action == 4)
  for i = 1, 4 do assert(c.game.attack_terrain(5001003, 7, 'right', 215) == true) end
  assert(c.game.attack_terrain(5001003, 7, 'right', 215) == nil)
  assert(c.game.attack_terrain(2001004, 7, 'left') == nil)
  return 'done'
end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "gun-terrain", "completed", "script_returned");
    Check(native.queries["attack_terrain"] == 13 && native.intentCalls == 0 && native.heldCalls == 0,
          "four Double Fire queries consume all twelve rays without issuing an attack");

    Start(runtime, "ordinary-terrain", Source(R"lua(function main(c)
  local terrain = c.game.attack_terrain
  assert(not pcall(terrain, 0, 7, 'right'))
  assert(not pcall(terrain, 0, 7, 'right', 0))
  assert(not pcall(terrain, -1, 7, 'right', 200))
  assert(not pcall(terrain, 0, 0, 'right', 200))
  assert(terrain(0, 7, 'left', 200) == false)
  assert(terrain(0, 7, 'right', 200) == true)
  assert(terrain(0, 7, 'right', 215) == nil)
  assert(terrain(0, 7, 'right', 200) == true)
  assert(terrain(2001004, 7, 'right') == nil)
  return 'done'
end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "ordinary-terrain", "completed", "script_returned");
    Check(native.queries["attack_terrain"] == 17 && native.intentCalls == 0 && native.heldCalls == 0,
          "ordinary shots require a range and reserve three rays even when the adapter cannot verify the shot");
}

void Draft() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "draft", Source(R"lua(
function main(c)
  local p=c.game.player
  local public=p.status()
  assert(public.input_settled==nil and public.control_released==nil and p.clear_action==nil)
  for key in pairs(public) do assert(key~='input_settled' and key~='control_released') end
  if c.tick.index==1 then
    p.move('left'); p.move('right'); p.move('left'); p.move('right')
    assert(p.attack()); assert(p.status().input_action=='attack')
    assert(p.skill(1001004))
    local s=p.status(); assert(s.input_action=='skill' and s.input_skill_id==1001004 and s.skill_id==nil)
    assert(p.skill(1001005))
    s=p.status(); assert(s.input_action=='skill' and s.input_skill_id==1001005)
    assert(p.attack())
    s=p.status(); assert(s.input_action=='attack' and s.action==nil and s.busy==false)
    assert(s.pending_action==nil and s.input_item_id==nil)
    c.game.log('draft complete')
  elseif c.tick.index==2 then p.move('right'); assert(p.attack())
  elseif c.tick.index==3 then
    assert(p.skill(nil))
    local s=p.status(); assert(s.input_action==nil and s.action=='attack' and s.moving=='right')
  elseif c.tick.index==4 then p.move(nil)
  elseif c.tick.index==5 then
    p.move('left'); p.attack(); assert(p.stop()); assert(p.status().input_action==nil)
  elseif c.tick.index==6 then return 'done' end
end
)lua"));
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests[0].kind == ActionKind::Attack,
          "only the final action draft reaches the native intent boundary");
    Check(native.changes.size() == 1 && native.directions == std::vector<std::string>{"right"},
          "only the final directional draft is submitted");
    Check(native.events.front() == "logs", "native effects follow completion of the Lua entry");
    Step(native, runtime);
    Check(native.intentCalls == 1 && native.changes.size() == 1, "same-value drafts must not resend native input");
    Step(native, runtime);
    Check(native.desired.kind == ActionKind::Stop && native.directions == std::vector<std::string>{"right"}
              && native.actionActive,
          "skill(nil) removes the held action, preserving direction and already-started animation");
    Step(native, runtime);
    Check(native.directions.empty(), "move(nil) clears persistent direction");
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.releases == 1 && native.directions.empty(),
          "stop discards earlier action and movement drafts without extra native edges");
    Drain(native, runtime, "draft", "completed");
    Check(native.actionActive, "script completion must not interrupt native animation");
}

void HeldIntents() {
    struct InputCase {
        const char* command;
        const char* name;
        ActionKind kind;
        std::uint32_t skillId;
        std::uint32_t itemId;
    };

    for (const auto& input : {InputCase{"jump()", "jump", ActionKind::Jump, 0, 0},
                              InputCase{"attack()", "attack", ActionKind::Attack, 0, 0},
                              InputCase{"pickup()", "pickup", ActionKind::Pickup, 0, 0},
                              InputCase{"skill(1001004)", "skill", ActionKind::Attack, 1001004, 0},
                              InputCase{"skill(1)", "skill", ActionKind::Attack, 1, 0},
                              InputCase{"skill(2147483647)", "skill", ActionKind::Attack, 2147483647, 0},
                              InputCase{"use_item(2000000)", "use_item", ActionKind::UseItem, 0, 2000000}}) {
        NativeBoundary native;
        TickRuntime runtime(native);
        Start(runtime, "hold",
              Source("function main(c) local p=c.game.player; if c.tick.index==1 then "
                     "p.move('right'); assert(p."
                     + std::string(input.command) + ") elseif c.tick.index==3 then assert(p." + input.command
                     + ") elseif c.tick.index==8 then assert(p."
                     + std::string(input.kind == ActionKind::Jump      ? "jump(false)"
                                   : input.kind == ActionKind::Pickup  ? "pickup(false)"
                                   : input.kind == ActionKind::UseItem ? "use_item(nil)"
                                                                       : "skill(nil)")
                     + ") "
                       "elseif c.tick.index==9 then return 'done' end end"));
        Step(native, runtime);
        Check(native.requests.size() == 1 && native.desired.kind == input.kind
                  && native.desired.skillId == input.skillId && native.desired.itemId == input.itemId,
              std::string("one setting must establish held ") + input.name);
        const auto submitted = Field(runtime.CurrentStatus("hold"), "player");
        Check(Field(submitted, "input_action").Text() == input.name && Field(submitted, "phase").Text() == "idle"
                  && !Field(submitted, "busy").Boolean(),
              "held input is independent of an idle native action phase");
        for (const auto& projection : {submitted, Field(runtime.Statuses().Elements().front(), "player")})
            for (const auto& member : projection.Members())
                Check(member.first != "input_settled" && member.first != "control_released",
                      "both bridge player projections must omit internal input/release handshakes");
        Step(native, runtime);
        Step(native, runtime);
        const auto status = Field(runtime.CurrentStatus("hold"), "player");
        Check(Field(status, "input_action").Text() == input.name && Field(status, "action").Text() == input.name
                  && native.actionActive,
              "held input and the independently started native action must both be observable");
        if (input.skillId != 0)
            Check(Field(status, "skill_id").Number() == input.skillId
                      && Field(status, "input_skill_id").Number() == input.skillId,
                  "actual and held skill metadata must be independently projected");
        if (input.itemId != 0)
            Check(Field(status, "item_id").Number() == input.itemId
                      && Field(status, "input_item_id").Number() == input.itemId,
                  "actual and held item metadata must be independently projected");
        native.Complete();
        for (int i = 0; i < 4; ++i) Step(native, runtime);
        Check(native.intentCalls == 1 && native.requests.size() == 1 && native.delivered.size() == 1
                  && native.desired.kind == input.kind,
              "holding or repeating the same Lua command must not replay native updates after animation completion");
        Check(native.directions == std::vector<std::string>{"right"} && native.changes.size() == 1,
              "pickup and item input, like attack and jump, must not pause persistent direction");
        const auto idle = Field(runtime.CurrentStatus("hold"), "player");
        Check(Field(idle, "input_action").Text() == input.name && Field(idle, "action").Type() == Value::Kind::Null
                  && !Field(idle, "busy").Boolean() && Field(idle, "phase").Text() == "idle",
              "held input cannot manufacture a busy native phase after actual animation completion");
        Step(native, runtime);
        Check(native.desired.kind == ActionKind::Stop && native.intentCalls == 2 && !native.ActionIntentSettled()
                  && native.directions == std::vector<std::string>{"right"},
              "skill(nil) must withdraw every action kind while preserving direction, before release is confirmed");
        Step(native, runtime);
        StatusIs(runtime, "hold", "running");
        Check(native.intentCalls == 2 && !Field(runtime.CurrentStatus("hold"), "control_released").Boolean(),
              "same nil must not repeat native release, and done must wait on its original native fence");
        Drain(native, runtime, "hold", "completed", "script_returned");
        Check(native.directions.empty() && native.delivered.size() == 1,
              "completion must release direction without replaying withdrawn input");
    }
    NativeBoundary noAnimation;
    noAnimation.startsAnimation = false;
    TickRuntime runtime(noAnimation);
    Start(runtime, "no-animation", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then assert(p.skill(1001004))
  elseif c.tick.index>=3 then
    local s=p.status()
    assert(s.input_action=='skill' and s.input_skill_id==1001004 and s.action==nil)
    assert(s.dispatched and s.busy==false and s.phase=='idle')
  end
end)lua"));
    for (int i = 0; i < 8; ++i) Step(noAnimation, runtime);
    Check(noAnimation.intentCalls == 1 && noAnimation.delivered.size() == 1,
          "a skill consumed without starting animation must not be reissued by Runtime while held");
    runtime.Cancel("no-animation", "explicit_cancel");
    Drain(noAnimation, runtime, "no-animation", "cancelled");
}

void Actions() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "actions", Source(R"lua(
function main(c)
  local p=c.game.player; local i=c.tick.index
  if i==1 then p.move('right'); assert(p.skill(1001004))
  elseif i==2 then
    assert(p.skill(2001004))
    local s=p.status()
    assert(s.input_action=='skill' and s.input_skill_id==2001004 and s.input_item_id==nil)
    assert(s.action=='skill' and s.skill_id==1001004 and s.item_id==nil and s.busy==true)
    assert(s.pending_action==nil)
  elseif i==3 then
    assert(c.game.character.action_idle==nil)
    assert(p.skill(2001004)); assert(p.skill(nil))
    local s=p.status(); assert(s.input_action==nil and s.input_item_id==nil and s.action=='skill' and s.busy==true)
    assert(s.moving=='right')
  elseif i==4 then assert(p.skill(3001004)); assert(p.attack())
  elseif i==5 then
    local s=p.status(); assert(s.action=='attack' and s.input_action=='attack' and s.skill_id==nil)
    assert(s.moving=='right')
  elseif i==6 then
    assert(p.stop()); local s=p.status(); assert(s.input_action==nil and s.action=='attack')
  elseif i==7 then return 'done' end
end
)lua"));
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, "actions", "running");
    Check(native.requests.size() == 2 && native.delivered.size() == 1 && native.ActiveAction()->skillId == 1001004
              && native.desired.skillId == 2001004,
          "busy A must accept B as held input while keeping A's actual metadata");
    native.state.actionIdle = Fact::Unknown;
    Step(native, runtime);
    Check(native.actionActive && native.desired.kind == ActionKind::Stop,
          "clearing B must not interrupt A or leave deferred B armed");
    Step(native, runtime);
    Check(native.requests.size() == 3 && native.desired.kind == ActionKind::Attack
              && native.ActiveAction()->skillId == 1001004,
          "the last draft C replaces B without replacing the native A animation");
    native.Complete();
    Step(native, runtime);
    Check(native.delivered.size() == 2 && native.delivered.back().kind == ActionKind::Attack
              && native.directions == std::vector<std::string>{"right"} && native.changes.size() == 1,
          "after A finishes only current C may start; withdrawn B must never be replayed");
    Drain(native, runtime, "actions", "completed", "script_returned");
    Check(native.actionActive && native.desired.kind == ActionKind::Stop && native.directions.empty(),
          "stop clears direction and held action without interrupting C or waiting for animation");

    NativeBoundary replaced;
    TickRuntime replacing(replaced);
    Start(replacing, "replace", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then assert(p.attack())
  elseif c.tick.index==2 then assert(p.skill(2001004))
  elseif c.tick.index==3 then assert(p.skill(1001004)) end
end)lua"));
    Step(replaced, replacing);
    Step(replaced, replacing);
    Step(replaced, replacing);
    Check(replaced.ActiveAction()->skillId == 0 && replaced.desired.skillId == 1001004,
          "direct B-to-C replacement must leave actual A unchanged");
    replaced.Complete();
    Step(replaced, replacing);
    Check(replaced.delivered.size() == 2 && replaced.delivered.back().skillId == 1001004,
          "directly replaced B must never be dispatched when A finishes");
    replacing.Cancel("replace", "explicit_cancel");
    Drain(replaced, replacing, "replace", "cancelled");

    NativeBoundary unsupported;
    unsupported.supportsSkills = unsupported.supportsItems = unsupported.supportsReturnScroll = false;
    TickRuntime other(unsupported);
    Start(other, "unsupported", Source(R"lua(function main(c)
  local p=c.game.player
  assert(p.attack())
  local ok,r=p.skill(1001004); assert(not ok and r=='unsupported')
  ok,r=p.use_item(2000000); assert(not ok and r=='unsupported')
  ok,r=p.return_scroll(2030004); assert(not ok and (r=='unsupported' or r=='input_busy'))
  assert(p.status().input_action=='attack')
  ok,r=p.skill(nil); assert(ok and r==nil and p.status().input_action==nil)
  return 'done'
end)lua"));
    Step(unsupported, other);
    StatusIs(other, "unsupported", "completed");
    Check(unsupported.requests.empty(), "unsupported inputs have no native side effects");
    for (const auto& bad : {"p.move('LEFT')",
                            "p.move(1)",
                            "p.skill()",
                            "p.skill(nil, 1)",
                            "p.skill(1, nil)",
                            "p.skill(0)",
                            "p.skill(-1)",
                            "p.skill(2147483648)",
                            "p.skill(1.5)",
                            "p.skill('1')",
                            "p.skill(false)",
                            "p.skill({})",
                            "p.use_item()",

                            "p.use_item(2147483648)",
                            "p.return_scroll(nil)",
                            "p.return_scroll(2147483648)",
                            "p.jump(1)",
                            "p.revive(1)",
                            "p.stop(1)",
                            "p.stop(nil)",
                            "p.stop('all')",
                            "p.stop('owned', 1)"}) {
        const auto id = "invalid-" + std::to_string(other.Statuses().Elements().size());
        Start(other, id, Source("function main(c) local p=c.game.player; " + std::string(bad) + " end"));
        Step(unsupported, other);
        StatusIs(other, id, "cancelled", "script_error");
    }
}

void ReviveAction() {
    NativeBoundary native;
    native.state.character.values[6] = 0;
    native.state.dead = Fact::True;
    TickRuntime runtime(native);
    Start(runtime, "revive", Source(R"lua(
function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    local ok,r=p.revive(); assert(ok and r==nil)
    local s=p.status(); assert(s.input_action=='revive' and s.effect=='unknown' and not s.dispatched)
    for _,name in ipairs(s.held) do assert(name~='revive') end
  elseif c.tick.index==2 then
    local ok,r=p.revive(); assert(ok and r=='already_requested')
    assert(p.status().input_action=='revive' and p.status().dispatched and p.status().effect=='unknown')
  elseif c.tick.index==3 then
    local ok,r=p.revive(); assert(not ok and r=='already_alive')
  elseif c.tick.index==4 then
    local ok,r=p.revive(); assert(not ok and r=='input_busy')
  elseif c.tick.index==5 then
    local ok,r=p.revive(); assert(ok and r==nil)
  elseif c.tick.index==6 then
    local ok,r=p.revive(); assert(ok and r=='already_requested')
    return 'done'
  end
end
)lua"));
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests.front().kind == ActionKind::Revive,
          "a dead character must admit one native revive intent");
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.delivered.front().kind == ActionKind::Revive && !native.actionActive,
          "revive dispatch is a one-shot request, not a held animation");
    native.state.character.values[6] = 100;
    native.state.dead = Fact::False;
    Step(native, runtime);
    native.state.character.values[6] = 0;
    native.state.dead = Fact::True;
    Step(native, runtime);
    Step(native, runtime);
    Step(native, runtime);
    Drain(native, runtime, "revive", "completed");
    Check(std::count_if(native.delivered.begin(), native.delivered.end(),
                        [](const auto& action) { return action.kind == ActionKind::Revive; })
              == 2,
          "two distinct deaths in one session must each dispatch once");

    NativeBoundary alive;
    TickRuntime aliveRuntime(alive);
    Start(aliveRuntime, "revive-alive", Source(R"lua(function main(c)
  local ok,reason=c.game.player.revive()
  assert(not ok and reason=='already_alive')
  assert(c.game.player.status().input_action==nil)
  return 'done'
end)lua"));
    Step(alive, aliveRuntime);
    StatusIs(aliveRuntime, "revive-alive", "completed");
    Check(alive.requests.empty(), "already-alive revive must have no native request");

    NativeBoundary unknown;
    unknown.state.character.known[6] = false;
    TickRuntime unknownRuntime(unknown);
    Start(unknownRuntime, "revive-unknown", Source(R"lua(function main(c)
  local ok,reason=c.game.player.revive()
  assert(not ok and reason=='character_unavailable')
  return 'done'
end)lua"));
    Step(unknown, unknownRuntime);
    StatusIs(unknownRuntime, "revive-unknown", "completed");
    Check(unknown.requests.empty(), "unknown HP must not dispatch revive");

    NativeBoundary unavailable;
    unavailable.state.character.values[6] = 0;
    unavailable.state.reviveRequestable = Fact::False;
    TickRuntime unavailableRuntime(unavailable);
    Start(unavailableRuntime, "revive-unavailable", Source(R"lua(function main(c)
  local ok,reason=c.game.player.revive()
  assert(not ok and reason=='revive_not_requestable')
  return 'done'
end)lua"));
    Step(unavailable, unavailableRuntime);
    StatusIs(unavailableRuntime, "revive-unavailable", "completed");
    Check(unavailable.requests.empty(), "known-unrequestable revive must not dispatch");
}

void ReturnScrollAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "return-scroll", Source(R"lua(
function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    local ok,reason=p.return_scroll(2030004); assert(ok and reason==nil)
    local status=p.status()
    assert(status.input_action=='return_scroll' and status.input_item_id==2030004 and not status.dispatched)
    for _,name in ipairs(status.held) do assert(name~='return_scroll') end
  elseif c.tick.index==2 then
    local ok,reason=p.return_scroll(2030004); assert(ok and reason=='already_requested')
    local status=p.status()
    assert(status.input_action=='return_scroll' and status.input_item_id==2030004 and status.dispatched)
  elseif c.tick.index==3 then
    local ok,reason=p.return_scroll(2030004); assert(ok and reason=='already_requested')
    return 'done'
  end
end
)lua"));
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests.front().kind == ActionKind::ReturnScroll
              && native.requests.front().itemId == 2030004,
          "return scroll must admit one native item request");
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.delivered.front().kind == ActionKind::ReturnScroll
              && !native.actionActive,
          "return scroll dispatch must not become a held animation");
    Step(native, runtime);
    Drain(native, runtime, "return-scroll", "completed");
    Check(native.requests.size() == 1 && native.delivered.size() == 1,
          "same-session return scroll calls replayed the one-shot request");
}

void AutoApAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "auto-ap", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    assert(p.auto_ap()); assert(p.auto_ap()); assert(p.stop())
  elseif c.tick.index==2 then
    local ok, reason=p.auto_ap(); assert(ok and reason==nil)
  elseif c.tick.index==3 then
    local ok, reason=p.auto_ap(); assert(ok and reason==nil)
    p.stop()
  else
    local ok, reason=p.auto_ap(); assert(ok or reason=='input_busy')
  end
end)lua"));
    Step(native, runtime);
    Check(native.requests.empty(), "overwritten auto ap draft must not dispatch");
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests[0].kind == ActionKind::AutoAp,
          "auto ap must be admitted once");
    Check(native.requests[0].autoApInstanceId == "tick-contract" && native.requests[0].autoApCharacterId == 1
              && native.requests[0].autoApSceneGeneration == 1,
          "auto ap must bind the current runtime identity");
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.requests.size() == 1, "same held request must not replay auto ap");
    Step(native, runtime);
    Check(native.requests.size() == 1, "auto ap must wait for the previous release fence");
    Step(native, runtime);
    Check(native.requests.size() == 2, "a released resident session may request auto ap again");
    runtime.Cancel("auto-ap", "explicit_cancel");
    Drain(native, runtime, "auto-ap", "cancelled");
    Check(native.delivered.size() == 1, "cancellation must not replay or retract dispatched auto ap");

    NativeBoundary rejected;
    rejected.rejectAutoAp = true;
    TickRuntime other(rejected);
    Start(other, "rejected", Source(R"lua(function main(c)
  local ok, reason=c.game.player.auto_ap(); assert(ok or reason=='input_busy')
end)lua"));
    Step(rejected, other);
    Check(rejected.requests.empty(), "rejected auto ap must not be admitted");
    rejected.rejectAutoAp = false;
    Step(rejected, other);
    Check(rejected.requests.empty(), "rejected action must wait for its release fence");
    Step(rejected, other);
    Check(rejected.requests.size() == 1, "rejection must allow a fresh request after release");
    other.Cancel("rejected", "explicit_cancel");
    Drain(rejected, other, "rejected", "cancelled");
}

void SkillUpAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "skill-up", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    local ok, reason=p.skill_up(1001004); assert(ok and reason==nil)
    local status=p.status(); assert(status.input_action=='skill_up' and status.input_skill_id==1001004)
  elseif c.tick.index==2 then
    local ok, reason=p.skill_up(1001004); assert(ok and reason==nil)
  else
    p.stop()
  end
end)lua"));
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests[0].kind == ActionKind::SkillUp
              && native.requests[0].skillId == 1001004,
          "skill up must bind one positive skill id");
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.requests.size() == 1, "same held skill-up request must never replay");
    Step(native, runtime);
    runtime.Cancel("skill-up", "explicit_cancel");
    Drain(native, runtime, "skill-up", "cancelled");
    Check(native.delivered.size() == 1, "clearing skill up must not replay it");
}

void PetPotionAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "potion", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    assert(not pcall(p.set_pet_potion,'hp',2120000,0))
    assert(not pcall(p.set_pet_potion,'mp',2000003,2000003))
    assert(not pcall(p.set_pet_potion,'other',2000003,0))
    assert(p.set_pet_potion('mp',2000003,2010003))
    local slot=p.status().slots.transaction
    assert(slot.input_action=='set_pet_potion' and slot.input_item_id==2000003)
    assert(not p.use_item(2000000))
  elseif c.tick.index==2 then
    assert(p.status().slots.transaction.dispatched)
    assert(not p.set_pet_potion('hp',2000000,0))
  else return 'done' end
end)lua"));
    Step(native, runtime);
    Step(native, runtime);
    Step(native, runtime);
    Drain(native, runtime, "potion", "completed");
    Check(native.requests.size() == 1 && native.delivered.size() == 1
              && native.requests[0].kind == ActionKind::SetPetPotion && native.requests[0].potionMp
              && native.requests[0].itemId == 2000003 && native.requests[0].previousPotion == 2010003,
          "potion must be one isolated, non-repeating transaction");
}

void ShopTradeAction() {
    class ShopBoundary final : public NativeBoundary {
    public:
        bool Supports(ActionKind kind) const override { return kind != ActionKind::ShopTrade || supported; }

        bool SetActionIntent(ActionSlot slot, const Action& action, std::string& error) override {
            Check(slot == ActionSlot::Transaction, "shop request escaped the transaction slot");
            if (refuse && action.kind == ActionKind::ShopTrade) {
                error = "shop_changed";
                return false;
            }
            return NativeBoundary::SetActionIntent(slot, action, error);
        }

        // The shop input has no key-up delay. A clear is visible to the next tick.
        bool ActionIntentSettled(ActionSlot) const override { return !armed; }

        bool refuse = false, supported = true;
    } native;

    TickRuntime runtime(native);
    Start(runtime, "shop", Source(R"lua(
local buy={kind='shop_buy',window_ref='0x123:0x0:0x12',npc_id=1011100,item_id=2060000,
           index=0,buy_tab_index=1,unit_price=1,count=1000}
local sale={kind='shop_sell',window_ref=buy.window_ref,npc_id=1011100,item_id=4000000,
            slot=3,max_proceeds=0xffffffff,count=200}
local gear={kind='shop_sell_equipment',window_ref=buy.window_ref,npc_id=1011100,item_id=1002008,
            slot=2,count=1,max_proceeds=4000,subject_fingerprint=('a'):rep(32),
            dominator_slot=-1,dominator_fingerprint=('b'):rep(32)}
local incompatible={kind='shop_sell_incompatible',window_ref=buy.window_ref,npc_id=1011100,item_id=1002121,
                    slot=5,count=1,max_proceeds=6000,subject_fingerprint=('c'):rep(32)}
local chair={kind='shop_sell',window_ref=buy.window_ref,npc_id=1011100,item_id=3010019,
             slot=7,count=1,max_proceeds=1}
local stars={kind='shop_sell_ammo_group',window_ref=buy.window_ref,npc_id=1011100,item_id=2070006,
             slot=9,count=1200,max_proceeds=20001}
local bullets={kind='shop_sell_ammo_group',window_ref=buy.window_ref,npc_id=1011100,item_id=2330000,
               slot=10,count=1,max_proceeds=500}
local arrows={kind='shop_sell',window_ref=buy.window_ref,npc_id=1011100,item_id=2060000,
              slot=11,count=2000,max_proceeds=5000}
function main(c)
  local p,n=c.game.player,c.tick.index
  local function submit(order)
    assert(p.shop_trade(order))
    local s=p.status()
    local t=s.slots.transaction
    assert(t.input_action=='shop_trade' and t.input_item_id==order.item_id and t.session_id=='shop')
    assert(t.feedback_session_id==nil and t.shop_quote==nil and not t.dispatched and not s.dispatched)
    assert(t.effect=='unknown' and #s.held==0 and s.action==nil)
    local ok,why=p.shop_trade(order)
    assert(not ok and why=='input_busy' and not p.move('right') and not p.use_item(2000000))
  end
  local t=p.status().slots.transaction
  if n==1 then
    assert(not pcall(p.shop_trade) and not pcall(p.shop_trade, buy, nil))
    assert(not pcall(p.shop_trade, setmetatable({}, {__index=buy})))
    local function invalid(op, field, value)
      local bad={}; for k,v in pairs(op) do bad[k]=v end; bad[field]=value
      assert(not pcall(p.shop_trade,bad),tostring(field))
    end
    for _,op in ipairs{buy,sale,gear,incompatible,chair,stars,bullets,arrows} do
      for field in pairs(op) do invalid(op,field,nil) end
      invalid(op,'extra',true); invalid(op,1,true); invalid(op,'count',0)
      invalid(op,'window_ref',''); invalid(op,'window_ref','x\0y'); invalid(op,'window_ref',42)
      invalid(op,'npc_id',0); invalid(op,'npc_id',0x100000000); invalid(op,'item_id','2060000')
    end
    invalid(buy,'count',1001); invalid(buy,'count',1.5); invalid(buy,'index',-1); invalid(buy,'index',4096)
    invalid(buy,'buy_tab_index',2); invalid(buy,'unit_price',0); invalid(buy,'unit_price',0x80000000)
    invalid(buy,'kind','shop_sell'); invalid(buy,'slot',3); invalid(buy,'kind','shop_buy\0')
    for _,id in ipairs{1002008,2070000,2330000,3000001,4000000} do invalid(buy,'item_id',id) end
    for _,id in ipairs{1002008,2070000,2330000,3000001,5000001} do invalid(sale,'item_id',id) end
    invalid(sale,'slot',0); invalid(sale,'slot',32768); invalid(sale,'max_proceeds',0)
    invalid(sale,'max_proceeds',0x100000000); invalid(sale,'subject_fingerprint',gear.subject_fingerprint)
    invalid(gear,'item_id',4000000); invalid(gear,'count',2); invalid(gear,'dominator_slot',-52)
    invalid(gear,'dominator_slot',0); invalid(gear,'subject_fingerprint',('A'):rep(32))
    invalid(gear,'dominator_fingerprint',('c'):rep(31))
    invalid(gear,'kind','shop_sell_incompatible'); invalid(incompatible,'kind','shop_sell_equipment')
    invalid(incompatible,'dominator_slot',-1); invalid(incompatible,'dominator_fingerprint',('b'):rep(32))
    invalid(incompatible,'count',2); invalid(incompatible,'subject_fingerprint',('C'):rep(32))
    invalid(incompatible,'item_id',3010019); invalid(incompatible,'slot',-1)
    invalid(chair,'count',2); invalid(chair,'item_id',3990019); invalid(buy,'item_id',3010019)
    invalid(stars,'count',32768); invalid(bullets,'kind','shop_sell'); invalid(stars,'max_proceeds',0)
    invalid(stars,'slot',0); invalid(bullets,'item_id',2060000); invalid(stars,'item_id',2000001)
    invalid(stars,'kind','shop_buy'); invalid(arrows,'count',32768); invalid(sale,'count',1001)
    invalid(stars,'unit_price',1); invalid(stars,'subject_fingerprint',gear.subject_fingerprint)
    assert(p.move('left') and not p.shop_trade(buy)); assert(p.stop('owned'))
    submit(buy); assert(p.stop('owned'))
  elseif n==2 or n==5 then
    submit(buy)
  elseif n==3 or n==4 or n==6 then
    assert(t.dispatched and t.shop_quote==1 and t.feedback_session_id=='shop' and t.effect=='unknown')
    assert(not p.shop_trade(buy))
    if n~=3 then assert(p.stop('owned')) end
  elseif n==7 then submit(sale)
  elseif n==8 then
    assert(t.dispatched and t.shop_quote==0 and t.feedback_session_id=='shop')
    assert(p.stop('owned'))
  elseif n==9 then submit(gear)
  elseif n==10 or n==12 or n==14 or n==16 or n==18 or n==20 then
    assert(t.dispatched and t.feedback_session_id=='shop'); assert(p.stop('owned'))
  elseif n==11 then submit(incompatible)
  elseif n==13 then submit(chair)
  elseif n==15 then submit(stars)
  elseif n==17 then submit(bullets)
  elseif n==19 then submit(arrows)
  elseif n==21 then submit(sale)
  elseif n==22 then
    assert(t.feedback_session_id=='shop' and not t.dispatched and t.shop_quote==nil)
    assert(t.reason=='shop_changed' and t.effect=='rejected')
    local ok,why=p.shop_trade(buy); assert(not ok and why=='unsupported')
    return 'done'
  end
end)lua"));
    Step(native, runtime);
    Check(native.requests.empty(), "withdrawn shop draft reached the adapter");
    for (int i = 2; i <= 20; ++i) Step(native, runtime);
    StatusIs(runtime, "shop", "running");
    Check(native.requests.size() == 9 && native.delivered.size() == 9 && !native.actionActive,
          "two buys and seven distinct sales should each dispatch exactly once");
    const auto& buy = native.delivered[0];
    Check(buy.kind == ActionKind::ShopTrade && buy.itemId == 2060000 && buy.shop.npc == 1011100 && !buy.shop.selling
              && buy.shop.windowRef == "0x123:0x0:0x12" && buy.shop.target == 0 && buy.shop.buyTab == 1
              && buy.shop.count == 1000 && buy.shop.price == 1 && native.delivered[1].shop == buy.shop,
          "identical orders must remain separate after an owned clear");
    const auto& sale = native.delivered[2].shop;
    Check(sale.selling && sale.target == 3 && sale.count == 200 && sale.price == UINT32_MAX
              && sale.subjectFingerprint.empty() && !sale.dominatorSlot && sale.dominatorFingerprint.empty(),
          "ordinary sale lost its exact slot, count or unsigned proceeds limit");
    const auto& gear = native.delivered[3].shop;
    Check(gear.selling && !gear.incompatible && gear.target == 2 && gear.count == 1
              && gear.subjectFingerprint == std::string(32, 'a') && gear.dominatorSlot == -1
              && gear.dominatorFingerprint == std::string(32, 'b'),
          "equipment sale did not preserve both guards");
    const auto& incompatible = native.delivered[4].shop;
    Check(incompatible.selling && incompatible.incompatible && incompatible.target == 5 && incompatible.count == 1
              && incompatible.subjectFingerprint == std::string(32, 'c') && !incompatible.dominatorSlot
              && incompatible.dominatorFingerprint.empty(),
          "wrong job sale must carry its own guard, not a dominator");
    const auto& chair = native.delivered[5];
    Check(chair.itemId == 3010019 && chair.shop.selling && !chair.shop.incompatible && chair.shop.count == 1
              && chair.shop.target == 7,
          "chair sale must bind one positive slot");
    const auto& stars = native.delivered[6].shop;
    Check(native.delivered[6].itemId == 2070006 && stars.selling && stars.ammoGroup && stars.count == 1200
              && stars.target == 9 && stars.price == 20001,
          "star sale must bind its full quantity and whole-group price cap");
    const auto& bullets = native.delivered[7].shop;
    Check(native.delivered[7].itemId == 2330000 && bullets.selling && bullets.ammoGroup && bullets.count == 1
              && bullets.target == 10,
          "a single bullet is still a rechargeable group");
    const auto& arrows = native.delivered[8].shop;
    Check(native.delivered[8].itemId == 2060000 && arrows.selling && !arrows.ammoGroup && arrows.count == 2000,
          "an arrow stack is an ordinary unit-priced sale");
    auto& stale = native.slotResults[static_cast<std::size_t>(ActionSlot::Transaction)];
    stale.sessionId = "shop";
    stale.dispatched = true;
    stale.shopQuote = 777;
    native.refuse = true;
    Step(native, runtime);
    native.supported = false;
    Drain(native, runtime, "shop", "completed", "script_returned");
    Check(native.delivered.size() == 9, "rejected request should not reach native dispatch");

    SlotBoundary other;
    TickRuntime pending(other);
    Start(pending, "sale", Source(R"lua(function main(c)
      local p=c.game.player
      if c.tick.index==1 then
        assert(p.shop_trade{kind='shop_sell',window_ref='0x123:0x0:0x12',npc_id=1011100,
                            item_id=2002017,slot=1,count=1,max_proceeds=500})
        return
      end
      local t=p.status().slots.transaction
      assert(t.session_id=='sale' and t.shop_quote==nil)
      if c.tick.index==2 then assert(t.feedback_session_id=='other')
      else
        assert(t.feedback_session_id=='sale' and t.effect=='rejected' and not t.dispatched)
        assert(t.reason=='shop_sell_proceeds_limit')
        return 'done'
      end
    end)lua"));
    Step(other, pending);
    auto& feedback = other.feedback[static_cast<std::size_t>(ActionSlot::Transaction)];
    feedback.sessionId = "other";
    feedback.dispatched = true;
    feedback.shopQuote = 999;
    Step(other, pending);
    feedback.sessionId = "sale";
    feedback.dispatched = false;
    feedback.effect = "rejected";
    feedback.reason = "shop_sell_proceeds_limit";
    Drain(other, pending, "sale", "completed", "script_returned");
}

void EquipAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "equip", Source(R"lua(function main(c)
  local p=c.game.player
  if c.tick.index==1 then
    local ok, reason=p.equip('eq1|instance|run|7|9|1|4|0123456789abcdef0123456789abcdef|1000', -5)
    assert(ok and reason==nil)
    local status=p.status(); assert(status.input_action=='equip' and #status.held==0)
  elseif c.tick.index==2 then
    local ok, reason=p.equip('eq1|instance|run|7|9|1|4|0123456789abcdef0123456789abcdef|1000', -5)
    assert(ok and reason==nil)
  else
    p.stop()
  end
end)lua"));
    Step(native, runtime);
    Check(native.requests.size() == 1 && native.requests[0].kind == ActionKind::Equip
              && native.requests[0].equipmentDestination == -5
              && native.requests[0].equipmentReference
                     == "eq1|instance|run|7|9|1|4|0123456789abcdef0123456789abcdef|1000",
          "equip must bind the opaque reference and signed body slot");
    Step(native, runtime);
    Check(native.delivered.size() == 1 && native.requests.size() == 1, "same equip request must never replay");
    Step(native, runtime);
    runtime.Cancel("equip", "explicit_cancel");
    Drain(native, runtime, "equip", "cancelled");
    Check(native.delivered.size() == 1, "clearing equip must not replay it");
}

void NpcActions() {
    class DialogBoundary final : public NativeBoundary {
    public:
        bool menu = false;

        Observation ObserveDomain(const std::string& domain) const override {
            if (domain != "dialog") return NativeBoundary::ObserveDomain(domain);
            if (menu)
                return {"ok",
                        Value::Object({{"dialog_open", true},
                                       {"dialog_address", "0xabc"},
                                       {"npc_id", 9900001},
                                       {"dialog_type", 4},
                                       {"lines", Value::Array({"menu"})}}),
                        {}};
            return {"ok",
                    Value::Object({{"dialog_open", delivered.size() == 1},
                                   {"npc_id", 9020001},
                                   {"lines", Value::Array({"line", "two"})}}),
                    {}};
        }
    } native;

    TickRuntime runtime(native);
    Start(runtime, "npc", Source(R"lua(function main(c)
  local p, d = c.game.player, c.game.dialog
  local t = p.status().slots.transaction
  if c.tick.index==1 then
    for _,id in ipairs({9019999,9020003,9020001.0,'9020001',false,{},4294967296+9020001}) do
      assert(not pcall(p.npc_talk,id) and not pcall(p.npc_reply,id,'yes'))
    end
    for _,action in ipairs({'','no','yes\0','next\0','click',true,1,{}}) do
      assert(not pcall(p.npc_reply,9020001,action))
    end
    assert(not pcall(p.npc_talk) and not pcall(p.npc_talk,9020001,10,20))
    assert(not pcall(p.npc_reply,9020001) and not pcall(p.npc_reply,9020001,'next',nil))
    local ok,why = p.npc_talk(2040043)
    assert(not ok and why=='npc_scene_mismatch')
    ok,why = p.npc_reply(2040043,'next')
    assert(not ok and why=='npc_scene_mismatch')
    assert(p.npc_talk(9020001) and not p.move('right') and not p.drop_item('slot',1))
    ok,why = p.npc_reply(9020001,'yes')
    assert(not ok and why=='input_busy')
    t=p.status().slots.transaction
    assert(t.input_action=='npc_talk' and not t.dispatched and not t.feedback_session_id)
  elseif c.tick.index==2 then
    assert(t.dispatched and t.feedback_session_id=='npc' and d.dialog_open and d.npc_id==9020001)
    assert(table.concat(d.lines,'')=='linetwo')
    p.stop('owned')
  elseif c.tick.index>=4 and not c.state.replied then
    assert(p.npc_reply(9020001,'next'))
    t=p.status().slots.transaction
    assert(t.input_action=='npc_reply' and not t.dispatched and not t.feedback_session_id)
    c.state.replied=true
  elseif c.state.replied then
    assert(t.dispatched and t.session_id=='npc' and not d.dialog_open)
    return 'done'
  end
end)lua"));
    Drain(native, runtime, "npc", "completed", "script_returned");
    Check(native.delivered.size() == 2 && native.delivered[0].kind == ActionKind::NpcTalk
              && native.delivered[0].npcId == 9020001 && native.delivered[1].kind == ActionKind::NpcReply
              && native.delivered[1].npcReply == NpcReply::Next && native.Released(),
          "talk and next must be distinct one-shot transactions");
    Start(runtime, "leave", Source("function main(c) assert(c.game.player.npc_reply(9020002,'yes')) end"));
    Step(native, runtime);
    Check(native.armed && native.desired.npcReply == NpcReply::Yes && native.desired.npcId == 9020002,
          "stage exit confirmation");
    runtime.Cancel("leave", "explicit_cancel");
    Drain(native, runtime, "leave", "cancelled");
    Check(native.delivered.size() == 2 && native.Released(), "cancelled reply must not reach the host");
    native.menu = true;
    Start(runtime, "cleanup", Source(R"lua(function main(c)
  local p = c.game.player
  if c.tick.index == 1 then
    assert(not p.npc_reply(9900001, 'close', '0xabc'))
    local d = c.game.dialog
    local id, addr = math.tointeger(d.npc_id), d.dialog_address
    assert(not pcall(p.npc_talk,id) and not pcall(p.npc_reply,id,'next') and not pcall(p.npc_reply,id,'yes'))
    assert(not pcall(p.npc_reply,9020001,'close') and not pcall(p.npc_reply,id,'close',addr,2))
    assert(not pcall(p.npc_reply,9020001,'yes',addr) and not pcall(p.npc_reply,id,'close\0',addr))
    for _,bad in ipairs({false, '', 2, {}, '0xabc\0'}) do assert(not pcall(p.npc_reply,id,'close',bad)) end
    for _,bad in ipairs({0, -1, 4294967296+id, '9900001', 9900001.0}) do
      assert(not pcall(p.npc_reply,bad,'close',addr))
    end
    assert(not p.npc_reply(id,'close','0xdef') and not p.npc_reply(9020001,'close',addr))
    assert(p.npc_reply(id,'close',addr) and not p.move('right'))
    local ok, why = p.npc_reply(id,'close',addr)
    assert(not ok and why == 'input_busy')
  else
    local t = p.status().slots.transaction
    assert(t.dispatched and t.input_action=='npc_reply' and t.feedback_session_id=='cleanup')
    return 'done'
  end
end)lua"));
    Drain(native, runtime, "cleanup", "completed", "script_returned");
    Check(native.delivered.size() == 3 && native.delivered.back().npcReply == NpcReply::Close
              && native.delivered.back().npcId == 9900001
              && native.delivered.back().npcClosePage.find("0xabc") != std::string::npos && native.Released(),
          "close must bind the observed dialog as one transaction");

    const std::map<unsigned, unsigned> rooms{{221024500, 2040034}, {922010100, 2040036}, {922010200, 2040037},
                                             {922010300, 2040038}, {922010400, 2040039}, {922010500, 2040040},
                                             {922010700, 2040042}, {922010800, 2040043}, {922010900, 2040044},
                                             {922011100, 2040035}, {922010000, 2040047}};
    for (const auto& [map, npc] : rooms) {
        NativeBoundary tower;
        tower.state.mapId = map;
        TickRuntime lpq(tower);
        Start(lpq, "tower", Source("local npc=" + std::to_string(npc) + R"lua(
function main(c)
  local p = c.game.player
  if c.tick.index==1 then
    assert(not pcall(p.npc_reply,npc,'yes'))
    for _,id in ipairs({2040041,2040045,2040046,npc+0.0,4294967296+npc}) do
      assert(not pcall(p.npc_talk,id) and not pcall(p.npc_reply,id,'next'))
    end
    for _,id in ipairs({2040034,2040035,2040036,2040037,2040038,2040039,2040040,2040042,2040043,2040044,2040047}) do
      if id~=npc then
        local ok,why = p.npc_talk(id)
        assert(not ok and why=='npc_scene_mismatch')
        ok,why = p.npc_reply(id,'next')
        assert(not ok and why=='npc_scene_mismatch')
      end
    end
    assert(p.npc_talk(npc))
  elseif c.tick.index==2 then
    p.stop('owned')
  elseif c.tick.index==4 then
    assert(p.npc_reply(npc,'next'))
  elseif c.tick.index==5 then
    return 'done'
  end
end)lua"));
        Drain(tower, lpq, "tower", "completed", "script_returned");
        Check(tower.delivered.size() == 2 && tower.delivered[0].kind == ActionKind::NpcTalk
                  && tower.delivered[0].npcId == npc && tower.delivered[1].kind == ActionKind::NpcReply
                  && tower.delivered[1].npcId == npc && tower.delivered[1].npcReply == NpcReply::Next
                  && tower.Released(),
              "Ludi PQ talk and next use the existing transaction slot");
    }

    NativeBoundary sign;
    sign.state.mapId = 221024500;
    TickRuntime registration(sign);
    Start(registration, "entry", Source(R"lua(function main(c)
  local p = c.game.player
  if c.tick.index == 1 then
    assert(p.npc_talk(2040034))
  elseif c.game.world.map_id == 922010100 then
    local ok,why = p.npc_reply(2040034,'next')
    assert(not ok and why=='npc_scene_mismatch')
    return 'done'
  end
end)lua"));
    Step(sign, registration);
    Step(sign, registration);
    Check(sign.delivered.size() == 1 && sign.delivered.front().kind == ActionKind::NpcTalk,
          "old-style registration only talks to the sign");
    sign.state.mapId = 922010100;
    ++sign.state.sceneGeneration;
    Drain(sign, registration, "entry", "completed", "script_returned");
    Check(sign.delivered.size() == 1 && sign.Released(), "direct entry must not replay the sign or reply on stage one");
}

void DropItemAction() {
    NativeBoundary native;
    TickRuntime runtime(native);
    auto& stale = native.slotResults[static_cast<std::size_t>(ActionSlot::Transaction)];
    stale.sessionId = "drop";
    stale.dispatched = true;
    stale.reason = "previous_request";
    Start(runtime, "drop", Source(R"lua(function main(c)
  local p, item = c.game.player, c.game.inventory.items[1]
  if c.tick.index==1 then
    local drop = p.drop_item
    assert(not pcall(drop) and not pcall(drop,item.drop_ref) and not pcall(drop,item.drop_ref,1,nil))
    assert(not pcall(drop,nil,1) and not pcall(drop,item.drop_ref,nil))
    for _,ref in ipairs({'', 123, false, {}, 'a\0b', string.rep('x',513)}) do
      assert(not pcall(drop,ref,1))
    end
    for _,count in ipairs({0, -1, 32768, 4294967297, 1.0, 1.5, '1', true, {}}) do
      assert(not pcall(drop,item.drop_ref,count))
    end
    local ok,reason = p.drop_item(item.drop_ref,1)
    assert(ok and reason==nil)
    local s = p.status()
    local t = s.slots.transaction
    assert(s.input_action=='drop_item' and #s.held==0 and not s.dispatched and s.reason=='')
    assert(t.input_action=='drop_item' and t.session_id=='drop' and t.feedback_session_id==nil)
    assert(not t.dispatched and t.effect=='unknown' and t.reason=='')
    assert(not p.move('right') and not p.use_item(2000000) and not p.equip('gear',-5))
  else
    local t = p.status().slots.transaction
    assert(t.feedback_session_id=='drop' and t.dispatched and t.effect=='unknown')
  end
  local ok,reason = p.drop_item(item.drop_ref,1)
  assert(not ok and reason=='input_busy')
  if c.tick.index==3 then return 'done' end
end)lua"));
    Step(native, runtime);
    Check(native.currentSlot == ActionSlot::Transaction && native.requests.size() == 1 && native.delivered.empty(),
          "drop must stage a transaction without immediate dispatch");
    Drain(native, runtime, "drop", "completed", "script_returned");
    Check(native.requests.size() == 1 && native.delivered.size() == 1 && native.Released(),
          "drop must dispatch once and release on completion");
    const auto& action = native.delivered.front();
    Check(action.kind == ActionKind::DropItem && action.sessionId == "drop" && action.dropReference == "opaque-stack"
              && action.dropCount == 1,
          "drop must preserve the observed opaque reference, count and session");

    class RejectDrop final : public NativeBoundary {
    public:
        bool Supports(ActionKind kind) const override { return kind != ActionKind::DropItem || supported; }

        bool SetActionIntent(ActionSlot slot, const Action& action, std::string& error) override {
            if (action.kind != ActionKind::DropItem) return NativeBoundary::SetActionIntent(slot, action, error);
            error = "drop_ref_stale";
            return false;
        }

        bool supported = false;
    } rejected;

    TickRuntime other(rejected);
    Start(other, "reject", Source(R"lua(function main(c)
  local p = c.game.player
  if c.tick.index==1 then
    local ok,reason = p.drop_item('stack',1)
    assert(not ok and reason=='unsupported')
    assert(p.move('right'))
    ok,reason = p.drop_item('stack',1)
    assert(not ok and reason=='input_busy')
    p.stop()
  elseif c.tick.index==2 then
    assert(p.drop_item('stack',1))
  else
    local t = p.status().slots.transaction
    assert(t.feedback_session_id=='reject' and not t.dispatched and t.effect=='rejected' and t.reason=='drop_ref_stale')
    return 'done'
  end
end)lua"));
    Step(rejected, other);
    rejected.supported = true;
    Drain(rejected, other, "reject", "completed", "script_returned");
    Check(rejected.delivered.empty(), "rejected drop must not dispatch");

    for (const std::string ending : {"return", "cancel_before", "cancel_after"}) {
        NativeBoundary io;
        TickRuntime engine(io);
        const bool cancel = ending != "return";
        Start(engine, "withdraw",
              Source(std::string("function main(c) if c.tick.index==1 then "
                                 "assert(c.game.player.drop_item(string.rep('x',512),32767)) end ")
                     + (cancel ? "end" : "return 'done' end")));
        Step(io, engine);
        if (cancel) {
            Check(io.armed && io.desired.dropCount == 32767 && io.desired.dropReference == std::string(512, 'x'),
                  "drop upper bounds must survive staging");
            if (ending == "cancel_after") Step(io, engine);
            engine.Cancel("withdraw", "explicit_cancel");
        }
        Drain(io, engine, "withdraw", cancel ? "cancelled" : "completed");
        Step(io, engine);
        Check(io.Released() && io.delivered.size() == (ending == "cancel_after" ? 1u : 0u),
              "ending must release input without dispatching or replaying a drop");
    }
}

void IdleFacts() {
    NativeBoundary native;
    native.allowStart = false; // Native admission is external to draft acceptance.
    native.state.actionIdle = Fact::Unknown;
    TickRuntime runtime(native);
    Start(runtime, "idle", Source(R"lua(
function main(c)
  local p=c.game.player; local idle=c.game.character.action_idle
  local gate=c.game.character.drop_gate_open
  if c.tick.index==1 then
    assert(gate==nil and idle==nil and p.status().busy==nil)
    assert(p.attack())
    local s=p.status(); assert(s.input_action=='attack' and s.action==nil and s.busy==nil)
  elseif c.tick.index==2 then assert(idle==true and gate==false and p.status().busy==false)
  elseif c.tick.index==3 then
    assert(idle==false and gate==true and p.status().busy==true and p.status().action==nil)
    assert(p.skill(1001004))
    local s=p.status(); assert(s.input_action=='skill' and s.input_skill_id==1001004)
    assert(p.skill(nil)); s=p.status(); assert(s.input_action==nil and s.input_skill_id==nil and s.busy==true)
  elseif c.tick.index==4 then
    assert(idle==nil and p.status().busy==nil)
    assert(p.skill(nil)); assert(p.status().busy==nil)
  elseif c.tick.index==5 then return 'done' end
end
)lua"));
    Step(native, runtime);
    native.state.actionIdle = Fact::True;
    native.state.dropGateOpen = Fact::False;
    Step(native, runtime);
    native.state.actionIdle = Fact::False;
    native.state.dropGateOpen = Fact::True;
    Step(native, runtime);
    native.state.actionIdle = Fact::Unknown;
    Step(native, runtime);
    Drain(native, runtime, "idle", "completed");
    Check(native.delivered.empty(), "held intent alone must not manufacture an actual native action");
    Check(Field(Field(runtime.CurrentStatus("idle"), "player"), "busy").Type() == Value::Kind::Null,
          "unknown native idle must remain null in host status, never a fabricated false");
}

void Sessions() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "a", Source(R"lua(function main(c)
  count=(count or 0)+1; assert(count==c.tick.index and c.game.inventory.status=='ok')
  if count==1 then c.game.player.move('left'); c.game.player.attack() end
end)lua"));
    Start(runtime, "b", Source(R"lua(function main(c)
  count=(count or 0)+1; assert(count==c.tick.index and c.game.inventory.status=='ok')
  if count==1 then c.game.player.move('right') end
end)lua"));
    native.queries.clear();
    Step(native, runtime);
    Check(native.queries["inventory"] == 1, "low-frequency samples are shared across independent Lua states");
    Check(native.requests.size() == 1 && native.changes.size() == 1 && native.directions[0] == "right",
          "independent Lua states share frame-final input in admission order");
    Step(native, runtime);
    runtime.Cancel("absent", "explicit_cancel");
    runtime.Cancel("b", "explicit_cancel");
    Check(native.releases == 0 && native.actionActive && native.desired.sessionId == "a",
          "cancelling a direction owner must not release another session's action input");
    Start(runtime, "c", Source(R"lua(function main(c)
  if c.tick.index==1 then c.game.player.move('down'); assert(c.game.player.skill(1001004)) end
end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "b", "cancelled", "explicit_cancel");
    Check(native.directions == std::vector<std::string>{"down"} && native.desired.sessionId == "c",
          "a later session replaces direction and action independently of the old native A");
    const auto directionChanges = native.changes.size();
    const auto actionUpdates = native.intentCalls;
    runtime.Cancel("a", "explicit_cancel");
    Drain(native, runtime, "a", "cancelled", "explicit_cancel");
    Check(native.intentCalls == actionUpdates && native.releases == 0
              && native.directions == std::vector<std::string>{"down"} && native.changes.size() == directionChanges
              && native.desired.sessionId == "c" && native.ActiveAction()->sessionId == "a",
          "old-session cancellation must not clear the successor B or interrupt already-started A");
    native.Complete();
    Step(native, runtime);
    Check(native.delivered.size() == 2 && native.delivered.back().sessionId == "c",
          "native consumption after A finishes uses only the successor's current input");
    Start(runtime, "d",
          Source("function main(c) if c.tick.index==1 then assert(c.game.player.skill(1001004)) end end"));
    Step(native, runtime);
    runtime.Cancel("c", "explicit_cancel");
    Drain(native, runtime, "c", "cancelled");
    Check(native.desired.sessionId == "d" && native.desired.skillId == 1001004 && native.requests.size() == 2
              && native.delivered.size() == 2 && native.directions.empty(),
          "same-value input transfers ownership without re-pressing; cancelling its old owner cannot release it");
    runtime.Cancel("d", "explicit_cancel");
    Drain(native, runtime, "d", "cancelled");
    Check(native.desired.kind == ActionKind::Stop && native.actionActive,
          "the final owner releases input without waiting for animation completion");
    std::string error;
    Check(!runtime.Start("a", Source("function main() end"), 0, error) && error == "script_session_exists",
          "retained ids cannot silently replace a prior session");
    Check(runtime.Statuses().Elements().size() == 4 && !runtime.Running(), "statuses retain all independent sessions");
}

void SharedContext() {
    NativeBoundary native;
    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });
    Start(runtime, "publisher", Source(R"lua(function main(context)
      if context.tick.index ~= 1 then return end
      context.state.private = true
      local ok, reason = context.shared.publish("test.supply", { low = true, count = 8 }, 2000, "role")
      assert(ok, reason)
      assert(context.shared.publish("test.scene", "here", 2000, "scene"))
    end)lua"));
    Start(runtime, "reader",
          Source(R"lua(function main(context)
      assert(context.state.private == nil)
      local n = context.tick.index
      if n == 1 then return end
      local fact = context.shared.read("test.supply")
      if n == 4 then
        assert(fact == nil, "cancelled publisher no longer owns a fact")
        return "done"
      end
      assert(fact and fact.value.low and fact.value.count == 8 and fact.session_id == "publisher")
      assert(fact.scope == "role")
      if n == 2 then
        assert(context.shared.read("test.scene").value == "here")
        assert(not context.shared.publish("test.supply", false, 2000, "role"))
        fact.value.count = 0
        assert(context.shared.read("test.supply").value.count == 8)
      else
        assert(context.shared.read("test.scene") == nil, "scene fact must not cross maps")
      end
    end)lua",
                 TickGear::TenHz));
    Step(native, runtime);
    StatusIs(runtime, "publisher", "running");
    now += std::chrono::milliseconds(100);
    Step(native, runtime);
    StatusIs(runtime, "reader", "running");
    ++native.state.sceneGeneration;
    now += std::chrono::milliseconds(100);
    Step(native, runtime, true);
    Step(native, runtime); // The transition frame itself does not invoke Lua.
    StatusIs(runtime, "reader", "running");
    runtime.Cancel("publisher", "explicit_cancel");
    now += std::chrono::milliseconds(100);
    Step(native, runtime);
    Drain(native, runtime, "reader", "completed");
}

void SharedContextBoundaries() {
    NativeBoundary native, another;
    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });
    TickRuntime other(another, [&] { return now; });
    Start(runtime, "publisher", Source(R"lua(function main(c)
      local publish = c.shared.publish
      if c.tick.index == 1 then
        assert(not publish("a b", true, 20, "role"))
        assert(not publish("test", { child = {} }, 20, "role"))
        assert(not publish("test", { 1 }, 20, "role"))
        assert(not publish("test", string.char(0xED, 0xA0, 0x80), 20, "role"))
        assert(not publish("test", math.huge, 20, "role"))
        assert(not publish("test", true, 0, "role"))
        assert(not publish("test", true, 20, "unknown"))
        assert(not publish("test", string.rep("x", 1023), 20, "role"))
        for i = 1, 32 do assert(publish("test." .. i, {["键\0x"] = "值", exact = math.maxinteger}, 20, "role")) end
        assert(not publish("test.33", true, 20, "role"))
      elseif c.tick.index == 2 then
        local fact = c.shared.read("test.1")
        assert(fact.value["键\0x"] == "值" and fact.value.exact == math.maxinteger)
        assert(c.shared.read("test.32") and not c.shared.read("test.33"))
      elseif c.tick.index == 3 then
        assert(c.shared.read("test.1") == nil)
        assert(publish("test.33", true, 2000, "role"))
      elseif c.tick.index == 4 then
        assert(c.shared.read("test.33") == nil)
        assert(not publish("test.33", true, 2000, "role"))
      else
        assert(publish("test.33", true, 2000, "role"))
      end
    end)lua"));
    Start(other, "reader", Source(R"lua(function main(c)
      assert(c.shared.read("test.1") == nil); return "done"
    end)lua"));
    Step(native, runtime);
    Step(another, other);
    Drain(another, other, "reader", "completed");
    now += std::chrono::milliseconds(10);
    Step(native, runtime);
    now += std::chrono::milliseconds(10);
    Step(native, runtime);
    native.state.characterKnown = false;
    Step(native, runtime);
    StatusIs(runtime, "publisher", "running");
    native.state.characterKnown = true;
    Step(native, runtime);
    StatusIs(runtime, "publisher", "running");
    ++native.state.character.id;
    Start(runtime, "rollback", Source(R"lua(function main(c)
      assert(c.shared.publish("ghost.error", true, 2000, "role")); error("aborted publisher")
    end)lua"));
    Start(runtime, "overrun",
          "-- @tick.gear 4\n-- @tick.overrun skip\n-- @tick.budget_ms 2\n"
          R"lua(function main(c)
      if c.tick.index == 1 then
        assert(c.shared.publish("test.renew", "before", 2000, "role")); return
      end
      assert(c.shared.publish("test.renew", "after", 2000, "role"))
      assert(c.shared.publish("ghost.overrun", true, 2000, "role")); while true do end
    end)lua");
    Start(runtime, "short-lived", Source(R"lua(function main(c)
      if c.tick.index > 1 then return "done" end
      assert(c.shared.publish("test.done", true, 2000, "role"))
    end)lua"));
    Start(runtime, "replacement", Source(R"lua(function main(c)
      assert(c.shared.read("test.33") == nil)
      assert(c.shared.read("ghost.error") == nil and c.shared.read("ghost.overrun") == nil)
      if c.tick.index >= 2 then
        assert(c.shared.read("test.renew").value == "before")
      end
      if c.tick.index == 3 then
        assert(c.shared.read("test.done") == nil)
        return "done"
      end
    end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "publisher", "cancelled", "character_changed");
    StatusIs(runtime, "rollback", "cancelled", "script_error");
    StatusIs(runtime, "overrun", "running");
    Drain(native, runtime, "replacement", "completed");
    StatusIs(runtime, "short-lived", "completed");
}

void EventBus() {
    // 1. Cross-session delivery, ordering, source/level/value and projection.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "publisher", Source(R"lua(function main(c)
      local n = c.tick.index
      if n == 1 then
        local first = assert(c.events.publish("test.normal", { count = 8 }, { level = "normal", ttl_ms = 5000 }))
        local second = assert(c.events.publish("test.urgent", "now", { level = "urgent", ttl_ms = 5000 }))
        assert(second > first)
        c.state.first, c.state.second = first, second
      elseif n == 2 then
        assert(c.events.publish("test.third", true, { ttl_ms = 5000 }))
      end
    end)lua"));
        Start(runtime, "reader", Source(R"lua(function main(c)
      local n = c.tick.index
      if n == 1 then
        local batch = assert(c.events.poll())
        assert(#batch.events == 2, "expected 2 events, got " .. #batch.events)
        local first, second = batch.events[1], batch.events[2]
        assert(first.seq < second.seq)
        assert(first.topic == "test.normal" and first.level == "normal")
        assert(first.value.count == 8 and first.source == "publisher")
        assert(type(first.published_ms) == "number" and first.published_ms >= 0)
        assert(second.topic == "test.urgent" and second.level == "urgent" and second.value == "now")
        assert(batch.next == second.seq)
      elseif n == 2 then
        local batch = assert(c.events.poll())
        assert(#batch.events == 1 and batch.events[1].topic == "test.third")
        assert(batch.events[1].value == true and batch.events[1].source == "publisher")
      end
    end)lua"));
        Step(native, runtime);
        Step(native, runtime);
        StatusIs(runtime, "publisher", "running");
        StatusIs(runtime, "reader", "running");
        const auto readerEvents = Field(runtime.CurrentStatus("reader"), "events");
        Check(Field(readerEvents, "received").Number() == 3 && Field(readerEvents, "published").Number() == 0,
              "reader projection must count received but not published events");
        const auto publisherEvents = Field(runtime.CurrentStatus("publisher"), "events");
        Check(Field(publisherEvents, "published").Number() == 3, "publisher projection must count committed events");
        const auto profileEvents = Field(runtime.Profile(), "events");
        Check(Field(profileEvents, "published").Number() == 3 && Field(profileEvents, "delivered").Number() == 3,
              "runtime profile must aggregate event counters");

        // A session admitted after publication never replays history.
        Start(runtime, "latecomer", Source(R"lua(function main(c)
      local batch = assert(c.events.poll())
      assert(#batch.events == 0, "new session must not receive historical events")
      return "done"
    end)lua"));
        Step(native, runtime);
        StatusIs(runtime, "latecomer", "completed");
    }

    // 2. TTL expiry: cleanup at tick start and no delivery after expiry.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "ttl-publisher", Source(R"lua(function main(c)
      if c.tick.index == 1 then assert(c.events.publish("test.ttl", 1, { ttl_ms = 100 })) end
    end)lua"));
        Start(runtime, "ttl-reader", Source(R"lua(function main(c)
      local batch = assert(c.events.poll())
      if c.tick.index == 1 then assert(#batch.events == 1) else assert(#batch.events == 0) end
    end)lua"));
        Step(native, runtime);
        now += std::chrono::milliseconds(200);
        Step(native, runtime);
        Check(Field(Field(runtime.Profile(), "events"), "expired").Number() >= 1, "expired event must be counted");
    }

    // 3. Failed/done mains discard their uncommitted drafts.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "failing", Source(R"lua(function main(c)
      if c.tick.index == 1 then
        assert(c.events.publish("test.draft", 1))
        error("boom")
      end
    end)lua"));
        Start(runtime, "finishing", Source(R"lua(function main(c)
      assert(c.events.publish("test.done", 2))
      return "done"
    end)lua"));
        Start(runtime, "watcher", Source(R"lua(function main(c)
      if c.tick.index == 1 then
        local batch = assert(c.events.poll())
        assert(#batch.events == 0, "unaccepted mains must not commit draft events")
      end
    end)lua"));
        Step(native, runtime);
        StatusIs(runtime, "failing", "cancelled", "script_error");
        StatusIs(runtime, "finishing", "completed");
        Check(Field(Field(runtime.CurrentStatus("failing"), "events"), "published").Number() == 0
                  && Field(Field(runtime.CurrentStatus("finishing"), "events"), "published").Number() == 0,
              "discarded drafts must not increment published counters");
    }

    // 4. Dedupe within TTL, and usable again after TTL expiry.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "dedupe", Source(R"lua(function main(c)
      local n = c.tick.index
      if n == 1 then
        assert(c.events.publish("test.dedupe", 1, { dedupe = "k", ttl_ms = 5000 }))
        local ok, reason = c.events.publish("test.dedupe", 2, { dedupe = "k", ttl_ms = 5000 })
        assert(ok == nil and reason == "dedupe_repeat")
        assert(c.events.publish("test.dedupe", 3, { dedupe = "other", ttl_ms = 5000 }))
      elseif n == 2 then
        assert(c.events.publish("test.dedupe", 4, { dedupe = "k", ttl_ms = 5000 }))
      end
    end)lua"));
        Step(native, runtime);
        Check(Field(Field(runtime.Profile(), "events"), "dedupe_rejected").Number() == 1,
              "dedupe repeat must be counted");
        Check(Field(Field(runtime.CurrentStatus("dedupe"), "events"), "published").Number() == 2,
              "only accepted publishes count");
        now += std::chrono::milliseconds(6000);
        Step(native, runtime);
        Check(Field(Field(runtime.CurrentStatus("dedupe"), "events"), "published").Number() == 3,
              "dedupe key becomes reusable after the event TTL expires");
    }

    // 5. Capacity, batch size and poll budget.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "capacity", Source(R"lua(function main(c)
      if c.tick.index ~= 1 then return end
      for i = 1, 256 do assert(c.events.publish("test.capacity", i)) end
      local ok, reason = c.events.publish("test.capacity", 257)
      assert(ok == nil and reason == "event_bus_full")
    end)lua"));
        Step(native, runtime);
        Check(Field(Field(runtime.CurrentStatus("capacity"), "events"), "published").Number() == 256,
              "the bus capacity is 256 events");
    }
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "batch-publisher", Source(R"lua(function main(c)
      if c.tick.index == 1 then
        for i = 1, 40 do assert(c.events.publish("test.batch", i)) end
      end
    end)lua"));
        Start(runtime, "batch-reader", Source(R"lua(function main(c)
      if c.tick.index ~= 1 then return end
      local first = assert(c.events.poll())
      assert(#first.events == 32, "poll batch must cap at 32")
      local second = assert(c.events.poll())
      assert(#second.events == 8)
      for _ = 1, 6 do assert(#assert(c.events.poll()).events == 0) end
      local ok, reason = c.events.poll()
      assert(ok == nil and reason == "poll_budget_exceeded")
    end)lua"));
        Step(native, runtime);
        const auto reader = Field(runtime.CurrentStatus("batch-reader"), "events");
        Check(Field(reader, "received").Number() == 40 && Field(reader, "poll_calls").Number() == 8
                  && Field(reader, "over_budget").Number() == 1,
              "poll budget and counters must be projected per session");
    }

    // 6. Invalid arguments are rejected without publishing.
    {
        NativeBoundary native;
        auto now = std::chrono::steady_clock::time_point{};
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "invalid", Source(R"lua(function main(c)
      if c.tick.index ~= 1 then return end
      local ok, reason = c.events.publish("bad topic", 1)
      assert(ok == nil and reason == "invalid_topic")
      ok, reason = c.events.publish("test", 1, { level = "fatal" })
      assert(ok == nil and reason == "invalid_level")
      ok, reason = c.events.publish("test", 1, { ttl_ms = 99 })
      assert(ok == nil and reason == "invalid_ttl")
      ok, reason = c.events.publish("test", string.rep("x", 1025))
      assert(ok == nil and reason == "event_value_too_large")
      local big = {}
      for i = 1, 60 do big["k" .. i] = string.rep("x", 40) end
      ok, reason = c.events.publish("test", big)
      assert(ok == nil and reason == "event_value_too_large")
      ok, reason = c.events.publish("test", { nested = {} })
      assert(ok == nil and reason == "invalid_value")
      ok, reason = c.events.publish("test", 1, { unknown = 1 })
      assert(ok == nil and reason == "invalid_options")
    end)lua"));
        Step(native, runtime);
        StatusIs(runtime, "invalid", "running");
    }
}

void ChatHandoff() {
    using BeiDouBridge::NativeChatQueue::Channel;
    using BeiDouBridge::NativeChatReply::Inbox;

    class ChatBoundary final : public NativeBoundary {
    public:
        Inbox inbox;

        Value PollChat() override { return inbox.Poll(); }

        Value SentChat() override { return inbox.Sent(); }

        void ReleaseChat() override { inbox.Release(); }
    } native;

    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });
    Start(runtime, "reader", Source(R"lua(function main(c)
        local batch = assert(c.chat.poll())
        if c.tick.index == 1 then
            assert(#batch == 0)
            assert(c.game.player.move('right'))
            assert(c.game.player.attack())
        else
            assert(c.tick.index == 2 and #batch == 1 and batch[1].id == 'zoning')
            assert(#c.chat.poll() == 0)
        end
    end)lua"));
    Start(runtime, "limited", Source("function main(c) return true end"), 20);
    Step(native, runtime);
    Check(!native.directions.empty() && native.desired.kind == ActionKind::Attack, "reader holds input before zoning");
    native.state.inGame = native.state.ready = native.state.characterKnown = false;
    native.state.transientScene = true;
    now += std::chrono::milliseconds(20);
    Step(native, runtime, true);
    Check(native.directions.empty() && native.desired.kind == ActionKind::Stop, "zoning withdraws all held input");
    StatusIs(runtime, "limited", "cancelled", "time_limit");
    Check(native.inbox.Receive("whisper", "甲", "#跟随", 5, "zoning", 99) == Inbox::Delivery::Queued,
          "the running reader must still receive during an empty frame");
    native.Complete();
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, "reader", "running");
    Check(TickField(runtime, "reader", "index").Number() == 1
              && Field(runtime.CurrentStatus("reader"), "control_released").Boolean(),
          "loading suspends Lua but not release acknowledgements");
    native.state.transientScene = false;
    native.state.inGame = native.state.ready = native.state.characterKnown = true;
    ++native.state.sceneGeneration;
    Step(native, runtime, true);
    Step(native, runtime);
    StatusIs(runtime, "reader", "running");
    Check(TickField(runtime, "reader", "index").Number() == 2 && native.directions.empty()
              && native.requests.size() == 1,
          "the first stable frame receives once without replaying old actions");
    native.state.inGame = native.state.ready = native.state.characterKnown = false;
    Step(native, runtime);
    StatusIs(runtime, "reader", "cancelled", "left_game");
    Check(native.inbox.Receive("whisper", "甲", "#跟随", 5, "logout", 100) == Inbox::Delivery::Ignored,
          "confirmed logout immediately closes reception");
    native.state.inGame = native.state.ready = native.state.characterKnown = true;
    const auto run = [&](const std::string& id, const std::string& body, const std::string& root = ".") {
        std::string error;
        const bool started = runtime.StartPackage(id, Source("function main(c) " + body + " end"), 0, root, error);
        Check(started, "chat package " + id + ": " + error);
        Drain(native, runtime, id, "completed", "script_returned");
    };
    const auto handoff = [&](const std::string& id) {
        run(id, "assert(#c.chat.poll() == 0); return {done=true, chat_handoff=true}");
        Check(!runtime.Running(), "keeping the inbox open must not keep the controller running");
        Check(native.inbox.Receive("whisper", "队友", "#跟随", 5, "gap", 101) == Inbox::Delivery::Queued,
              "native inbox must accept a whisper between controllers");
    };
    handoff("first");
    run("probe", "assert(select(2,c.chat.sent()) == 'chat_busy'); return 'done'");
    Start(runtime, "short", Source("function main(c) return true end"));
    runtime.Cancel("short", "cancelled");
    StatusIs(runtime, "short", "cancelled");
    ++native.state.sceneGeneration;
    native.state.transientScene = true;
    native.state.inGame = native.state.ready = native.state.characterKnown = false;
    Step(native, runtime, true);
    Check(native.inbox.Receive("party", "队友", "在吗", 4, "plain", 102, 8) == Inbox::Delivery::Queued,
          "a probe and map change must not interrupt reception");
    native.state.transientScene = false;
    native.state.inGame = native.state.ready = native.state.characterKnown = true;
    native.inbox.RecordSent(Channel::Whisper, "队友", "旧回信", "old", 103, 0);
    run("next", R"lua(
        assert(select(2,c.chat.sent()) == 'chat_busy')
        assert(select(2,c.chat.poll('first', 1)) == 'invalid_options')
        local batch = assert(c.chat.poll('first'))
        assert(#batch == 2 and batch[1].id == 'gap' and batch[1].text == '#跟随' and batch[1].created_ms == 101)
        assert(batch[2].id == 'plain' and batch[2].party_generation == 8)
        assert(#c.chat.sent() == 0 and #c.chat.poll('first') == 0)
        return {done=true, chat_handoff=true}
    )lua");
    Check(native.inbox.Receive("party", "甲", "#停止", 5, "second", 104) == Inbox::Delivery::Queued,
          "the successor may hand off again");
    run("stale", "assert(#c.chat.poll('first') == 0); return 'done'");
    run("late", "assert(#c.chat.poll('next') == 0); return 'done'");
    handoff("ordinary");
    run("fresh", "assert(#c.chat.poll(nil) == 0); return 'done'");
    handoff("ordinary-no-arg");
    run("no-arg", "assert(#c.chat.poll() == 0); return 'done'");
    handoff("other-root");
    run("unrelated", "assert(#c.chat.poll('other-root') == 0); return 'done'", "another");
    handoff("other-actor");
    ++native.state.character.id;
    Step(native, runtime);
    --native.state.character.id;
    run("switched", "assert(#c.chat.poll('other-actor') == 0); return 'done'");
    handoff("other-instance");
    native.state.instanceId = "another";
    run("replaced", "assert(#c.chat.poll('other-instance') == 0); return 'done'");
    handoff("stop");
    runtime.CancelControls("stopped");
    Check(native.inbox.Receive("whisper", "甲", "#停止", 5, "after", 105) == Inbox::Delivery::Ignored,
          "stopping in the gap ends native reception");
    run("stopped", "assert(#c.chat.poll('stop') == 0); return 'done'");
    handoff("cancel");
    runtime.Cancel("cancel", "cancelled");
    run("cancelled", "assert(#c.chat.poll('cancel') == 0); return 'done'");
    handoff("logout");
    native.state.inGame = native.state.ready = native.state.characterKnown = false;
    Step(native, runtime);
    native.state.inGame = native.state.ready = native.state.characterKnown = true;
    run("reconnected", "assert(#c.chat.poll('logout') == 0); return 'done'");
    run("not-boolean", "assert(c.chat.poll()); return {done=true,chat_handoff='true'}");
    Check(native.inbox.Receive("whisper", "甲", "#停止", 5, "after", 106) == Inbox::Delivery::Ignored,
          "only a boolean true may keep the inbox open");
    std::string error;
    const auto failed = Source(R"lua(function main(c)
        if c.tick.index == 1 then assert(c.chat.poll()); return {chat_handoff=true} end
        error('failed before handoff')
    end)lua");
    Check(runtime.StartPackage("broken", failed, 0, ".", error), "start failing controller");
    Step(native, runtime);
    Check(native.inbox.Receive("whisper", "甲", "#停止", 5, "unread", 107) == Inbox::Delivery::Queued,
          "running reader must receive messages");
    Drain(native, runtime, "broken", "cancelled", "script_error");
    run("after-error", "assert(#c.chat.poll('broken') == 0); return 'done'");
}

void ChatSessions() {
    ChatHandoff();

    class ChatBoundary final : public NativeBoundary {
    public:
        Value inbox = Value::Array();
        Value receipts = Value::Array();
        int polls = 0, drops = 0, sentReads = 0;
        std::vector<std::pair<std::string, std::string>> sent;
        std::vector<MapleControl::ChatMetadata> metadata;
        std::vector<std::uint32_t> channels;

        Value PollChat() override {
            ++polls;
            return std::exchange(inbox, Value::Array());
        }

        Value SentChat() override {
            ++sentReads;
            return std::exchange(receipts, Value::Array());
        }

        void ReleaseChat() override {
            ++drops;
            inbox = Value::Array();
            receipts = Value::Array();
        }

        Value ChatInfo() const override {
            return Value::Object({{"map_name", "村庄"}, {"channel", 3}, {"exp_required", 1000}});
        }

        bool SendChat(const std::string& target, const std::string& text, const MapleControl::ChatMetadata& meta,
                      std::string& error) override {
            sent.emplace_back(target, text);
            metadata.push_back(meta);
            if (sent.size() <= 4) return true;
            error = "queue_full";
            return false;
        }

        bool ChangeChannel(std::uint32_t channel, std::string& error) override {
            channels.push_back(channel);
            if (channel != 3) return true;
            error = "same_channel";
            return false;
        }
    } native;

    TickRuntime runtime(native);
    std::string error;
    Check(runtime.StartObserverPackage("observer", Source("function main(c) assert(c.chat == nil) end"), ".", error),
          "chat observer admission: " + error);
    Start(runtime, "receiver", Source(R"lua(function main(c)
        local chat = c.chat
        if c.tick.index == 1 then
            assert(not pcall(function() c.chat = {} end))
            assert(not pcall(function() chat.poll = nil end))
            local denied, reason = chat.sent()
            assert(denied == nil and reason == "chat_busy")
            assert(#chat.poll() == 0)
            assert(chat.sent(1) == nil and #chat.sent() == 0)
            assert(c.plugins.start("chat:child", "function main(c) assert(c.chat == nil); return 'done' end"))
            -- Retained callbacks must not reach native I/O when the VM is closed.
            c.state.guard = setmetatable({}, {__gc=function()
                chat.party("outside main"); chat.change_channel(4); chat.poll(); chat.sent()
            end})
        else
            local batch = assert(chat.poll())
            assert(#batch == 2 and batch[1].id == "b" and batch[2].id == "a")
            assert(batch[1].sender == "队友" and batch[1].text == "消息" and batch[1].channel == "party")
            assert(batch[1].bytes == 4 and batch[1].created_ms == 1800000000123 and batch[2].channel == "whisper")
            local receipts = assert(chat.sent())
            assert(#receipts == 1 and receipts[1].target == "队友" and receipts[1].text == "收到")
            assert(receipts[1].source == "director" and receipts[1].reply_to == "chat_123")
            assert(#chat.sent() == 0)
            assert(#chat.poll() == 0)
        end
    end)lua"));
    Start(runtime, "sender", Source(R"lua(function main(c)
        local chat = c.chat
        local batch, err = chat.poll()
        if c.tick.index == 3 then
            assert(#batch == 0 and err == nil, "unread messages must not carry over")
            assert(#chat.sent() == 0)
            return "done"
        end
        assert(batch == nil and err == "chat_busy")
        local denied, reason = chat.sent()
        assert(denied == nil and reason == "chat_busy")
        if c.tick.index == 2 then return end
        local info = assert(chat.info())
        assert(info.map_name == "村庄" and info.channel == 3 and info.exp_required == 1000)
        assert(chat.whisper("队友", "收到"))
        assert(chat.party("就绪"))
        assert(chat.whisper("队友", "收到", {source="director", reply_to="chat_123"}))
        assert(chat.party("就绪", {source=string.rep("Z", 32), reply_to=string.rep("a_.-", 32)}))
        local ok, reason = chat.party("失败")
        assert(ok == false and reason == "queue_full")
        assert(chat.change_channel(1) and chat.change_channel(20))
        ok, reason = chat.change_channel(3)
        assert(ok == false and reason == "same_channel")
    end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "receiver", "running");
    StatusIs(runtime, "sender", "running");
    Check(native.polls == 1, "empty first poll claims the only receiver");
    native.inbox.Add(Value::Object({{"id", "b"},
                                    {"sender", "队友"},
                                    {"text", "消息"},
                                    {"channel", "party"},
                                    {"bytes", 4},
                                    {"created_ms", 1800000000123LL}}));
    native.inbox.Add(Value::Object({{"id", "a"}, {"channel", "whisper"}}));
    native.receipts.Add(
        Value::Object({{"target", "队友"}, {"text", "收到"}, {"source", "director"}, {"reply_to", "chat_123"}}));
    Step(native, runtime);
    StatusIs(runtime, "receiver", "running");
    StatusIs(runtime, "sender", "running");
    StatusIs(runtime, "observer", "running");
    StatusIs(runtime, "chat:child", "completed");
    Check(native.drops == 0, "non-receiving session must not drop chat");
    native.inbox.Add(Value::Object({{"id", "unread"}}));
    native.receipts.Add(Value::Object({{"id", "unread_sent"}}));
    runtime.Cancel("receiver", "handoff");
    StatusIs(runtime, "receiver", "cancelled", "handoff");
    Check(native.drops == 1 && native.polls == 3, "cancel releases reception and closes access outside main");
    Check(native.sentReads == 3, "only valid calls by the receiver reach sent history");
    Check(native.sent
                  == decltype(native.sent){{"队友", "收到"}, {"", "就绪"}, {"队友", "收到"}, {"", "就绪"}, {"", "失败"}}
              && native.channels == std::vector<std::uint32_t>{1, 20, 3},
          "non-owner can send UTF-8 and request one-based channels exactly once");
    Check(native.metadata[0].source == "script" && native.metadata[0].replyTo.empty()
              && native.metadata[1].source == "script" && native.metadata[1].replyTo.empty()
              && native.metadata[2].source == "director" && native.metadata[2].replyTo == "chat_123"
              && native.metadata[2].scriptId == "sender" && native.metadata[3].scriptId.empty()
              && native.metadata[3].source == std::string(32, 'Z') && native.metadata[3].replyTo.size() == 128
              && native.metadata[4].source == "script" && native.metadata[4].replyTo.empty(),
          "metadata belongs to individual calls even with identical text");
    Step(native, runtime);
    StatusIs(runtime, "sender", "completed");
    Check(native.drops == 2, "normal completion releases reception");
    Start(runtime, "broken", Source("function main(c) assert(c.chat.poll()); error('broken') end"));
    Step(native, runtime);
    StatusIs(runtime, "broken", "cancelled", "script_error");
    Check(native.drops == 3, "Lua errors must release reception");

    Start(runtime, "invalid", Source(R"lua(function main(c)
        local chat = c.chat
        for _, value in ipairs({"", 1, false, {}, "a\0b", "a\nb", "a\rb", "\255", string.rep("界", 171)}) do
            assert(chat.whisper(value, "hi") == false)
            assert(chat.whisper("user", value) == false)
            assert(chat.party(value) == false)
        end
        assert(chat.whisper(string.rep("x", 65), "hi") == false)
        assert(chat.whisper("user") == false and chat.party("hi", "extra") == false)
        for _, meta in ipairs({false, {unknown=1}, {script_id="aabb"}, {source=""}, {source=42}, {source="a b"},
                              {source=string.rep("x",33)}, {reply_to=""}, {reply_to=42}, {reply_to="a\0b"},
                              {reply_to="中文"}, {reply_to="a:b"}, {reply_to=string.rep("x",129)}}) do
            local ok, reason = chat.party("hi", meta)
            assert(ok == false and reason == "invalid_options")
            assert(chat.whisper("user", "hi", meta) == false)
        end
        assert(chat.party("hi", {}, {}) == false)
        assert(chat.poll(1) == nil and chat.info(1) == nil)
        for _, channel in ipairs({0, 21, -1, 1.5, "1", false, math.maxinteger}) do
            assert(chat.change_channel(channel) == false)
        end
        assert(chat.change_channel(1, 2) == false)
        return "done"
    end)lua"));
    Step(native, runtime);
    StatusIs(runtime, "invalid", "completed");
    Check(native.polls == 5 && native.drops == 3 && native.sent.size() == 5 && native.channels.size() == 3,
          "invalid arguments never reach chat I/O or claim ownership");

    NativeBoundary unsupported;
    TickRuntime limited(unsupported);
    for (const auto* id : {"first", "second"})
        Start(limited, id, Source(R"lua(function main(c)
            local batch, reason = c.chat.poll()
            assert(batch == nil and reason == "unsupported")
            assert(c.chat.info() == nil)
            local sent, err = c.chat.party("hello")
            assert(sent == false and err == "unsupported")
            assert(c.chat.change_channel(1) == false)
            return "done"
        end)lua"));
    Step(unsupported, limited);
    StatusIs(limited, "first", "completed");
    StatusIs(limited, "second", "completed");
}

void PluginSessions() {
    NativeBoundary native;
    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });

    Start(runtime, "host", Source(R"lua(function main(c)
  local n = c.tick.index
  if n == 1 then
    assert(c.events.publish("test.before_plugin", 1))
    local id, reason = c.plugins.start("plugin:echo:1", [[function main(c)
      local batch = assert(c.events.poll())
      assert(#batch.events == 0, "plugin must not replay pre-admission events")
      c.state.n = (c.state.n or 0) + 1
    end]], nil)
    assert(id == "plugin:echo:1", tostring(reason))
  elseif n == 2 then
    local st = c.tick.session_status("plugin:echo:1")
    assert(st and st.status == "running", "host must observe the admitted plugin")
    local id, reason = c.plugins.start("plugin:echo:1", "function main(c) end", nil)
    assert(id == nil and reason == "script_session_exists", tostring(reason))
    local bad, bad_reason = c.plugins.start("bad id", "function main(c) end")
    assert(bad == nil and bad_reason == "invalid_id", tostring(bad_reason))
    local source, source_reason = c.plugins.start("plugin:badarg:1", 5)
    assert(source == nil and source_reason == "invalid_source", tostring(source_reason))
    local empty, empty_reason = c.plugins.start("plugin:badarg:2", "")
    assert(empty == nil and empty_reason == "invalid_source", tostring(empty_reason))
    local root, root_reason = c.plugins.start("plugin:badarg:3", "function main(c) end", 7)
    assert(root == nil and root_reason == "invalid_package_root", tostring(root_reason))
    local self, self_reason = c.plugins.stop("host", "x")
    assert(self == nil and self_reason == "cannot_stop_self", tostring(self_reason))
    local missing, missing_reason = c.plugins.stop("plugin:missing:1")
    assert(missing == nil and missing_reason == "session_not_found", tostring(missing_reason))
    local observer, observer_reason = c.plugins.stop("plugin:observer")
    assert(observer == nil and observer_reason == "observer_not_stoppable", tostring(observer_reason))
  elseif n == 3 then
    local id, reason = c.plugins.start("plugin:broken:1", "this is not lua")
    assert(id == "plugin:broken:1", tostring(reason))
  elseif n == 4 then
    for i = 1, 17 do
      local id, reason = c.plugins.start("plugin:cap:" .. i, "function main(c) end")
      if i == 17 then
        assert(id == nil and reason == "plugin_start_queue_full", tostring(reason))
      else
        assert(id, tostring(reason))
      end
    end
  elseif n == 5 then
    local ok, reason = c.plugins.stop("plugin:echo:1", "plugin_stop")
    assert(ok == true, tostring(reason))
  end
end)lua"));
    {
        std::string error;
        Check(runtime.StartObserverPackage("plugin:observer", "function main(c) end", ".", error),
              "observer admission failed: " + error);
    }

    // Tick 1: the host queues the plugin; delayed admission happens at tick tail.
    Step(native, runtime);
    StatusIs(runtime, "host", "running");
    StatusIs(runtime, "plugin:echo:1", "running");

    // Tick 2: the host validates duplicate/argument/self/observer refusal paths;
    // the plugin runs and sees no pre-admission event.
    Step(native, runtime);
    StatusIs(runtime, "host", "running");
    StatusIs(runtime, "plugin:echo:1", "running");

    // Tick 3: an uncompilable plugin is admitted as a rejected session.
    Step(native, runtime);
    StatusIs(runtime, "plugin:broken:1", "rejected");
    Check(Field(runtime.CurrentStatus("plugin:broken:1"), "error").Type() == Value::Kind::String,
          "rejected plugin must project its compile error");

    // Tick 4: the per-tick admission cap admits 16 and rejects the 17th.
    Step(native, runtime);
    StatusIs(runtime, "plugin:cap:1", "running");
    StatusIs(runtime, "plugin:cap:16", "running");
    Check(runtime.CurrentStatus("plugin:cap:17").Type() == Value::Kind::Null,
          "the 17th pending start must not create a session");

    // Tick 5: host stops the plugin; cancellation releases control at tick tail.
    Step(native, runtime);
    StatusIs(runtime, "plugin:echo:1", "cancelled", "plugin_stop");
    Check(Field(runtime.CurrentStatus("plugin:echo:1"), "control_released").Boolean(),
          "stopped plugin must report released control");
}

void OwnedStopSessions() {
    SlotBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "survival", Source(R"lua(function main(c)
      ticks=(ticks or 0)+1
      assert(c.game.player.use_item(2000000))
    end)lua"));
    Start(runtime, "dynamic", Source(R"lua(function main(c)
      local p=c.game.player
      if c.tick.index==1 then
        p.move('right'); p.move('up'); assert(p.skill(1001004)); assert(p.jump()); assert(p.pickup())
      elseif c.tick.index==2 then
        p.move('left'); p.move('down'); assert(p.skill(2001004)); assert(p.jump()); assert(p.pickup())
        local before=p.status()
        assert(before.slots.attack.input_skill_id==2001004)
        assert(before.slots.jump.input_action=='jump' and before.slots.pickup.input_action=='pickup')
        assert(before.slots.item.input_item_id==2000000 and before.slots.item.session_id=='survival')
        assert(p.stop('owned')); assert(p.stop('owned'))
        local after=p.status()
        assert(after.slots.attack.input_action==nil and after.slots.jump.input_action==nil)
        assert(after.slots.pickup.input_action==nil)
        assert(after.slots.item.input_item_id==2000000 and after.slots.item.session_id=='survival')
        return 'done'
      end
    end)lua"));
    Step(native, runtime);
    Check(native.directions == std::vector<std::string>({"right", "up"})
              && native.intents[static_cast<std::size_t>(ActionSlot::Attack)].skillId == 1001004
              && native.intents[static_cast<std::size_t>(ActionSlot::Jump)].kind == ActionKind::Jump
              && native.intents[static_cast<std::size_t>(ActionSlot::Item)].itemId == 2000000
              && native.intents[static_cast<std::size_t>(ActionSlot::Pickup)].kind == ActionKind::Pickup,
          "independent sessions must commit dynamic directions/action slots beside survival item input");
    Step(native, runtime);
    Drain(native, runtime, "dynamic", "completed", "script_returned");
    Check(
        native.directions.empty()
            && native.intents[static_cast<std::size_t>(ActionSlot::Attack)].kind == ActionKind::Stop
            && native.intents[static_cast<std::size_t>(ActionSlot::Jump)].kind == ActionKind::Stop
            && native.intents[static_cast<std::size_t>(ActionSlot::Item)].itemId == 2000000
            && native.intents[static_cast<std::size_t>(ActionSlot::Pickup)].kind == ActionKind::Stop
            && native.changes.size() == 2,
        "owned stop must clear both owned axes and action drafts without committing replacements or touching survival");
    StatusIs(runtime, "survival", "running");
    auto survivalTicks = Field(Field(runtime.CurrentStatus("survival"), "tick"), "index").Number();

    Start(runtime, "combat-error", Source(R"lua(function main(c)
      local p=c.game.player
      if c.tick.index==1 then p.move('left'); assert(p.skill(3001004))
      else p.move('right'); assert(p.skill(4001004)); error('combat failed') end
    end)lua"));
    Step(native, runtime);
    Check(native.directions == std::vector<std::string>{"left"}
              && native.intents[static_cast<std::size_t>(ActionSlot::Attack)].skillId == 3001004,
          "dynamic combat must own its committed movement and skill");
    Step(native, runtime);
    Drain(native, runtime, "combat-error", "cancelled", "script_error");
    Check(native.directions.empty()
              && native.intents[static_cast<std::size_t>(ActionSlot::Attack)].kind == ActionKind::Stop
              && native.intents[static_cast<std::size_t>(ActionSlot::Item)].itemId == 2000000,
          "combat script error must release only combat input and preserve survival item input");
    StatusIs(runtime, "survival", "running");
    Check(Field(Field(runtime.CurrentStatus("survival"), "tick"), "index").Number() > survivalTicks,
          "survival session must continue advancing while combat terminates");
    survivalTicks = Field(Field(runtime.CurrentStatus("survival"), "tick"), "index").Number();

    Start(runtime, "path-error", Source(R"lua(function main(c)
      local p=c.game.player
      if c.tick.index==1 then p.move('up')
      else p.move('down'); error('path failed') end
    end)lua"));
    Step(native, runtime);
    Check(native.directions == std::vector<std::string>{"up"}, "path session must commit its own direction");
    Step(native, runtime);
    Drain(native, runtime, "path-error", "cancelled", "script_error");
    Check(native.directions.empty() && native.intents[static_cast<std::size_t>(ActionSlot::Item)].itemId == 2000000,
          "path script error must release only its direction and leave survival committed");
    StatusIs(runtime, "survival", "running");
    Check(Field(Field(runtime.CurrentStatus("survival"), "tick"), "index").Number() > survivalTicks,
          "survival session must continue advancing while pathfinding terminates");

    Start(runtime, "global-stop", Source("function main(c) assert(c.game.player.stop()); return 'done' end"));
    Step(native, runtime);
    Drain(native, runtime, "global-stop", "completed", "script_returned");
    Check(native.intents[static_cast<std::size_t>(ActionSlot::Item)].kind == ActionKind::Stop,
          "legacy no-argument stop must still clear another session's held action");
    StatusIs(runtime, "survival", "running");
    Step(native, runtime);
    Check(native.intents[static_cast<std::size_t>(ActionSlot::Item)].itemId == 2000000,
          "survival session must be able to submit again after a global stop");

    runtime.Cancel("survival", "explicit_cancel");
    Drain(native, runtime, "survival", "cancelled", "explicit_cancel");
    Check(native.intents[static_cast<std::size_t>(ActionSlot::Item)].kind == ActionKind::Stop,
          "explicit cancellation must release the surviving session's held item input");

    Start(runtime, "transaction-draft", Source(R"lua(function main(c)
      local p=c.game.player
      assert(p.auto_ap())
      assert(p.status().slots.transaction.input_action=='auto_ap')
      assert(p.stop('owned')); assert(p.stop('owned'))
      assert(p.status().slots.transaction.input_action==nil)
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "transaction-draft", "completed", "script_returned");
    Check(native.intents[static_cast<std::size_t>(ActionSlot::Transaction)].kind == ActionKind::Stop,
          "owned stop must also discard an uncommitted transaction-slot draft");
}

void ObserverSessions() {
    using BeiDouBridge::NativeCombatRewards::Parse;
    // v1.12 server's outgoing status packet, starting at the opcode.
    // 10 base EXP + 2 party + 1 equipment, not an object-disappearance event.
    unsigned char reward[36]{0x27, 0, 3, 1, 10};
    reward[20] = 2;
    reward[24] = 1;
    Check(Parse(reward, sizeof(reward)) == 13, "positive contributor EXP must count once");
    Check(Parse(reward, sizeof(reward) - 1) == 0, "truncated packets must not count");
    reward[8] = 1;
    Check(Parse(reward, sizeof(reward)) == 0, "quest or GM EXP must not count");
    reward[8] = 0;
    reward[3] = 0;
    Check(Parse(reward, sizeof(reward)) == 0, "unknown personal contribution must not count");
    reward[3] = 1;
    reward[4] = 0;
    Check(Parse(reward, sizeof(reward)) == 0, "a zero base reward must not count");
    reward[4] = 10;
    reward[7] = 0x80;
    Check(Parse(reward, sizeof(reward)) == 0, "negative EXP must not count");
    reward[7] = 0;
    reward[0] = 0xed;
    Check(Parse(reward, sizeof(reward)) == 0, "monster removal is not a reward");

    using namespace std::chrono_literals;
    NativeBoundary native;
    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });
    const std::string observer = "resident-map-heat";
    const auto source = Source(R"lua(
assert(game.player==nil and game.heat_sample==nil)
function main(c)
  assert(c.game.player==nil and c.game.heat_sample==nil)
  local world=c.game.world
  assert(not pcall(function() world.map_id=0 end))
  return {map=world.map_id, scene=c.tick.scene_generation, index=c.tick.index}
end)lua");
    std::string error;
    Check(!runtime.StartObserverPackage(std::string(32, 'a'), source, ".", error),
          "a managed observer id must stay outside the public script namespace");
    Check(runtime.StartObserverPackage(observer, source, ".", error), "observer admission failed");
    Check(!runtime.StartObserverPackage(observer, source, ".", error) && error == "script_session_exists",
          "an active observer must not be silently replaced");
    Check(runtime.Running() && !runtime.Controlling() && runtime.Statuses().Elements().empty()
              && runtime.ObserverStatuses().Elements().size() == 1,
          "an observer owns no native input gate or action-status row");
    Step(native, runtime);
    now += 1h;
    Step(native, runtime);
    StatusIs(runtime, observer, "running");
    Check(Field(runtime.CurrentStatus(observer), "resumes").Number() == 2,
          "an observer does not inherit an action deadline");

    Start(runtime, "action", Source("function main(c) c.game.player.move('right'); c.game.player.attack() end"));
    Step(native, runtime);
    Check(runtime.Controlling() && runtime.Statuses().Elements().size() == 1
              && runtime.ObserverStatuses().Elements().size() == 1 && native.intentCalls == 1
              && native.directions == std::vector<std::string>{"right"},
          "an independent control can send native input while the observer runs");
    runtime.Cancel(observer, "observer_restart");
    StatusIs(runtime, observer, "cancelled", "observer_restart");
    Check(runtime.Controlling() && native.intentCalls == 1 && native.heldCalls == 1,
          "observer cancellation leaves another session's held input untouched");
    Check(!runtime.StartObserverPackage(observer, "invalid lua !", ".", error),
          "failed load must retain the previous observer");
    const auto resumed = Source(R"lua(
function main(c)
  assert(c.previous_observation and c.previous_observation.index >= 1)
  assert(not pcall(function() c.previous_observation.index=0 end))
  assert(not pcall(function() c.previous_observation={} end))
  return {map=c.game.world.map_id, scene=c.tick.scene_generation, index=c.tick.index}
end)lua");
    Check(runtime.StartObserverPackage(observer, resumed, ".", error),
          "terminal observer must restart under the same id");
    Check(runtime.ObserverStatuses().Elements().size() == 1
              && Field(runtime.CurrentStatus(observer), "resumes").Number() == 0,
          "observer restart replaces its history with a new VM");

    runtime.CancelControls("operator_stop");
    Check(runtime.Controlling() && runtime.Running(), "native release drain must keep the action input gate closed");
    Drain(native, runtime, "action", "cancelled", "operator_stop");
    Check(runtime.Running() && !runtime.Controlling()
              && Field(runtime.CurrentStatus(observer), "resumes").Number() == 2,
          "control cancellation and native drain do not interrupt the resident observer");
    Check(!runtime.StartObserverPackage("action", source, ".", error) && error == "script_session_exists",
          "the observer cannot replace same-id action history");

    const auto heldCalls = native.heldCalls;
    const auto intentCalls = native.intentCalls;
    native.state.inGame = native.state.ready = false;
    native.state.sceneGeneration = 2;
    Step(native, runtime, true);
    StatusIs(runtime, observer, "running");
    Check(Field(runtime.CurrentStatus(observer), "resumes").Number() == 2,
          "transiently leaving the active scene pauses rather than ending observation");
    native.state.inGame = native.state.ready = true;
    native.state.mapId = 50001;
    Step(native, runtime);
    const auto result = Field(runtime.CurrentStatus(observer), "return_value");
    Check(Field(result, "map").Number() == 50001 && Field(result, "scene").Number() == 2,
          "the same observer continues on the first stable frame of the new map");
    Check(native.heldCalls == heldCalls && native.intentCalls == intentCalls,
          "observer-only frames, including transition, never touch native input setters");

    Start(runtime, "next-action", Source("function main() end"));
    runtime.CancelAll("publish_failed");
    StatusIs(runtime, observer, "cancelled", "publish_failed");
    StatusIs(runtime, "next-action", "cancelled", "publish_failed");
    Check(!runtime.Running() && !runtime.Controlling(), "fatal cancellation ends both kinds");
    native.state.character.id = 2;
    const auto isolated = Source("function main(c) assert(c.previous_observation == nil); return {ok=true} end");
    Check(runtime.StartObserverPackage(observer, isolated, ".", error), "different character starts");
    Step(native, runtime);
    StatusIs(runtime, observer, "running");
    runtime.Cancel(observer, "restart");
    native.state.instanceId = "another-instance";
    Check(runtime.StartObserverPackage(observer, isolated, ".", error), "different instance starts");
    Step(native, runtime);
    StatusIs(runtime, observer, "running");
    runtime.Cancel(observer, "restart");
    const auto fails = Source("function main(c) if c.tick.index == 1 then return {marker=42} end return 'failed' end");
    Check(runtime.StartObserverPackage(observer, fails, ".", error), "failure test starts");
    Step(native, runtime);
    Step(native, runtime);
    StatusIs(runtime, observer, "failed", "script_failed");
    const auto checkAccepted = Source("function main(c) assert(c.previous_observation.marker == 42) end");
    Check(runtime.StartObserverPackage(observer, checkAccepted, ".", error), "failure test restarts");
    Step(native, runtime);
    StatusIs(runtime, observer, "running");
}

void ObserverHeatHints() {
    using namespace std::chrono_literals;
    NativeBoundary native;
    auto now = std::chrono::steady_clock::time_point{};
    TickRuntime runtime(native, [&] { return now; });
    std::string error;
    const std::string observer = "resident-map-heat";
    const std::string key = "1:7:2:200:skill:1322005:2001005:20:130:0:3000002:0:15:20:2060000:82b69cb7";
    const auto source = Source(R"lua(
function main(c)
  assert(c.game.inventory.status=='ok' and c.game.combat_rewards.status=='ok')
  local hint=c.tick.heat_hint
  if hint then
    assert(not pcall(function() hint.key='overwritten' end))
    if hint.object_id then assert(hint.object_id==c.game.scene.monsters[1].object_id) end
  end
  return {seen=hint and hint.key or 'none', object_id=hint and hint.object_id, generation=c.tick.scene_generation}
end)lua",
                               TickGear::TenHz);
    Check(runtime.StartObserverPackage(observer, source, ".", error), "heat observer admission failed");
    const auto result = [&] { return Field(runtime.CurrentStatus(observer), "return_value"); };
    const auto resumes = [&] { return Field(runtime.CurrentStatus(observer), "resumes").Number(); };
    const auto stepAt = [&](std::chrono::milliseconds time, bool changed = false) {
        now = std::chrono::steady_clock::time_point{} + time;
        Step(native, runtime, changed);
        StatusIs(runtime, observer, "running");
    };
    stepAt(0ms);
    Start(runtime, "hunt",
          Source("local key='" + key + R"lua('
function main(c)
  assert(c.tick.heat_hint==nil and c.game.combat_rewards==nil and c.game.inventory.status=='ok')
  if c.tick.index==1 then
    game.heat_sample(key, nil)
  elseif c.tick.index==2 or c.game.world.x==42 then
    game.heat_sample(key, c.game.scene.monsters[1].object_id)
  elseif c.game.world.x==99 then
    game.heat_sample(key, 4294967295)
    for _,invalid in ipairs({0, -1, 7.5, '7', 4294967296}) do
      assert(not pcall(game.heat_sample, key, invalid))
    end
    for _,invalid in ipairs({'', 'space key', 'line\nbreak', 'x\0y', string.rep('a',257)}) do
      assert(not pcall(game.heat_sample, invalid, 7))
    end
  end
end)lua",
                 TickGear::TwentyHz));
    stepAt(10ms);
    Check(resumes() == 1, "a key-only annotation does not force a non-due observer");

    native.queries.clear();
    stepAt(60ms);
    Check(resumes() == 2 && Field(result(), "seen").Text() == key && Field(result(), "object_id").Number() == 7,
          "a target annotation reaches an earlier-admitted observer on the exact non-due host frame");
    for (const auto* domain : {"character", "world", "scene", "inventory"})
        Check(native.queries[domain] == 1, std::string("both mains must share the frame sample for ") + domain);
    Check(native.heldCalls == 0 && native.intentCalls == 0, "heat annotations do not produce native input");
    stepAt(100ms);
    Check(resumes() == 3 && Field(result(), "object_id").Number() == 7,
          "the early target sample keeps the periodic phase and remains valid until the producer actually runs again");
    stepAt(110ms);
    stepAt(200ms);
    Check(Field(result(), "seen").Text() == "none", "a producer invocation without a hint clears its prior hint");

    native.state.x = 42;
    stepAt(280ms);
    Check(Field(result(), "object_id").Number() == 7, "the target is visible before reentering the same map");
    native.state.x = 0;
    native.state.sceneGeneration = 2;
    const auto beforeTransition = resumes();
    stepAt(290ms, true);
    Check(resumes() == beforeTransition, "neither main executes in the transition frame");
    stepAt(300ms);
    Check(Field(result(), "seen").Text() == "none" && Field(result(), "generation").Number() == 2,
          "same-map reentry drops the old hint even before the producer runs again");

    native.state.x = 99;
    const auto beforeInvalid = resumes();
    stepAt(310ms);
    Check(resumes() == beforeInvalid,
          "a malformed annotation cannot wake the observer or leave an earlier valid target");
    native.state.x = 0;
    stepAt(400ms);
    StatusIs(runtime, "hunt", "running");
    Check(Field(result(), "seen").Text() == "none", "invalid annotation is not retained");

    runtime.Cancel("hunt", "replace_hunt");
    Start(runtime, "slow-clock",
          Source(R"lua(
function main(c)
  game.heat_sample('slow', c.game.scene.monsters[1].object_id)
  game.log('advance scheduler clock')
end)lua",
                 TickGear::TwentyHz));
    native.onLogs = [&] { now += 300ms; };
    stepAt(410ms);
    native.onLogs = {};
    Check(Field(result(), "seen").Text() == "slow", "same-frame evidence is never lost to a scheduling delay");
    stepAt(710ms);
    Check(Field(runtime.CurrentStatus("slow-clock"), "resumes").Number() == 1
              && Field(result(), "seen").Text() == "none",
          "a retained hint expires even when its still-running publisher has not called main again");
}

void Budgets() {
    {
        NativeBoundary native;
        TickRuntime runtime(native);
        std::string error;
        const std::string quota = "-- @tick.budget_instructions 10000\n-- @tick.overrun skip\n";
        Check(!runtime.Start("spin", Source(quota + "while true do end"), 0, error), "unbounded initialization");
        StatusIs(runtime, "spin", "rejected", "tick_overrun");
        Check(TickField(runtime, "spin", "index").Number() == 0
                  && TickField(runtime, "spin", "budget_ms").Type() == Value::Kind::Null
                  && TickField(runtime, "spin", "budget_instructions").Number() == 10000
                  && Field(runtime.CurrentStatus("spin"), "control_released").Boolean(),
              "refused start must expose its effective limit and never own input");
        Start(runtime, "quota", Source(quota + R"lua(
local function work() local n=0; for i=1,3000 do n=n+i end; return n end
local sum=work()
function main(c)
  assert(c.tick.overrun == (c.tick.index==3))
  assert(work()==sum)
  if c.tick.index==2 then while true do end end
  if c.tick.index==3 then return 'done' end
end
)lua"));
        Step(native, runtime);
        Check(TickField(runtime, "quota", "overruns").Number() == 0, "main must get a fresh instruction budget");
        Step(native, runtime);
        StatusIs(runtime, "quota", "running");
        Check(TickField(runtime, "quota", "overruns").Number() == 1, "infinite callback must yield under skip");
        Step(native, runtime);
        StatusIs(runtime, "quota", "completed");
        Start(runtime, "plain-fields", Source(quota + R"lua(
local mt={__index=function() while true do end end}
return {context={scene=setmetatable({},mt)}, main=function(c)
  if c.tick.index==1 then return setmetatable({}, mt) end
  return {done=true}
end}
)lua"));
        Step(native, runtime);
        StatusIs(runtime, "plain-fields", "running");
        Step(native, runtime);
        StatusIs(runtime, "plain-fields", "completed");
    }
    for (const bool commit : {true, false}) {
        NativeBoundary native;
        TickRuntime runtime(native);
        Start(
            runtime, "abort",
            Source(std::string("-- @tick.budget_ms 1\n-- @tick.abort_commit ") + (commit ? "true" : "false")
                   + "\nfunction main(c) c.game.player.move('right'); c.game.player.attack(); while true do end end"));
        Step(native, runtime);
        Check(native.requests.size() == (commit ? 1U : 0U) && native.delivered.empty(),
              "abort commit controls admission, not fabricated immediate dispatch");
        Check(native.desired.kind == ActionKind::Stop,
              "abort_commit admission must never leave a terminated session's action held");
        Drain(native, runtime, "abort", "cancelled", "tick_overrun");
        Check(native.delivered.empty(), "abort release before native consumption must not replay the committed input");
        Check(native.directions.empty()
                  && Field(Field(runtime.CurrentStatus("abort"), "tick"), "overruns").Number() == 1,
              "abort releases input and records its own budget overrun");
    }
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "skip", Source(R"lua(-- @tick.budget_ms 1
-- @tick.overrun skip
function main(c)
  c.state.n=(c.state.n or 0)+1
  if c.state.n==1 then c.game.player.move('right'); while true do end end
  assert(c.tick.overrun==true and c.state.n==2)
  return 'done'
end
)lua"));
    Start(runtime, "fair", Source("function main(c) c.game.log('another session ran'); return 'done' end"));
    Step(native, runtime);
    StatusIs(runtime, "skip", "running");
    StatusIs(runtime, "fair", "completed");
    Check(native.directions == std::vector<std::string>{"right"} && native.logs.size() == 1,
          "skip commits draft and does not prevent later sessions from running");
    Step(native, runtime);
    Drain(native, runtime, "skip", "completed");
    std::string error;
    const auto started = std::chrono::steady_clock::now();
    Check(
        !runtime.Start("init-loop", Source("-- @tick.budget_ms 1\n-- @tick.overrun skip\nwhile true do end"), 0, error),
        "initialization chunk must be budgeted even under skip");
    Check(std::chrono::steady_clock::now() - started < std::chrono::seconds(1),
          "top-level infinite loop cannot hang the host");
    StatusIs(runtime, "init-loop", "rejected", "tick_overrun");
    auto initFailure = runtime.CurrentStatus("init-loop");
    auto initProfile = Field(Field(initFailure, "tick"), "session_profile");
    Check(Field(initProfile, "initialization_us").Number() >= 1000 && Field(initFailure, "resumes").Number() == 0
              && Field(initFailure, "control_released").Boolean(),
          "rejected initialization must keep its measured cost separate from callbacks");
    Start(
        runtime, "deadline",
        Source(
            "-- @tick.budget_ms 1\n-- @tick.overrun skip\nfunction main(c) c.game.player.move('right'); while true do end end"),
        3);
    Step(native, runtime);
    std::this_thread::sleep_for(std::chrono::milliseconds(4));
    Step(native, runtime, true);
    Drain(native, runtime, "deadline", "cancelled", "time_limit");
}

void SessionStatusObservation() {
    NativeBoundary native;
    TickRuntime runtime(native);
    const std::string id = "0123456789abcdef0123456789abcdef";
    Start(runtime, id, Source(R"lua(function main(c)
      c.game.player.move('right')
      return true, {kind='portal_pending', scene_generation=5}
    end)lua"));
    Start(runtime, "reader", Source(R"lua(function main(c)
      local id = '0123456789abcdef0123456789abcdef'
      assert(not pcall(c.tick.session_status, 'bad'))
      assert(c.tick.session_status('ffffffffffffffffffffffffffffffff') == nil)
      if c.tick.index == 1 then
        local initial = c.tick.session_status(id)
        assert(initial and initial.status == 'running' and initial.control_released,
               'uncommitted movement draft must not be treated as native ownership')
        local reason = initial.accepted_return_reason
        assert(reason.kind == 'portal_pending' and reason.scene_generation == 5)
        reason.scene_generation = 99
        assert(c.tick.session_status(id).accepted_return_reason.scene_generation == 5)
        return
      end
      local s = c.tick.session_status(id)
      assert(s and s.status == 'running' and not s.control_released)
      s.status = 'forged'
      assert(c.tick.session_status(id).status == 'running')
    end)lua"));
    Step(native, runtime);
    native.Advance();
    native.rejectClear = true;
    runtime.Cancel(id, "explicit_cancel");
    Step(native, runtime);
    StatusIs(runtime, "reader", "running");
    native.rejectClear = false;
    runtime.Cancel("reader", "explicit_cancel");
    Drain(native, runtime, id, "cancelled", "explicit_cancel");
    ++native.state.sceneGeneration;
    Step(native, runtime, true);
    Start(runtime, "verify", Source(R"lua(function main(c)
      local s = c.tick.session_status('0123456789abcdef0123456789abcdef')
      assert(s and s.status == 'cancelled' and s.control_released)
      assert(s.accepted_return_reason.kind == 'portal_pending', 'accepted reason survives release and cancellation')
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "verify", "completed");
    native.state.character.id = 2;
    Step(native, runtime, true);
    Start(runtime, "other-role", Source(R"lua(function main(c)
      assert(c.tick.session_status('0123456789abcdef0123456789abcdef') == nil)
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "other-role", "completed");

    native.state.character.id = 1;
    native.state.instanceId = "another-instance";
    Step(native, runtime, true);
    Start(runtime, "other-instance", Source(R"lua(function main(c)
      assert(c.tick.session_status('0123456789abcdef0123456789abcdef') == nil)
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "other-instance", "completed");

    native.state.instanceId = "tick-contract";
    Step(native, runtime, true);
    native.state.characterKnown = false;
    Start(runtime, "unknown-role", Source(R"lua(function main(c)
      assert(c.tick.session_status('0123456789abcdef0123456789abcdef') == nil)
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "unknown-role", "completed");

    native.state.characterKnown = true;
    const std::string failedId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    Start(runtime, failedId, Source(R"lua(function main(c)
      if c.tick.index == 1 then return true, 'accepted earlier' end
      return 'failed', 'sample reason'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, failedId, "failed", "script_failed");
    Start(runtime, "reason-reader", Source(R"lua(function main(c)
      local s = c.tick.session_status('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')
      assert(s and s.status == 'failed' and s.control_released and s.return_reason == 'sample reason')
      assert(s.accepted_return_reason == 'accepted earlier')
      return 'done'
    end)lua"));
    Step(native, runtime);
    Drain(native, runtime, "reason-reader", "completed");
}

void Lifecycle() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "release", Source("function main(c) if c.tick.index==1 then c.game.player.move('right') end end"));
    Step(native, runtime);
    native.Advance();
    native.rejectClear = true;
    runtime.Cancel("release", "explicit_cancel");
    StatusIs(runtime, "release", "running");
    Check(!Field(runtime.CurrentStatus("release"), "control_released").Boolean(),
          "rejected keyup is not release confirmation");
    Step(native, runtime);
    StatusIs(runtime, "release", "running");
    native.rejectClear = false;
    Step(native, runtime);
    StatusIs(runtime, "release", "running");
    Step(native, runtime);
    StatusIs(runtime, "release", "cancelled", "explicit_cancel");
    Check(native.releases == 0, "direction release uses its own consumption fence, not action release");

    for (const auto& change : {"instance", "character", "left"}) {
        NativeBoundary io;
        TickRuntime engine(io);
        Start(engine, change, Source("function main(c) c.game.player.move('right'); c.game.player.attack() end"));
        Step(io, engine);
        if (std::string(change) == "instance")
            io.state.instanceId = "other";
        else if (std::string(change) == "character")
            io.state.character.id = 2;
        else
            io.state.inGame = io.state.ready = false;
        Step(io, engine, true);
        Drain(io, engine, change, "cancelled",
              std::string(change) == "instance"    ? "instance_changed"
              : std::string(change) == "character" ? "character_changed"
                                                   : "left_game");
        Check(io.desired.kind == ActionKind::Stop && io.directions.empty(),
              "identity or game loss clears both owned direction and action");
    }
    for (const auto& ending : {"done", "error", "abort"}) {
        NativeBoundary io;
        TickRuntime engine(io);
        const auto endingCode = std::string(ending) == "done"    ? "return 'done'"
                                : std::string(ending) == "error" ? "error('failed')"
                                                                 : "while true do end";
        Start(engine, ending,
              Source(std::string("-- @tick.budget_ms 1\nfunction main(c) if c.tick.index==1 then ")
                     + "c.game.player.move('right'); c.game.player.attack() else " + endingCode + " end end"));
        Step(io, engine);
        Step(io, engine); // A starts before main terminates: release must not erase it.
        Check(io.actionActive && io.desired.kind == ActionKind::Stop && !io.ActionIntentSettled(),
              "all completion paths clear held input and wait for native acknowledgement, not animation");
        Drain(io, engine, ending, std::string(ending) == "done" ? "completed" : "cancelled",
              std::string(ending) == "done"    ? "script_returned"
              : std::string(ending) == "error" ? "script_error"
                                               : "tick_overrun");
        Check(io.actionActive && io.delivered.size() == 1 && io.directions.empty(),
              "terminal publication must neither wait for nor interrupt an already-started action");
        Check(!engine.Running() && Field(Field(engine.CurrentStatus(ending), "player"), "busy").Boolean(),
              "a terminal session may still observe an actual native animation");
        io.Complete(); // No Runtime Tick: historical status must read fresh native facts.
        const auto idle = Field(engine.CurrentStatus(ending), "player");
        Check(!Field(idle, "busy").Boolean() && Field(idle, "phase").Text() == "idle"
                  && Field(idle, "action").Type() == Value::Kind::Null,
              "native animation completion must refresh busy/phase even after every session is terminal");
        io.state.actionIdle = Fact::Unknown;
        const auto unknown = Field(engine.CurrentStatus(ending), "player");
        Check(Field(unknown, "busy").Type() == Value::Kind::Null && Field(unknown, "phase").Text() == "unknown",
              "a historical status must preserve a newly unknown idle fact without running Lua again");
    }
    for (const bool cancel : {false, true}) {
        NativeBoundary io;
        TickRuntime engine(io);
        Start(engine, "before-consume",
              Source(std::string("function main(c) c.game.player.use_item(2000000); ")
                     + (cancel ? "end" : "return 'done' end")));
        Step(io, engine);
        if (cancel) engine.Cancel("before-consume", "explicit_cancel");
        Drain(io, engine, "before-consume", cancel ? "cancelled" : "completed");
        io.Complete();
        for (int i = 0; i < 3; ++i) Step(io, engine);
        Check(io.desired.kind == ActionKind::Stop && io.delivered.empty(),
              "ending before native consumption cannot preserve or later replay a held input");
    }

    NativeBoundary scene;
    TickRuntime changing(scene);
    Start(changing, "scene", Source(R"lua(function main(c)
  if c.tick.index==1 then c.game.player.move('right'); c.game.player.attack()
  elseif c.tick.index==2 then assert(c.game.player.use_item(2000000)) end
end)lua"));
    Step(scene, changing);
    Step(scene, changing); // Old-scene A has started; B is held but not admitted.
    ++scene.state.sceneGeneration;
    ++scene.state.mapId;
    Step(scene, changing);
    Check(scene.directions.empty() && scene.desired.kind == ActionKind::Stop
              && Field(changing.CurrentStatus("scene"), "resumes").Number() == 2,
          "scene transition clears direction and action and skips only that Lua frame");
    scene.Complete();
    for (int i = 0; i < 3; ++i) Step(scene, changing);
    Check(scene.directions.empty() && scene.requests.size() == 2 && scene.delivered.size() == 1
              && Field(changing.CurrentStatus("scene"), "resumes").Number() == 5,
          "stable frames never replay old-scene B after the previous animation completes");
    changing.CancelAll("explicit_cancel");
}

void Reentrancy() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Start(runtime, "reentrant",
          Source("function main(c) assert(c.tick.index==1); c.game.log('once'); c.game.player.attack() end"));
    int callbacks = 0;
    native.onIntent = [&] {
        ++callbacks;
        runtime.Tick();
        std::string error;
        Check(!runtime.Start("nested", Source("function main() end"), 0, error) && error == "tick_runtime_busy",
              "native callback cannot mutate session storage during submission");
        runtime.Cancel("reentrant", "callback_cancel");
    };
    native.onRelease = [&] {
        runtime.Tick();
        runtime.Cancel("reentrant", "second_cancel");
    };
    native.onLogs = [&] { runtime.Tick(); };
    Step(native, runtime);
    Check(callbacks == 1 && native.requests.size() == 1 && native.releases == 1,
          "reentrant callback is deferred until submission safely completes");
    Drain(native, runtime, "reentrant", "cancelled", "callback_cancel");
    Check(Field(runtime.CurrentStatus("reentrant"), "resumes").Number() == 1,
          "native callback never recursively calls Lua");
}

void Profiling() {
    NativeBoundary native;
    TickRuntime runtime(native);
    Step(native, runtime);
    auto profile = runtime.Profile();
    Check(Field(profile, "host_tick_calls").Number() == 1 && Field(profile, "active_frames").Number() == 0,
          "idle host calls must be visible without becoming active frames");
    Check(native.queries.empty() && Field(Field(profile, "refresh_core"), "samples").Number() == 0,
          "idle profiling must not add native observations");
    Start(runtime, "profile", Source("function main(c) end"));
    const auto init =
        Field(Field(Field(runtime.CurrentStatus("profile"), "tick"), "session_profile"), "initialization_us");
    Check(init.Type() == Value::Kind::Number && init.Number() >= 0, "successful entry must measure initialization");
    std::string loadError;
    Check(!runtime.Start("broken-entry", "function (", 0, loadError)
              && Field(Field(Field(runtime.CurrentStatus("broken-entry"), "tick"), "session_profile"),
                       "initialization_us")
                         .Type()
                     == Value::Kind::Null,
          "a compile error must not invent an initialization sample");
    Check(Field(Field(runtime.Profile(), "refresh_core"), "samples").Number() == 0,
          "session initialization must not be counted as host-tick sampling");
    Step(native, runtime);
    Step(native, runtime, true);
    profile = runtime.Profile();
    Check(Field(profile, "scope").Text() == "runtime_lifetime" && Field(profile, "host_tick_calls").Number() == 3
              && Field(profile, "active_frames").Number() == 2,
          "profile must distinguish all host calls from active processing");
    Check(Field(Field(profile, "observe"), "samples").Number() == 2
              && Field(Field(profile, "refresh_core"), "samples").Number() == 1,
          "transition frames copy the host state but must not refresh Lua domains");
    Check(Field(Field(profile, "tick"), "samples").Number() == 3, "whole-tick timing includes the idle early return");
    Check(Field(Field(profile, "lua"), "samples").Number() == 1,
          "Lua timing counts main calls, not initialization or transition frames");
    for (const char* phase : {"tick", "observe", "refresh_core", "lua"}) {
        const auto timing = Field(profile, phase);
        Check(Field(timing, "total_us").Number() >= Field(timing, "max_us").Number()
                  && Field(timing, "max_us").Number() >= 0,
              "inclusive timing aggregates must remain nonnegative and bounded by their total");
    }
    Check(Field(Field(runtime.CurrentStatus("profile"), "tick"), "profile").Dump() == profile.Dump(),
          "session status must identify the same runtime aggregate, not claim exclusive cost");
    auto entryProfile = Field(Field(Field(runtime.CurrentStatus("profile"), "tick"), "session_profile"), "phases");
    Check(Field(Field(Field(runtime.CurrentStatus("profile"), "tick"), "session_profile"), "initialization_us").Dump()
              == init.Dump(),
          "ticks must not replace the initialization sample");
    Check(Field(Field(entryProfile, "entry"), "samples").Number() == 1,
          "unmarked main calls must still close the session entry phase");

    NativeBoundary phaseNative;
    TickRuntime phaseRuntime(phaseNative);
    Start(phaseRuntime, "phase", Source(R"lua(function main(c)
  c.tick.profile_mark('world')
  c.tick.profile_mark('publish')
  return 'done'
end)lua"));
    Step(phaseNative, phaseRuntime);
    Drain(phaseNative, phaseRuntime, "phase", "completed");
    auto sessionProfile = Field(Field(phaseRuntime.CurrentStatus("phase"), "tick"), "session_profile");
    Check(Field(sessionProfile, "scope").Text() == "session"
              && Field(sessionProfile, "last_overrun_phase").Type() == Value::Kind::Null,
          "phase profile must be session-scoped and not invent an overrun phase");
    auto phases = Field(sessionProfile, "phases");
    Check(phases.Members().size() == 12 && Field(Field(phases, "entry"), "samples").Number() == 1
              && Field(Field(phases, "world"), "samples").Number() == 1
              && Field(Field(phases, "publish"), "samples").Number() == 1,
          "fixed phases must record entry and explicit marks exactly once");
    for (const char* name : {"entry", "world", "publish"}) {
        const auto timing = Field(phases, name);
        const auto histogram = Field(timing, "histogram");
        std::uint64_t bucketSamples = 0;
        for (const auto& bucket : histogram.Members())
            bucketSamples += static_cast<std::uint64_t>(bucket.second.Number());
        Check(bucketSamples == static_cast<std::uint64_t>(Field(timing, "samples").Number())
                  && Field(timing, "total_us").Number() >= Field(timing, "max_us").Number(),
              "phase histogram must account for every bounded timing sample");
    }

    Start(phaseRuntime, "phase-isolated", Source("function main(c) return 'done' end"));
    Step(phaseNative, phaseRuntime);
    Drain(phaseNative, phaseRuntime, "phase-isolated", "completed");
    const auto isolatedPhases =
        Field(Field(Field(phaseRuntime.CurrentStatus("phase-isolated"), "tick"), "session_profile"), "phases");
    Check(Field(Field(isolatedPhases, "entry"), "samples").Number() == 1
              && Field(Field(isolatedPhases, "world"), "samples").Number() == 0,
          "phase aggregates must not leak between sessions in the same runtime");

    Start(phaseRuntime, "phase-error", Source("function main(c) c.tick.profile_mark('world'); error('bad') end"));
    Step(phaseNative, phaseRuntime);
    Drain(phaseNative, phaseRuntime, "phase-error", "cancelled", "script_error");
    Check(
        Field(Field(Field(Field(Field(phaseRuntime.CurrentStatus("phase-error"), "tick"), "session_profile"), "phases"),
                    "world"),
              "samples")
                .Number()
            == 1,
        "Lua errors must close the active phase");

    Start(phaseRuntime, "phase-invalid", Source("function main(c) c.tick.profile_mark('unbounded') end"));
    Step(phaseNative, phaseRuntime);
    Drain(phaseNative, phaseRuntime, "phase-invalid", "cancelled", "script_error");
    Check(Field(phaseRuntime.CurrentStatus("phase-invalid"), "error").Text().find("undefined tick profile phase")
              != std::string::npos,
          "phase names outside the fixed whitelist must be rejected");

    Start(phaseRuntime, "phase-overrun", Source(R"lua(-- @tick.budget_ms 1
-- @tick.overrun skip
function main(c) c.tick.profile_mark('hunt'); while true do end end
)lua"));
    Step(phaseNative, phaseRuntime);
    StatusIs(phaseRuntime, "phase-overrun", "running");
    sessionProfile = Field(Field(phaseRuntime.CurrentStatus("phase-overrun"), "tick"), "session_profile");
    Check(Field(sessionProfile, "last_overrun_phase").Text() == "hunt"
              && Field(Field(Field(sessionProfile, "phases"), "hunt"), "samples").Number() == 1,
          "skip overruns must close and attribute the interrupted phase");
    phaseRuntime.Cancel("phase-overrun", "test_complete");
    Drain(phaseNative, phaseRuntime, "phase-overrun", "cancelled", "test_complete");

    phaseNative.onDomain = [](const std::string& domain) {
        if (domain == "inventory") std::this_thread::sleep_for(std::chrono::milliseconds(15));
    };
    Start(phaseRuntime, "phase-blocking", Source(R"lua(-- @tick.budget_ms 5
-- @tick.overrun skip
function main(c)
  c.tick.profile_mark('world')
  local inventory = c.game.inventory
  c.tick.profile_mark('publish')
  return inventory.status
end
)lua"));
    Step(phaseNative, phaseRuntime);
    phaseNative.onDomain = {};
    StatusIs(phaseRuntime, "phase-blocking", "running");
    sessionProfile = Field(Field(phaseRuntime.CurrentStatus("phase-blocking"), "tick"), "session_profile");
    Check(
        Field(sessionProfile, "last_overrun_phase").Text() == "world"
            && Field(Field(Field(sessionProfile, "phases"), "world"), "samples").Number() == 1
            && Field(Field(Field(sessionProfile, "phases"), "publish"), "samples").Number() == 1,
        "a blocking native observation must remain attributed to the phase that crossed the budget before a later mark");
    phaseRuntime.Cancel("phase-blocking", "test_complete");
    Drain(phaseNative, phaseRuntime, "phase-blocking", "cancelled", "test_complete");
}

void MotionObservations() {
    static_assert(std::is_base_of<MovableObject, Character>::value, "self is a movable object");
    static_assert(std::is_base_of<MovableObject, OtherPlayer>::value, "other players share the base");
    static_assert(std::is_base_of<MovableObject, Monster>::value, "monsters share the base");
    static_assert(std::is_base_of<MovableObject, Npc>::value, "NPCs share the base");
    static_assert(std::is_base_of<MovableObject, Projectile>::value, "projectiles share the base");
    static_assert(std::is_base_of<MovableObject, Drop>::value, "moving drops share the base");
    NativeBoundary native;
    native.state.monsters.front().velocity = {MotionVector::Source::Native, -25, 5};
    OtherPlayer other;
    other.reference = "other";
    other.SetPosition(9, 8);
    other.velocity = {MotionVector::Source::Native, 13, -7};
    native.state.playersKnown = true;
    native.state.players.push_back(other);
    Npc npc;
    npc.objectId = 12;
    npc.templateId = 1000;
    npc.SetPosition(14, 15);
    npc.velocity.source = MotionVector::Source::Native; // observed zero, not a default unknown
    native.state.npcsKnown = true;
    native.state.npcs.push_back(npc);
    Drop drop;
    drop.objectId = 23;
    drop.SetPosition(24, 25);
    drop.velocity = {MotionVector::Source::NativeUpdateDelta, 2, 3, 8};
    native.state.dropsKnown = true;
    native.state.drops.push_back(drop);
    Projectile projectile;
    projectile.SetPosition(34, 35);
    projectile.velocity = {MotionVector::Source::NativeUpdateDelta, 200, -50, 8};
    native.state.projectilesKnown = true;
    native.state.projectilesComplete = Fact::False;
    native.state.projectiles.push_back(projectile);
    native.state.character.velocity.source = MapleControl::MotionVector::Source::Native;
    native.state.character.velocity.x = 100;
    native.state.character.velocity.y = -200;
    native.state.character.physics.known = true;
    native.state.character.physics.updateIdKnown = true;
    native.state.character.physics.updateId = 7;
    native.state.character.physics.stepMsKnown = true;
    native.state.character.physics.stepMs = 30;
    native.state.character.physics.positionKnown = true;
    native.state.character.physics.x = 2147.125;
    native.state.character.physics.y = 1239.0;
    native.state.character.physics.velocityKnown = true;
    native.state.character.physics.velocityX = 125.0;
    native.state.character.physics.velocityY = 0.0;
    native.state.character.physics.onGround = Fact::True;
    native.state.character.movement.known = true;
    native.state.character.movement.model = "contract_reference";
    native.state.character.movement.maxSpeed = 100;
    native.state.character.movement.maxJumpHeight = 75;
    native.state.character.movement.effectiveSpeed = 100;
    native.state.character.movement.effectiveJump = 100;
    TickRuntime runtime(native);
    Start(runtime, "motion", Source(R"lua(
function main(c)
  local w=c.game.character; local movement=w.movement
  assert(c.game.world.velocity==nil and c.game.world.on_ground==nil)
  assert(w.x~=nil and w.y~=nil and w.native_updates~=nil)
  if c.tick.index==1 then
    local physics=w.physics
    assert(physics~=nil and physics.update_id==7 and physics.step_ms==30)
    assert(physics.x==2147.125 and physics.y==1239.0)
    assert(physics.velocity.x==125.0 and physics.velocity.y==0.0)
    assert(physics.on_ground==true)
    assert(w.x~=physics.x and w.y~=physics.y) -- display snapshot is another reference point
    assert(w.velocity.source=='native' and w.velocity.x==100 and w.velocity.y==-200)
    assert(movement.kind=='model' and movement.model=='contract_reference')
    assert(movement.max_speed==100 and movement.max_jump_height==75)
    assert(movement.effective_speed==100 and movement.effective_jump==100)
    assert(movement.conditions=='stationary_flat_ground_normal')
    local scene=c.game.scene
    assert(scene.monsters[1].velocity.x==-25 and scene.monsters[1].velocity.y==5)
    assert(scene.players[1].velocity.x==13 and scene.players[1].velocity.y==-7)
    assert(scene.npcs[1].velocity.x==0 and scene.npcs[1].velocity.y==0)
    assert(scene.npcs[1].ref=='native-npc-reference')
    assert(scene.drops[1].velocity.x==2 and scene.drops[1].velocity.y==3)
    assert(scene.projectiles[1].x==34 and scene.projectiles[1].velocity.x==200)
    assert(scene.projectiles[1].velocity.source=='native_update_delta')
    assert(scene.projectiles[1].velocity.interval_ms==8 and scene.projectiles_complete==false)
  elseif c.tick.index==2 then
    local physics=w.physics
    assert(physics~=nil and physics.update_id==8 and physics.step_ms==30)
    assert(physics.x==nil and physics.y==nil and physics.velocity==nil and physics.on_ground==nil)
    assert(w.velocity.x==-10 and w.velocity.y==0 and movement.max_speed==127.5)
    assert(c.game.scene.monsters[1].velocity==nil)
    assert(c.game.scene.npcs[1].velocity.x==0 and c.game.scene.npcs[1].ref==nil)
  elseif c.tick.index==3 then
    assert(w.velocity==nil and movement==nil and w.physics==nil)
    assert(c.game.scene.players==nil) -- unreadable membership is not an empty collection
    return 'done'
  end
end
)lua"));
    Step(native, runtime);
    StatusIs(runtime, "motion", "running");
    native.state.character.velocity.x = -10;
    native.state.character.velocity.y = 0;
    native.state.character.movement.maxSpeed = 127.5;
    // One record may exist while its individual facts stay unknown.
    native.state.character.physics = {};
    native.state.character.physics.known = true;
    native.state.character.physics.updateIdKnown = true;
    native.state.character.physics.updateId = 8;
    native.state.character.physics.stepMsKnown = true;
    native.state.character.physics.stepMs = 30;
    native.state.monsters.front().velocity = {};
    native.nativeNpcDomain = false;
    Step(native, runtime);
    StatusIs(runtime, "motion", "running");
    native.state.character.velocity = {};
    native.state.character.movement = {};
    native.state.character.physics = {};
    native.state.playersKnown = false;
    Step(native, runtime);
    Drain(native, runtime, "motion", "completed");
    native.state.character.velocity.source = MapleControl::MotionVector::Source::Native;
    native.state.character.movement.known = true;
    native.state.character.physics.known = true;
    native.state.character.physics.positionKnown = true;
    native.state.character.physics.x = 1;
    native.state.character.physics.y = 2;
    native.state.playersKnown = true;
    for (const auto& field :
         {"game.character.velocity.x", "game.character.physics.x", "game.character.movement.max_speed",
          "game.scene.players[1].velocity.x", "game.scene.npcs[1].velocity.x", "game.scene.drops[1].velocity.x",
          "game.scene.projectiles[1].velocity.x"}) {
        const std::string id = field;
        Start(runtime, id, Source("function main(c) " + id + "=0 end"));
        Step(native, runtime);
        StatusIs(runtime, id, "cancelled", "script_error");
        Check(Field(runtime.CurrentStatus(id), "error").Text().find("read-only") != std::string::npos,
              "nested motion data must reject writes, not fail because a field is missing");
    }
}

void CalibrationExample(const std::string& path) {
    std::ifstream input(path);
    Check(input.good(), "compiled calibration script required");
    const std::string source{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    using Clock = std::chrono::steady_clock;
    NativeBoundary native;
    native.calibration = true;
    native.state.monstersKnown = true;
    native.state.monsters.clear(); // calibration refuses a non-empty monster list
    native.state.character.movement.known = true;
    native.state.character.movement.model = "contract_reference";
    native.state.character.movement.maxSpeed = 125;
    native.state.character.movement.maxJumpHeight = 75;
    native.state.character.movement.effectiveSpeed = 100;
    native.state.character.movement.effectiveJump = 100;
    auto now = Clock::time_point(std::chrono::seconds(100));
    TickRuntime runtime(native, [&] { return now; });
    Start(runtime, "calibration", source);
    for (int i = 0; i < 500 && runtime.Running(); ++i) {
        now += std::chrono::milliseconds(16);
        Step(native, runtime);
    }
    StatusIs(runtime, "calibration", "completed", "script_returned");
    Check(native.directions.empty(), "calibration session releases its own direction");
    const std::string prefix = "BEIDOU_MOTION_CAL v1 ";
    std::size_t records = 0;
    bool ended = false, completed = false, timedOut = false, jumpUsed = false, airborne = false;
    for (const auto& line : native.logs) {
        const auto marker = line.find(prefix);
        Check(marker != std::string::npos, "calibration log lines use the stable prefix");
        const auto record = line.substr(marker + prefix.size());
        std::cout << record << '\n';
        ++records;
        jumpUsed = jumpUsed || record.find("\"input\":\"jump\"") != std::string::npos
                   || record.find("\"input\":\"right_jump\"") != std::string::npos
                   || record.find("\"input\":\"left_jump\"") != std::string::npos;
        airborne = airborne || record.find("\"phase\":\"air\"") != std::string::npos
                   || record.find("\"phase\":\"air_reverse\"") != std::string::npos;
        if (record.find("\"event\":\"end\"") != std::string::npos) {
            ended = true;
            completed = record.find("\"finish_reason\":\"scenario_completed\"") != std::string::npos;
        }
        timedOut = timedOut || record.find("\"finish_reason\":\"timeout\"") != std::string::npos;
    }
    Check(records >= 4, "calibration emits begin, bounded samples and end");
    Check(ended && completed && !timedOut,
          "calibration scenario must complete by its scenario, not the script timeout");
    // A jump scenario must actually observe the airborne phase; the ground-only
    // scenarios do not submit jump input and stay unaffected.
    Check(!jumpUsed || airborne, "jump calibration must record the airborne phase");
}

void HeldSkillExample(const std::string& path) {
    std::ifstream input(path);
    Check(input.good(), "compiled held-skill example required");
    const std::string source{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    for (const bool animation : {false, true}) {
        NativeBoundary native;
        native.startsAnimation = animation;
        auto now = std::chrono::steady_clock::time_point(std::chrono::seconds(100));
        TickRuntime runtime(native, [&] { return now; });
        Start(runtime, "held-skill-example", source);
        Step(native, runtime);
        Check(native.desired.skillId == 1001004 && native.requests.size() == 1,
              "the example must set its selected skill once on first invocation");
        now += std::chrono::milliseconds(50);
        Step(native, runtime);
        now += std::chrono::milliseconds(49);
        Step(native, runtime);
        Check(native.desired.skillId == 1001004 && native.intentCalls == 1 && native.delivered.size() == 1,
              "the example holds input before its explicit duration without replaying native updates");
        now += std::chrono::milliseconds(2);
        Step(native, runtime);
        Check(native.desired.kind == ActionKind::Stop && !native.ActionIntentSettled() && runtime.Running()
                  && !Field(runtime.CurrentStatus("held-skill-example"), "control_released").Boolean(),
              "done withdraws input but Runtime cannot publish completion before native release");
        Step(native, runtime);
        Check(runtime.Running() && TickField(runtime, "held-skill-example", "index").Number() == 4,
              "Runtime must wait on its native fence without calling Lua again to poll release");
        Step(native, runtime);
        StatusIs(runtime, "held-skill-example", "completed", "script_returned");
        Check(Field(runtime.CurrentStatus("held-skill-example"), "control_released").Boolean()
                  && TickField(runtime, "held-skill-example", "index").Number() == 4 && native.actionActive == animation
                  && native.intentCalls == 2,
              "Runtime confirms release after done with or without an ongoing native animation");
    }
}

void JumpAttackExample(const std::string& path, const std::string& direction) {
    std::ifstream input(path);
    Check(input.good(), "compiled example required");
    const std::string source{std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    for (bool groundKnown : {true, false}) {
        NativeBoundary native;
        native.state.onGround = groundKnown ? Fact::True : Fact::Unknown;
        native.state.character.velocity.source = MapleControl::MotionVector::Source::Native;
        native.state.character.movement.known = true;
        native.state.character.movement.model = "contract_reference";
        native.state.character.movement.maxSpeed = 100;
        native.state.character.movement.maxJumpHeight = 75;
        TickRuntime runtime(native);
        Start(runtime, "example", source, 2000);
        Step(native, runtime);
        if (!groundKnown) {
            StatusIs(runtime, "example", "cancelled", "script_error");
            Check(native.requests.empty() && native.changes.empty(),
                  "unknown ground facts must not be replaced with a positional landing guess");
            continue;
        }
        const std::vector<std::string> expected{direction};
        Check(native.requests.empty() && native.directions == expected,
              "the example must run up, not jump from rest with its first move");
        const double sign = direction == "right" ? 1 : -1;
        native.state.x = sign * 100;
        native.state.character.velocity.x = sign * 50;
        for (int i = 0; i < 4; ++i) Step(native, runtime);
        Check(native.requests.empty(), "distance or a low-speed plateau must not trigger takeoff");
        native.state.character.velocity.x = -sign * 100;
        Step(native, runtime);
        Check(native.requests.empty(), "speed in the wrong direction must not satisfy run-up");
        native.state.character.velocity.x = sign * 99.5;
        Step(native, runtime);
        Check(native.requests.size() == 1 && native.requests[0].kind == ActionKind::Jump,
              "the example must jump once its directed speed approaches the current reference");
        Check(native.directions == expected && native.changes.size() == 1,
              "jump must not pause the selected movement direction");

        // Supply external native animation/ground facts, not simulated game success:
        // jump animation can end while the character is still above the floor.
        native.state.y = -20;
        native.state.character.velocity = {};
        native.state.character.movement = {}; // air/landing do not depend on these facts
        native.state.onGround = groundKnown ? Fact::False : Fact::Unknown;
        Step(native, runtime);
        native.Complete();
        for (int i = 0; i < 16 && native.requests.size() < 2; ++i) Step(native, runtime);
        Check(native.requests.size() == 2 && native.requests.back().kind == ActionKind::Attack,
              "example must set its attack intent after liftoff, before landing");
        Check(native.directions == expected && native.changes.size() == 1,
              "air attack must preserve uninterrupted movement");
        native.allowStart = false;
        for (int i = 0; i < 3; ++i) Step(native, runtime);
        Check(native.desired.kind == ActionKind::Attack && native.delivered.size() == 1
                  && !native.Result(ActionSlot::Attack).dispatched && native.directions == expected,
              "airborne facts and the previous jump dispatch cannot withdraw an unstarted attack");
        native.allowStart = true;
        Step(native, runtime);
        Check(native.delivered.size() == 2 && native.active.kind == ActionKind::Attack
                  && native.desired.kind == ActionKind::Stop && native.actionActive,
              "only the actual native attack and dispatch permit withdrawal without interrupting its animation");
        native.Complete();
        for (int i = 0; i < 8; ++i) Step(native, runtime);
        Check(runtime.Running() && native.directions == expected && native.requests.size() == 2,
              "native action idle is not landing and must not resend the attack intent");

        native.state.y = 0;
        native.state.onGround = Fact::Unknown;
        native.advanceCharacter = false;
        for (int i = 0; i < 4; ++i) Step(native, runtime);
        Check(runtime.Running() && native.directions == expected,
              "repeated equal-height render samples cannot replace a missing native ground fact");
        native.advanceCharacter = true;
        native.state.onGround = Fact::True;
        for (int i = 0; i < 32 && runtime.Running(); ++i) {
            Step(native, runtime);
            if (native.directions.empty()) {
                // Restore the facts needed to confirm stopping, after actual landing release.
                native.state.character.velocity = {MotionVector::Source::Native, 0, 0};
                native.state.character.movement.known = true;
                native.state.character.movement.maxSpeed = 100;
            }
        }
        StatusIs(runtime, "example", "completed", "script_returned");
        Check(native.changes == std::vector<std::vector<std::string>>{expected, {}},
              "movement must have exactly one keydown and one final landing release");
        Check(Field(runtime.CurrentStatus("example"), "control_released").Boolean(),
              "example completed before native direction release was consumed");
        Check(native.delivered.size() == 2, "jump and attack intent must both reach the native consumer");
    }
}

void ResultsAndInputBlock() {
    NativeBoundary native;
    native.dialogOpen = true;
    TickRuntime runtime(native);
    std::string error;
    const auto source = Source(R"lua(
function main(c)
    local status = c.game.player.status()
    assert(status.blocked_reason == "dialog_open")
    game.log("visible diagnostic")
    return "failed", "script requested failure"
end
)lua");
    Check(runtime.Start("return-failure", source, 0, error), "failure sample starts: " + error);
    Step(native, runtime);
    StatusIs(runtime, "return-failure", "failed", "script_failed");
    const auto status = runtime.CurrentStatus("return-failure");
    Check(Field(status, "return_value").Text() == "failed"
              && Field(status, "return_reason").Text() == "script requested failure",
          "script return values and failure reason stay visible in terminal status: " + status.Dump());
    const auto logTail = Field(status, "log_tail");
    Check(logTail.Type() == Value::Kind::Array && logTail.Elements().size() == 1
              && logTail.Elements()[0].Text() == "visible diagnostic",
          "game.log tail stays available in script status: " + status.Dump());
    Check(
        runtime.Start("table-return", Source("function main() return {done=true, label='table-result'} end"), 0, error),
        "table result sample starts: " + error);
    Step(native, runtime);
    StatusIs(runtime, "table-return", "completed", "script_returned");
    const auto tableResult = Field(runtime.CurrentStatus("table-return"), "return_value");
    Check(Field(tableResult, "done").Boolean() && Field(tableResult, "label").Text() == "table-result",
          "simple Lua table results are serialized for CLI status: " + tableResult.Dump());
}

// Directory package loading: the entry stays CLI-provided source while require()
// resolves modules from the package root in the client's own filesystem form.
void Packages() {
    const auto root =
        std::filesystem::temp_directory_path()
        / ("beidou-tick-package-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::create_directories(root);
    const auto write = [&](const std::string& relative, const std::string& source) {
        const auto path = root / relative;
        std::filesystem::create_directories(path.parent_path());
        std::ofstream stream(path, std::ios::binary);
        stream << source;
        Check(static_cast<bool>(stream), "write " + path.string());
    };
    write("lib/chain.lua", "local value = require(\"lib.value\")\nreturn {base = value.base + 1}\n");
    write("lib/value.lua", "return {base = 41}\n");
    {
        NativeBoundary native;
        TickRuntime runtime(native);
        std::string error;
        const auto entry = Source("local chain = require(\"lib.chain\")\n"
                                  "local again = require(\"lib.chain\")\n"
                                  "assert(again == chain, \"require_cache\")\n"
                                  "function main(context)\n"
                                  "    game.log(\"package_base=\" .. tostring(chain.base))\n"
                                  "    return \"done\"\n"
                                  "end\n");
        const bool packageStarted = runtime.StartPackage("package-session", entry, 0, root.string(), error);
        Check(packageStarted, "package start: " + error);
        const auto status = runtime.CurrentStatus("package-session");
        Check(Field(status, "module_root").Text() == root.string(),
              "module_root must name the package directory: " + status.Dump());
        const auto modules = Field(status, "modules");
        Check(modules.Type() == Value::Kind::Array && modules.Elements().size() == 2,
              "each cached module is reported once with its source: " + status.Dump());
        Check(Field(modules.Elements()[0], "name").Text() == "lib.chain"
                  && Field(modules.Elements()[0], "file").Text() == (root / "lib/chain.lua").string(),
              "entry require must report the resolved module file: " + status.Dump());
        Check(Field(modules.Elements()[1], "name").Text() == "lib.value"
                  && Field(modules.Elements()[1], "file").Text() == (root / "lib/value.lua").string(),
              "nested require must be tracked too: " + status.Dump());
        Step(native, runtime);
        StatusIs(runtime, "package-session", "completed", "script_returned");
        Check(native.logs == std::vector<std::string>{"package-session:package_base=42"},
              "required modules must execute in the session");

        // Single-file loading keeps the exact previous status shape.
        TickRuntime plain(native);
        const bool plainStarted = plain.Start("plain-session", Source("function main() return \"done\" end"), 0, error);
        Check(plainStarted, "single-file start: " + error);
        const auto single = plain.CurrentStatus("plain-session");
        Check(Field(single, "module_root").Type() == Value::Kind::Null
                  && Field(single, "modules").Type() == Value::Kind::Null,
              "single-file sessions must not project package fields: " + single.Dump());
        Drain(native, plain, "plain-session", "completed", "script_returned");
    }
    write("lib/bad.lua", "return {\n    broken = ,\n}\n");
    write("lib/boom.lua", "local value = 1\nerror(\"module_body_boom\")\n");
    write("lib/raise.lua", "local M = {}\nfunction M.boom()\n    error(\"module_call_boom\")\nend\nreturn M\n");
    {
        NativeBoundary native;
        TickRuntime runtime(native);
        std::string error;
        Check(!runtime.StartPackage("entry-compile", "local broken = )\n", 0, root.string(), error),
              "entry compile error must reject the session");
        Check(error.find("main.lua:1:") != std::string::npos,
              "package entry errors must name main.lua and its line: " + error);
        Check(!runtime.StartPackage("missing", Source("local x = require(\"lib.missing\")\nfunction main() end\n"), 0,
                                    root.string(), error),
              "missing module must reject the session");
        Check(error.find("module 'lib.missing' not found") != std::string::npos,
              "missing module must be named: " + error);
        Check(error.find("main.lua:2:") != std::string::npos,
              "missing module keeps the require() caller line: " + error);
        Check(error.find("stack traceback") != std::string::npos, "package errors keep a traceback: " + error);
        Check(!runtime.StartPackage("compile", Source("local x = require(\"lib.bad\")\nfunction main() end\n"), 0,
                                    root.string(), error),
              "module compile error must reject the session");
        Check(error.find("lib/bad.lua:2:") != std::string::npos,
              "module compile errors must name the module file and line: " + error);
        Check(!runtime.StartPackage("body", Source("local x = require(\"lib.boom\")\nfunction main() end\n"), 0,
                                    root.string(), error),
              "module body runtime error must reject the session");
        Check(error.find("lib/boom.lua:2:") != std::string::npos && error.find("module_body_boom") != std::string::npos,
              "module body errors must name the module file and line: " + error);
        const auto entry = Source("local raise = require(\"lib.raise\")\n"
                                  "function main(context)\n"
                                  "    raise.boom()\n"
                                  "    return \"done\"\n"
                                  "end\n");
        const bool errorStarted = runtime.StartPackage("tick-error", entry, 0, root.string(), error);
        Check(errorStarted, "tick error start: " + error);
        Drain(native, runtime, "tick-error", "cancelled", "script_error");
        const auto failed = runtime.CurrentStatus("tick-error");
        const auto message = Field(failed, "error").Text();
        Check(message.find("lib/raise.lua:3:") != std::string::npos
                  && message.find("module_call_boom") != std::string::npos
                  && message.find("stack traceback") != std::string::npos,
              "module errors during a tick must keep their module line and traceback: " + message);
    }
    std::error_code ignored;
    std::filesystem::remove_all(root, ignored);
}
}

int main(int argc, char** argv) {
    Check(argc == 2
              || (argc == 3
                  && (std::string(argv[1]) == "held-skill-example" || std::string(argv[1]) == "scene-script"
                      || std::string(argv[1]) == "calibration-example"))
              || (argc == 4 && std::string(argv[1]) == "jump-attack-example"),
          "scenario required");
    const std::string scenario = argv[1];
    if (scenario == "declarations")
        Declarations();
    else if (scenario == "cadence")
        Cadence();
    else if (scenario == "cadence-phase")
        CadencePhase();
    else if (scenario == "cadence-lifecycle")
        CadenceLifecycle();
    else if (scenario == "entry")
        Entry();
    else if (scenario == "scene-continuity")
        SceneContinuity();
    else if (scenario == "scene-cadence")
        SceneCadence();
    else if (scenario == "scene-held-intents")
        SceneHeldIntents();
    else if (scenario == "scene-unavailable")
        SceneUnavailable();
    else if (scenario == "scene-script")
        SceneScript(argv[2]);
    else if (scenario == "domains")
        Domains();
    else if (scenario == "scene-list-completeness")
        SceneListCompleteness();
    else if (scenario == "mob-hp")
        MobHpFacts();
    else if (scenario == "draft")
        Draft();
    else if (scenario == "independent-slots")
        IndependentSlots();
    else if (scenario == "protected-item-lifecycle")
        ProtectedItemLifecycle();
    else if (scenario == "protected-movement-lifecycle")
        ProtectedMovementLifecycle();
    else if (scenario == "actions")
        Actions();
    else if (scenario == "revive")
        ReviveAction();
    else if (scenario == "return-scroll")
        ReturnScrollAction();
    else if (scenario == "auto-ap")
        AutoApAction();
    else if (scenario == "skill-up")
        SkillUpAction();
    else if (scenario == "equip")
        EquipAction();
    else if (scenario == "drop-item")
        DropItemAction();
    else if (scenario == "npc")
        NpcActions();
    else if (scenario == "pet-potion")
        PetPotionAction();
    else if (scenario == "shop-trade")
        ShopTradeAction();
    else if (scenario == "held-intents")
        HeldIntents();
    else if (scenario == "idle-facts")
        IdleFacts();
    else if (scenario == "sessions")
        Sessions();
    else if (scenario == "shared-context")
        SharedContext();
    else if (scenario == "shared-context-boundaries")
        SharedContextBoundaries();
    else if (scenario == "event-bus")
        EventBus();
    else if (scenario == "chat-sessions")
        ChatSessions();
    else if (scenario == "plugin-sessions")
        PluginSessions();
    else if (scenario == "owned-stop-sessions")
        OwnedStopSessions();
    else if (scenario == "observer-sessions")
        ObserverSessions();
    else if (scenario == "observer-heat-hints")
        ObserverHeatHints();
    else if (scenario == "budgets")
        Budgets();
    else if (scenario == "session-status")
        SessionStatusObservation();
    else if (scenario == "lifecycle")
        Lifecycle();
    else if (scenario == "reentrancy")
        Reentrancy();
    else if (scenario == "profiling")
        Profiling();
    else if (scenario == "packages")
        Packages();
    else if (scenario == "results-input-block")
        ResultsAndInputBlock();
    else if (scenario == "motion")
        MotionObservations();
    else if (scenario == "calibration-example") {
        Check(argc == 3, "compiled calibration script path required");
        CalibrationExample(argv[2]);
    } else if (scenario == "held-skill-example") {
        Check(argc == 3, "compiled held-skill example path required");
        HeldSkillExample(argv[2]);
    } else if (scenario == "jump-attack-example") {
        Check(argc == 4, "compiled example path and direction required");
        JumpAttackExample(argv[2], argv[3]);
    } else
        Check(false, "unknown scenario");
}
