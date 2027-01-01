// SPDX-License-Identifier: AGPL-3.0-or-later
// Offline host: only the native boundary is scripted. The driver is never installed in a Bot VM.
#include "TickRuntime.h"
#include "NativeChatReply.h"
#include "NativeTickInput.h"
extern "C" {
#include "lauxlib.h"
#include "lualib.h"
}
#include <algorithm>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <set>
#include <string_view>
#include <thread>

namespace {
using namespace MapleControl;
namespace fs = std::filesystem;
std::string role;
std::string packageRoot;
std::time_t wall;

// Host and plugins independently open /work paths. Redirect Lua's libc calls in this executable only.
std::string Local(const char* path) {
    if (std::string_view(path).starts_with("/work/")) return role + (path + 5);
    return path;
}

[[noreturn]] void Fail(const std::string& reason) {
    std::cerr << role << ": " << reason << '\n';
    std::exit(1);
}

// Only observations cross from the test VM. Never hand the application a Lua table or function from it.
Value Read(lua_State* lua, int index) {
    index = lua_absindex(lua, index);
    switch (lua_type(lua, index)) {
    case LUA_TNIL:
        return {};
    case LUA_TBOOLEAN:
        return lua_toboolean(lua, index) != 0;
    case LUA_TNUMBER:
        return lua_tonumber(lua, index);
    case LUA_TSTRING:
        return std::string(lua_tostring(lua, index), lua_rawlen(lua, index));
    case LUA_TTABLE:
        break;
    default:
        Fail("expected observation data");
    }
    luaL_checkstack(lua, 4, "observation depth");
    const auto size = lua_rawlen(lua, index);
    Value result = size ? Value::Array() : Value::Object();
    for (size_t i = 1; i <= size; ++i) {
        lua_geti(lua, index, i);
        result.Add(Read(lua, -1));
        lua_pop(lua, 1);
    }
    lua_pushnil(lua);
    while (lua_next(lua, index)) {
        if (!size && lua_type(lua, -2) == LUA_TSTRING)
            result[lua_tostring(lua, -2)] = Read(lua, -1);
        else if (!lua_isinteger(lua, -2) || lua_tointeger(lua, -2) < 1 || size_t(lua_tointeger(lua, -2)) > size)
            Fail("use dense arrays or string keys in observations");
        lua_pop(lua, 1);
    }
    return result;
}

void Push(lua_State* lua, const Value& value) {
    switch (value.Type()) {
    case Value::Kind::Null:
        lua_pushnil(lua);
        break;
    case Value::Kind::Boolean:
        lua_pushboolean(lua, value.Boolean());
        break;
    case Value::Kind::Number:
        lua_pushnumber(lua, value.Number());
        break;
    case Value::Kind::String:
        lua_pushlstring(lua, value.Text().data(), value.Text().size());
        break;
    default:
        luaL_checkstack(lua, 3, "result depth");
        lua_newtable(lua);
        for (auto& [key, v] : value.Members()) {
            Push(lua, v);
            lua_setfield(lua, -2, key.c_str());
        }
        int i = 0;
        for (auto& v : value.Elements()) {
            Push(lua, v);
            lua_seti(lua, -2, ++i);
        }
    }
}

Fact Flag(const Value& v) {
    if (v.Type() == Value::Kind::Null) return Fact::Unknown;
    if (v.Type() != Value::Kind::Boolean) Fail("expected boolean fact");
    return v.Boolean() ? Fact::True : Fact::False;
}

struct MockClient final : TickAdapter {
    State state;
    std::map<std::string, Observation> domains;
    std::chrono::steady_clock::time_point now{};
    Value calls = Value::Array();
    BeiDouBridge::NativeChatReply::Inbox chat;
    std::vector<std::string> held;
    bool keysPending = false;

    struct Lane {
        int token = 0;
        bool pending = false;
        BeiDouBridge::NativeTickAction input;
    };

    std::array<Lane, static_cast<size_t>(ActionSlot::Count)> lanes{};
    int sequence = 0, launches = 0;
    std::set<std::string> expectedFailures;
    Value denied;
    Fact attackTerrain = Fact::Unknown;
    TickRuntime runtime{*this, [this] { return now; }};

    void CheckSessions() const {
        // A supervisor may already have restarted a crashed plugin. Inspect the retired sessions too.
        bool invoked = false;
        for (auto& batch : {runtime.Statuses(), runtime.ObserverStatuses()}) {
            for (auto session : batch.Elements()) {
                const auto id = session["id"].Text();
                invoked |= session["resumes"].Number() > 0;
                if (session["budget_yields"].Number() > 0)
                    Fail(id + ": tick execution budget exceeded; last_overrun_phase="
                         + session["tick"]["session_profile"]["last_overrun_phase"].Dump()
                         + "; max_resume_us=" + session["max_resume_us"].Dump());
                if (session["status"].Text() == "rejected" || session["reason"].Text() == "script_error"
                    || session["reason"].Text() == "tick_overrun"
                    || (session["status"].Text() == "failed" && !expectedFailures.contains(id)))
                    Fail(id + ": " + session["reason"].Text() + " " + session["error"].Text());
            }
        }
        if (!invoked) Fail("scenario did not execute any Lua tick");
    }

    const State& Observe() const override { return state; }

    Observation ObserveDomain(const std::string& name) const override {
        auto it = domains.find(name);
        return it == domains.end() ? Adapter::ObserveDomain(name) : it->second;
    }

    bool Supports(ActionKind) const override { return true; }

    bool SupportsSkill() const override { return true; }

    Fact AttackTerrain(std::uint32_t, std::uint32_t, bool, std::int32_t) const override { return attackTerrain; }

    Value ChatInfo() const override { return ObserveDomain("chat").data; }

    bool ChangeChannel(std::uint32_t channel, std::string&) override {
        calls.Add(Value::Object({{"kind", "change_channel"}, {"channel", channel}}));
        return true;
    }

    const Action* ActiveAction() const override { return nullptr; }

    bool Logs(const std::string&, const std::vector<std::string>&) override { return true; }

    Value PollChat() override { return chat.Poll(); }

    Value SentChat() override { return chat.Sent(); }

    void ReleaseChat() override { chat.Release(); }

    bool SendChat(const std::string& target, const std::string& text, const ChatMetadata& meta, std::string&) override {
        calls.Add(Value::Object({{"kind", target.empty() ? "party" : "whisper"},
                                 {"target", target},
                                 {"text", text},
                                 {"source", meta.source},
                                 {"reply_to", meta.replyTo}}));
        return true; // Queued, not delivered.
    }

    Value Keys() const {
        Value keys = Value::Array();
        for (auto& name : held) keys.Add(name);
        return keys;
    }

    bool SetHeldKeys(const std::vector<std::string>& keys, std::string&) override {
        if (keys != held) {
            held = keys;
            keysPending = true;
            calls.Add(Value::Object({{"kind", "move"}, {"keys", Keys()}}));
        }
        return true;
    }

    bool HeldKeysSettled() const override { return !keysPending; }

    bool SetActionIntent(ActionSlot slot, const Action& a, std::string& error) override {
        if (a.kind == ActionKind::Stop) {
            ReleaseAction(slot);
            return true;
        }
        auto& lane = lanes[static_cast<size_t>(slot)];
        static const std::map<ActionKind, const char*> names = {{ActionKind::Jump, "jump"},
                                                                {ActionKind::Attack, "attack"},
                                                                {ActionKind::UseItem, "use_item"},
                                                                {ActionKind::ReturnScroll, "return_scroll"},
                                                                {ActionKind::Pickup, "pickup"},
                                                                {ActionKind::Revive, "revive"},
                                                                {ActionKind::AutoAp, "auto_ap"},
                                                                {ActionKind::SkillUp, "skill_up"},
                                                                {ActionKind::Equip, "equip"},
                                                                {ActionKind::SetPetPotion, "set_pet_potion"},
                                                                {ActionKind::ShopTrade, "shop_trade"},
                                                                {ActionKind::DropItem, "drop_item"},
                                                                {ActionKind::NpcTalk, "npc_talk"},
                                                                {ActionKind::NpcReply, "npc_reply"}};
        const char* kind = a.kind == ActionKind::Attack && a.skillId ? "skill" : names.at(a.kind);
        auto call = Value::Object({{"kind", kind}, {"slot", static_cast<int>(slot)}, {"session_id", a.sessionId}});
        if (a.skillId) call["skill_id"] = a.skillId;
        if (a.itemId) call["item_id"] = a.itemId;
        if (a.npcId) call["npc_id"] = a.npcId;
        if (!a.npcClosePage.empty()) call["close_page"] = a.npcClosePage;
        if (a.kind == ActionKind::NpcReply)
            call["action"] = a.npcReply == NpcReply::Next ? "next" : a.npcReply == NpcReply::Yes ? "yes" : "close";
        if (a.kind == ActionKind::DropItem) {
            call["ref"] = a.dropReference;
            call["count"] = a.dropCount;
        }
        if (a.kind == ActionKind::Equip) {
            call["ref"] = a.equipmentReference;
            call["destination"] = a.equipmentDestination;
        }
        if (a.kind == ActionKind::SetPetPotion) {
            call["mp"] = a.potionMp;
            call["previous"] = a.previousPotion;
        }
        if (a.kind == ActionKind::ShopTrade) {
            call["selling"] = a.shop.selling;
            call["target"] = a.shop.target;
            call["count"] = a.shop.count;
            call["price"] = a.shop.price;
            call["npc_id"] = a.shop.npc;
            call["window_ref"] = a.shop.windowRef;
        }
        // A refusal at submission has no owned input. A later rejection is feedback on an accepted token.
        error = denied[kind].Text();
        if (!error.empty()) {
            call["denied"] = error;
            calls.Add(call);
            return false;
        }
        if (!lane.input.SetIntent(a, state.character.id)) return true;
        lane.token = ++sequence;
        lane.pending = true;
        call["token"] = lane.token;
        calls.Add(call);
        return true;
    }

    bool ActionIntentSettled(ActionSlot slot) const override { return !lanes[static_cast<size_t>(slot)].pending; }

    ActionResult Result(ActionSlot slot) const override { return lanes[static_cast<size_t>(slot)].input.result; }

    ActionResult Result() const override {
        ActionResult r;
        r.controlReleased = Released();
        return r;
    }

    void ReleaseAction(ActionSlot slot) override {
        auto& lane = lanes[static_cast<size_t>(slot)];
        if (!lane.token) return;
        calls.Add(Value::Object({{"kind", "release"}, {"token", lane.token}, {"slot", static_cast<int>(slot)}}));
        lane.input.ReleaseAction();
        lane.token = 0;
        lane.pending = true;
    }

    void Release() override {
        std::string error;
        SetHeldKeys({}, error);
        for (size_t i = 0; i < lanes.size(); ++i) ReleaseAction(static_cast<ActionSlot>(i));
    }

    bool ReleasePending() const override {
        return keysPending || std::any_of(lanes.begin(), lanes.end(), [](auto& lane) { return lane.pending; });
    }

    bool Released() const override {
        return held.empty() && !ReleasePending()
               && std::none_of(lanes.begin(), lanes.end(), [](auto& lane) { return lane.token; });
    }

    void Sample(lua_State* lua) {
        lua_getfield(lua, 1, "deny");
        denied = Read(lua, -1);
        lua_pop(lua, 1);
        lua_getfield(lua, 1, "attack_terrain");
        attackTerrain = Flag(Read(lua, -1));
        lua_pop(lua, 1);
        for (const char* name :
             {"world", "character", "scene", "inventory", "terrain", "dialog", "shop", "ui", "hotkeys", "interaction",
              "notifications", "quests", "remote_attacks", "local_attacks", "chat", "combat_rewards"}) {
            lua_getfield(lua, 1, name);
            auto data = Read(lua, -1);
            lua_pop(lua, 1);
            if (data.Type() == Value::Kind::Null) {
                domains.erase(name);
                continue;
            }
            Observation observation;
            for (auto& [key, value] : data.Members()) {
                if (key == "status")
                    observation.status = value.Text();
                else if (key == "error")
                    observation.error = value.Text();
                else
                    observation.data[key] = value;
            }
            domains[name] = std::move(observation);
        }
        for (std::string_view queue : {"inbox", "sent"}) {
            lua_getfield(lua, 1, queue.data());
            auto messages = Read(lua, -1);
            for (auto message : messages.Elements()) {
                auto channel = message["channel"].Text(), text = message["text"].Text(), id = message["id"].Text();
                auto created = message["created_ms"].Number(), generation = message["party_generation"].Number();
                if (queue == "inbox") {
                    auto bytes = message["bytes"].Number();
                    chat.Receive(channel.c_str(), message["sender"].Text(), text, bytes, id, created, generation);
                } else {
                    using BeiDouBridge::NativeChatQueue::Channel;
                    auto source = message["source"].Text(), reply = message["reply_to"].Text();
                    chat.RecordSent(channel == "party" ? Channel::Party : Channel::Whisper, message["target"].Text(),
                                    text, id, created, generation, {source, reply});
                }
            }
            lua_pop(lua, 1);
            lua_newtable(lua);
            lua_setfield(lua, 1, queue.data());
        }
        auto& w = domains.at("world").data;
        auto& c = domains.at("character").data;
        state.instanceId = "mock-client";
        state.observedAtMs =
            1700000000000ULL + std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()).count();
        state.inGame = w["in_game"].Type() == Value::Kind::Null || w["in_game"].Boolean();
        state.ready = w["ready"].Boolean();
        state.mapKnown = w["map_id"].Type() == Value::Kind::Number;
        state.mapId = w["map_id"].Number();
        state.sceneGeneration = w["scene_generation"].Number();
        if (domains.count("terrain")) domains["terrain"].data["map_id"] = state.mapId;
        state.characterKnown = c["id"].Type() == Value::Kind::Number;
        auto& ch = state.character;
        ch.id = c["id"].Number();
        ch.name = c["name"].Text();
        size_t i = 0;
        for (auto key :
             {"level", "job", "str", "dex", "int", "luk", "hp", "max_hp", "mp", "max_mp", "ap", "sp", "experience"}) {
            ch.known[i] = c[key].Type() == Value::Kind::Number;
            ch.values[i++] = c[key].Number();
        }
        state.x = c["x"].Number();
        state.y = c["y"].Number();
        ch.SetPosition(state.x, state.y);
        ch.positionKnown = state.positionKnown =
            c["x"].Type() == Value::Kind::Number && c["y"].Type() == Value::Kind::Number;
        state.onGround = Flag(c["on_ground"]);
        state.actionIdle = Flag(c["action_idle"]);
        state.dropGateOpen = Flag(c["drop_gate_open"]);
        state.attacking = Flag(c["attacking"]);
        state.dead = Flag(w["dead"]);
        state.reviveRequestable = Flag(w["revive_requestable"]);
        ch.magicOriginIsCaster = Flag(c["magic_origin_is_caster"]);
        auto& pose = ch.physics;
        auto& p = c["physics"];
        pose.known = p.Type() != Value::Kind::Null;
        pose.onGround = Flag(p["on_ground"]);
        pose.positionKnown = p["x"].Type() == Value::Kind::Number && p["y"].Type() == Value::Kind::Number;
        pose.x = p["x"].Number();
        pose.y = p["y"].Number();
        pose.supportFootholdIdKnown = p["support_foothold_id"].Type() == Value::Kind::Number;
        pose.supportFootholdId = p["support_foothold_id"].Number();
        pose.updateIdKnown = p["update_id"].Type() == Value::Kind::Number;
        pose.updateId = p["update_id"].Number();
        pose.stepMsKnown = p["step_ms"].Type() == Value::Kind::Number;
        pose.stepMs = p["step_ms"].Number();
        auto& velocity = p["velocity"];
        pose.velocityKnown = velocity["x"].Type() == Value::Kind::Number && velocity["y"].Type() == Value::Kind::Number;
        pose.velocityX = velocity["x"].Number();
        pose.velocityY = velocity["y"].Number();
        auto& m = c["movement"];
        ch.movement.known = m.Type() != Value::Kind::Null;
        ch.movement.model = m["model"].Text();
        ch.movement.effectiveSpeed = m["effective_speed"].Number();
        ch.movement.effectiveJump = m["effective_jump"].Number();
        ch.movement.maxSpeed = m["max_speed"].Number();
        ch.movement.maxJumpHeight = m["max_jump_height"].Number();
        state.characterUpdatesKnown = true;
        ++state.characterUpdates;
        ++state.sequence;
    }
};

std::unique_ptr<MockClient> client;
std::string delayedRead;

// Stall one real host read without adding any work to the Bot VM.
int DelayRead(lua_State* lua) {
    delayedRead = luaL_checkstring(lua, 1);
    return 0;
}

int Reset(lua_State*) {
    static int index = 0;
    if (client) client->CheckSessions();
    client.reset();
    wall = 1700000000;
    role = "role-" + std::to_string(++index);
    for (const char* dir : {"queue/done", "queue/rejected", "queue/move-results", "supply", "quest", "maps"})
        fs::create_directories(fs::path(role) / "bot" / dir);
    client = std::make_unique<MockClient>();
    return 0;
}

int Start(lua_State* lua) {
    client->Sample(lua);
    std::ifstream source("entry.lua");
    auto serial = std::to_string(++client->launches);
    const std::string id = std::string(32 - serial.size(), '0') + serial;
    std::string error;
    if (!client->runtime.StartPackage(id, {std::istreambuf_iterator<char>(source), {}}, 0, packageRoot, error))
        Fail(error);
    lua_pushstring(lua, id.c_str());
    return 1;
}

int ObserveHeat(lua_State* lua) {
    client->Sample(lua);
    std::ifstream source(packageRoot + "/observation/map_heat_observer.lua");
    std::string error;
    if (!client->runtime.StartObserverPackage("resident-map-heat", {std::istreambuf_iterator<char>(source), {}},
                                              packageRoot, error))
        Fail(error);
    return 0;
}

int Feedback(lua_State* lua) {
    auto call = Read(lua, 1), feedback = Read(lua, 2);
    auto& lane = client->lanes.at(call["slot"].Number());
    if (!lane.token || lane.token != call["token"].Number()) Fail("feedback for inactive input");
    auto& result = lane.input.result;
    if (feedback["dispatched"].Boolean()) lane.input.TakeDispatch(client->state.observedAtMs);
    result.sessionId = feedback["session_id"].Type() == Value::Kind::String ? feedback["session_id"].Text()
                                                                            : call["session_id"].Text();
    result.dispatched = feedback["dispatched"].Boolean();
    result.reason = feedback["reason"].Text();
    result.effect = feedback["effect"].Text().empty() ? "unknown" : feedback["effect"].Text();
    result.shopQuote = feedback["shop_quote"].Number();
    return 0;
}

int Tick(lua_State* lua) {
    auto& c = *client;
    auto generation = c.state.sceneGeneration;
    c.now += std::chrono::milliseconds(luaL_checkinteger(lua, 2));
    wall = 1700000000 + std::chrono::duration_cast<std::chrono::seconds>(c.now.time_since_epoch()).count();
    c.Sample(lua);
    c.keysPending = false;
    for (auto& lane : c.lanes) lane.pending = false;
    c.runtime.Tick(generation != c.state.sceneGeneration);
    Push(lua, c.calls);
    c.calls = Value::Array();
    Push(lua, c.Keys());
    return 2;
}

int Sessions(lua_State* lua) {
    auto sessions = client->runtime.Statuses();
    auto observers = client->runtime.ObserverStatuses();
    for (auto& item : observers.Elements()) sessions.Add(item);
    Push(lua, sessions);
    return 1;
}

int Cancel(lua_State* lua) {
    client->runtime.Cancel(luaL_checkstring(lua, 1), "cancelled");
    return 0;
}

int ExpectFailure(lua_State* lua) {
    const std::string id = luaL_checkstring(lua, 1), expected = luaL_checkstring(lua, 2);
    auto s = client->runtime.CurrentStatus(id);
    if (s["status"].Text() != "failed" || s["reason"].Text() != "script_failed"
        || s["return_reason"].Text() != expected)
        Fail(id + ": expected script_failed/" + expected + ", got " + s["status"].Dump() + "/"
             + s["return_reason"].Dump());
    client->expectedFailures.insert(id);
    return 0;
}
}

extern "C" {
std::time_t __wrap_time(std::time_t* p) {
    if (p) *p = wall;
    return wall;
}

FILE* __real_fopen64(const char*, const char*);

FILE* __wrap_fopen64(const char* path, const char* mode) {
    if (!delayedRead.empty() && *mode == 'r' && delayedRead == path) {
        delayedRead.clear();
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
    }
    return __real_fopen64(Local(path).c_str(), mode);
}

int __real_remove(const char*);

int __wrap_remove(const char* path) {
    return __real_remove(Local(path).c_str());
}

int __real_rename(const char*, const char*);

int __wrap_rename(const char* from, const char* to) {
    return __real_rename(Local(from).c_str(), Local(to).c_str());
}
}

int main(int argc, char** argv) {
    if (argc != 3) Fail("expected absolute bot root and driver file");
    packageRoot = argv[1];
    auto* lua = luaL_newstate();
    luaL_openlibs(lua);
    lua_pushstring(lua, argv[1]);
    lua_setglobal(lua, "BOT_ROOT");
    const luaL_Reg functions[] = {
        {"reset", Reset},          {"start", Start},       {"observe", ObserveHeat}, {"tick", Tick},
        {"sessions", Sessions},    {"feedback", Feedback}, {"cancel", Cancel},       {"expect_failure", ExpectFailure},
        {"delay_read", DelayRead}, {nullptr, nullptr}};
    luaL_newlib(lua, functions);
    lua_setglobal(lua, "mock_native");
    lua_getglobal(lua, "debug");
    lua_getfield(lua, -1, "traceback");
    if (luaL_loadfile(lua, argv[2]) || lua_pcall(lua, 0, 0, 2)) {
        std::cerr << lua_tostring(lua, -1) << '\n';
        if (client) client->CheckSessions();
        return 1;
    }
    if (!client) Fail("test did not create a client");
    client->CheckSessions();
    client.reset();
    lua_close(lua);
}
