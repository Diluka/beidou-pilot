// SPDX-License-Identifier: AGPL-3.0-or-later
#include "TickRuntime.h"
extern "C" {
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
}

#include <algorithm>
#include <array>
#include <chrono>
#include <climits>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <set>
#include <utility>

namespace MapleControl {
namespace {
using Clock = std::chrono::steady_clock;

struct Timing {
    std::uint64_t samples = 0;
    double totalUs = 0, maxUs = 0;

    void Record(double us) {
        ++samples;
        totalUs += us;
        maxUs = (std::max)(maxUs, us);
    }

    Value Status() const { return Value::Object({{"samples", samples}, {"total_us", totalUs}, {"max_us", maxUs}}); }
};

constexpr std::array<const char*, 12> kSessionPhaseNames{
    "entry", "metrics", "world", "poll", "resident", "supply", "terrain", "idle", "hunt", "follow", "travel", "publish",
};
constexpr std::array<double, 7> kSessionPhaseBucketBoundsUs{
    10000, 25000, 50000, 100000, 200000, 500000, 1000000,
};
constexpr std::array<const char*, 8> kSessionPhaseBucketNames{
    "0_10ms", "10_25ms", "25_50ms", "50_100ms", "100_200ms", "200_500ms", "500_1000ms", "gte_1000ms",
};

struct PhaseTiming : Timing {
    std::array<std::uint64_t, kSessionPhaseBucketNames.size()> histogram{};

    void Record(double us) {
        Timing::Record(us);
        std::size_t bucket = 0;
        while (bucket < kSessionPhaseBucketBoundsUs.size() && us >= kSessionPhaseBucketBoundsUs[bucket]) ++bucket;
        ++histogram[bucket];
    }

    Value Status() const {
        auto buckets = Value::Object({});
        for (std::size_t i = 0; i < histogram.size(); ++i) buckets[kSessionPhaseBucketNames[i]] = histogram[i];
        return Value::Object(
            {{"samples", samples}, {"total_us", totalUs}, {"max_us", maxUs}, {"histogram", std::move(buckets)}});
    }
};

// Inclusive wall time, including early returns and exception unwinding. Nested
// phase timings are subsets of Tick, not additional costs to sum with it.
struct ScopedTiming {
    explicit ScopedTiming(Timing& target) : timing(target), started(Clock::now()) {}

    ~ScopedTiming() { timing.Record(std::chrono::duration<double, std::micro>(Clock::now() - started).count()); }

    Timing& timing;
    Clock::time_point started;
};

std::string Trim(const std::string& text) {
    const auto first = text.find_first_not_of(" \t\r\n\f\v");
    if (first == std::string::npos) return {};
    return text.substr(first, text.find_last_not_of(" \t\r\n\f\v") - first + 1);
}

const char* ActionName(const Action& action) {
    switch (action.kind) {
    case ActionKind::Jump:
        return "jump";
    case ActionKind::Attack:
        return action.skillId == 0 ? "attack" : "skill";
    case ActionKind::UseItem:
        return "use_item";
    case ActionKind::ReturnScroll:
        return "return_scroll";
    case ActionKind::Pickup:
        return "pickup";
    case ActionKind::Revive:
        return "revive";
    case ActionKind::AutoAp:
        return "auto_ap";
    case ActionKind::SkillUp:
        return "skill_up";
    case ActionKind::Equip:
        return "equip";
    case ActionKind::DropItem:
        return "drop_item";
    case ActionKind::NpcTalk:
        return "npc_talk";
    case ActionKind::NpcReply:
        return "npc_reply";
    case ActionKind::SetPetPotion:
        return "set_pet_potion";
    case ActionKind::ShopTrade:
        return "shop_trade";
    default:
        return "stop";
    }
}

bool SameAction(const Action& left, const Action& right) {
    return left.kind == right.kind && left.skillId == right.skillId && left.itemId == right.itemId
           && left.equipmentReference == right.equipmentReference
           && left.equipmentDestination == right.equipmentDestination && left.potionMp == right.potionMp
           && left.previousPotion == right.previousPotion && left.dropReference == right.dropReference
           && left.dropCount == right.dropCount && left.npcId == right.npcId && left.npcReply == right.npcReply
           && left.npcClosePage == right.npcClosePage
           && (left.kind != ActionKind::ShopTrade || left.shop == right.shop);
}

void PushValue(lua_State* lua, const Value& value) {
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
    case Value::Kind::Array: {
        lua_createtable(lua, static_cast<int>(value.Elements().size()), 0);
        lua_Integer index = 1;
        for (const auto& entry : value.Elements()) {
            PushValue(lua, entry);
            lua_rawseti(lua, -2, index++);
        }
        break;
    }
    case Value::Kind::Object:
        lua_createtable(lua, 0, static_cast<int>(value.Members().size()));
        for (const auto& entry : value.Members()) {
            PushValue(lua, entry.second);
            lua_setfield(lua, -2, entry.first.c_str());
        }
        break;
    }
}

constexpr std::size_t kSharedFactCount = 32;
constexpr std::size_t kSharedFactBytes = 1024;

// Bounds on Lua UTF-8 input. The adapter checks the encoded game's byte limits.
constexpr std::size_t kChatTargetBytes = 64;
constexpr std::size_t kChatTextBytes = 512;

// Cross-session event bus limits. Events are in-memory only; see
// context.events in docs/LUA_TICK_API.md for the public contract.
constexpr std::size_t kEventCount = 256;
constexpr std::size_t kEventValueBytes = kSharedFactBytes;
constexpr std::size_t kEventTopicBytes = 128;
constexpr std::size_t kEventDedupeBytes = 128;
constexpr std::size_t kEventPollBatch = 32;
constexpr unsigned kEventPollBudget = 8;
constexpr std::int64_t kEventTtlDefaultMs = 2000;
constexpr std::int64_t kEventTtlMinMs = 100;
constexpr std::int64_t kEventTtlMaxMs = 60000;

// Plugin session admission limits (context.plugins). See docs/LUA_TICK_API.md.
constexpr std::size_t kPluginIdBytes = 128;
constexpr std::size_t kPluginSourceBytes = 1024 * 1024;
constexpr std::size_t kPluginPackageRootBytes = 512;
constexpr std::size_t kPluginStopReasonBytes = 256;
constexpr unsigned kPluginStartPerTick = 16;
constexpr std::size_t kPluginRejectedLimit = 32;

bool ValidUtf8Bytes(const char* text, std::size_t length) {
    if (text == nullptr) return false;
    const auto* bytes = reinterpret_cast<const unsigned char*>(text);
    for (std::size_t i = 0; i < length;) {
        const auto first = bytes[i++];
        if (first < 0x80) continue;
        if (first < 0xC2 || first > 0xF4) return false;
        const std::size_t extra = first < 0xE0 ? 1 : first < 0xF0 ? 2 : 3;
        if (length - i < extra) return false;
        const auto second = bytes[i];
        if ((first == 0xE0 && second < 0xA0) || (first == 0xED && second >= 0xA0) || (first == 0xF0 && second < 0x90)
            || (first == 0xF4 && second >= 0x90))
            return false;
        for (std::size_t j = 0; j < extra; ++j)
            if ((bytes[i++] & 0xC0) != 0x80) return false;
    }
    return true;
}

bool ReadUtf8Text(lua_State* lua, int index, std::string& text, std::size_t limit) {
    if (lua_type(lua, index) != LUA_TSTRING) return false;
    std::size_t length = 0;
    const auto* bytes = lua_tolstring(lua, index, &length);
    if (length > limit || !ValidUtf8Bytes(bytes, length)) return false;
    text.assign(bytes, length);
    return true;
}

bool ReadChatText(lua_State* lua, int index, std::string& text, std::size_t limit) {
    return ReadUtf8Text(lua, index, text, limit) && !text.empty()
           && text.find_first_of("\r\n\0", 0, 3) == std::string::npos;
}

struct SharedScalar {
    Value value;
    lua_Integer integer = 0;
    bool integral = false;

    void Push(lua_State* lua) const {
        if (integral)
            lua_pushinteger(lua, integer);
        else
            PushValue(lua, value);
    }

    std::size_t EncodedBytes() const { return integral ? std::to_string(integer).size() : value.Dump().size(); }
};

struct SharedValue {
    SharedScalar scalar;
    std::vector<std::pair<std::string, SharedScalar>> fields;
    bool object = false;

    void Push(lua_State* lua) const {
        if (!object) {
            scalar.Push(lua);
            return;
        }
        lua_createtable(lua, 0, static_cast<int>(fields.size()));
        for (const auto& field : fields) {
            lua_pushlstring(lua, field.first.data(), field.first.size());
            field.second.Push(lua);
            lua_rawset(lua, -3);
        }
    }
};

bool ReadSharedScalar(lua_State* lua, int index, SharedScalar& scalar) {
    switch (lua_type(lua, index)) {
    case LUA_TBOOLEAN:
        scalar.value = Value(lua_toboolean(lua, index) != 0);
        return true;
    case LUA_TNUMBER: {
        // Lua integers may exceed what the native observation Value's double can preserve.
        if (lua_isinteger(lua, index)) {
            scalar.integral = true;
            scalar.integer = lua_tointeger(lua, index);
            return true;
        }
        const auto number = lua_tonumber(lua, index);
        if (!std::isfinite(number)) return false;
        scalar.value = Value(number);
        return true;
    }
    case LUA_TSTRING: {
        std::string text;
        if (!ReadUtf8Text(lua, index, text, kSharedFactBytes)) return false;
        scalar.value = Value(text);
        return true;
    }
    default:
        return false;
    }
}

int ReadOnly(lua_State* lua) {
    return luaL_error(lua, "runtime observation is read-only");
}

int ReadOnlyLength(lua_State* lua) {
    lua_pushinteger(lua, static_cast<lua_Integer>(lua_rawlen(lua, lua_upvalueindex(1))));
    return 1;
}

int ReadOnlyPairs(lua_State* lua) {
    // Return the proxy as iterator state, never the mutable backing table.
    lua_pushvalue(lua, lua_upvalueindex(1));
    lua_pushcclosure(
        lua,
        [](lua_State* state) -> int {
            lua_settop(state, 2);
            lua_pushvalue(state, 2);
            if (lua_next(state, lua_upvalueindex(1)) == 0) return 0;
            return 2;
        },
        1);
    lua_pushvalue(lua, 1);
    lua_pushnil(lua);
    return 3;
}

// Replace a value table with an empty recursive proxy. No backing tables are
// exposed by pairs, metatables or raw operations in the tick environment.
void Protect(lua_State* lua) {
    if (!lua_istable(lua, -1)) return;
    const int backing = lua_absindex(lua, -1);
    lua_pushnil(lua);
    while (lua_next(lua, backing) != 0) {
        Protect(lua);
        lua_pushvalue(lua, -2);
        lua_pushvalue(lua, -2);
        lua_rawset(lua, backing);
        lua_pop(lua, 1);
    }
    lua_newtable(lua);
    lua_newtable(lua);
    lua_pushvalue(lua, backing);
    lua_setfield(lua, -2, "__index");
    lua_pushcfunction(lua, ReadOnly);
    lua_setfield(lua, -2, "__newindex");
    lua_pushvalue(lua, backing);
    lua_pushcclosure(lua, ReadOnlyLength, 1);
    lua_setfield(lua, -2, "__len");
    lua_pushvalue(lua, backing);
    lua_pushcclosure(lua, ReadOnlyPairs, 1);
    lua_setfield(lua, -2, "__pairs");
    lua_pushboolean(lua, 0);
    lua_setfield(lua, -2, "__metatable");
    lua_setmetatable(lua, -2);
    lua_remove(lua, backing);
}

void Merge(Value& target, const Value& source) {
    if (source.Type() != Value::Kind::Object) return;
    for (const auto& member : source.Members()) target[member.first] = member.second;
}

void SetFact(Value& value, const char* name, Fact fact) {
    if (fact != Fact::Unknown) value[name] = fact == Fact::True;
}
}

bool ParseTickConfig(const std::string& source, TickConfig& config, std::string& error) {
    config = {};
    error.clear();
    std::set<std::string> seen;
    std::size_t position = 0;
    while (position < source.size()) {
        position = source.find_first_not_of(" \t\r\n\f\v", position);
        if (position == std::string::npos || source.compare(position, 2, "--") != 0) break;
        position += 2;
        // Lua long comments are not declarations, including nested-looking
        // short comments in their text. Match the exact bracket level.
        if (position < source.size() && source[position] == '[') {
            auto bracket = position + 1;
            while (bracket < source.size() && source[bracket] == '=') ++bracket;
            if (bracket < source.size() && source[bracket] == '[') {
                const std::string close = "]" + source.substr(position + 1, bracket - position - 1) + "]";
                const auto end = source.find(close, bracket + 1);
                if (end == std::string::npos) break; // The Lua compiler reports the unclosed comment.
                position = end + close.size();
                continue;
            }
        }
        const auto end = source.find('\n', position);
        auto line = source.substr(position, end == std::string::npos ? end : end - position);
        const auto content = line.find_first_not_of('-');
        line = content == std::string::npos ? std::string{} : Trim(line.substr(content));
        position = end == std::string::npos ? source.size() : end + 1;
        const auto split = line.find_first_of(" \t\r\f\v");
        const auto key = line.substr(0, split);
        const auto declaration = [&line](const std::string& prefix) {
            if (line.compare(0, prefix.size(), prefix) != 0) return false;
            if (line.size() == prefix.size()) return true;
            const char next = line[prefix.size()];
            return !((next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') || (next >= '0' && next <= '9')
                     || next == '_');
        };
        if (!declaration("@tick")) continue;
        if (!seen.insert(key).second) {
            error = "duplicate script declaration: " + key;
            return false;
        }
        auto value = split == std::string::npos ? std::string{} : line.substr(split + 1);
        const auto comment = value.find("--");
        if (comment != std::string::npos) value.resize(comment);
        value = Trim(value);
        if (key == "@tick.gear") {
            if (value.size() != 1 || value[0] < '1' || value[0] > '4') {
                error = "@tick.gear must be 1, 2, 3 or 4";
                return false;
            }
            config.gear = static_cast<TickGear>(value[0] - '0');
        } else if (key == "@tick.budget_ms") {
            double number = 0, fraction = 0.1;
            bool dot = false, digit = false, valid = !value.empty();
            for (const char c : value) {
                if (c == '.' && !dot) {
                    dot = true;
                    continue;
                }
                if (c < '0' || c > '9') {
                    valid = false;
                    break;
                }
                digit = true;
                if (dot) {
                    number += (c - '0') * fraction;
                    fraction *= 0.1;
                } else
                    number = number * 10 + (c - '0');
            }
            if (!valid || !digit || !std::isfinite(number) || number <= 0) {
                error = "@tick.budget_ms must be a positive finite decimal";
                return false;
            }
            config.budgetMs = number;
        } else if (key == "@tick.budget_instructions") {
            char* stop = nullptr;
            const auto count = std::strtoll(value.c_str(), &stop, 10);
            if (value.empty() || value.front() < '1' || value.front() > '9' || stop != value.c_str() + value.size()
                || count > INT_MAX) {
                error = "@tick.budget_instructions must be a positive int32 without leading zeros";
                return false;
            }
            config.budgetInstructions = static_cast<int>(count);
        } else if (key == "@tick.overrun") {
            if (value != "abort" && value != "skip") {
                error = "@tick.overrun must be abort or skip";
                return false;
            }
            config.skipOverrun = value == "skip";
        } else if (key == "@tick.abort_commit") {
            if (value != "true" && value != "false") {
                error = "@tick.abort_commit must be true or false";
                return false;
            }
            config.abortCommit = value == "true";
        } else {
            error = "unknown tick declaration: " + key;
            return false;
        }
    }
    if (config.budgetInstructions && seen.count("@tick.budget_ms")) {
        error = "choose either @tick.budget_ms or @tick.budget_instructions";
        return false;
    }
    return true;
}

struct TickRuntime::Impl {
    enum class WaitSlot { None, Item, MoveX, MoveY };

    struct Session {
        Session(Impl& owner, bool readOnly) : runtime(owner), observer(readOnly) {}

        ~Session() {
            if (lua != nullptr) lua_close(lua);
        }

        Impl& runtime;
        const bool observer;
        // Plugin sessions are admitted through context.plugins; their rejected
        // diagnostics share a bounded retention window.
        bool plugin = false;
        lua_State* lua = nullptr;
        int main = LUA_NOREF;
        int context = LUA_NOREF;
        int publicContext = LUA_NOREF;
        int game = LUA_NOREF;
        std::vector<std::pair<std::string, int>> domains;
        std::string id;
        // Native package root for require(); empty keeps single-file loading.
        std::string packageRoot;
        // Modules actually resolved through require(): logical name and native file.
        std::vector<std::pair<std::string, std::string>> modules;
        std::string status = "rejected", reason, error;
        std::string finalStatus;
        Value returnValue, returnReason, acceptedReturnReason, lastObservation, previousObservation;
        TickConfig config;
        std::string instanceId;
        std::uint32_t actorId = 0;
        bool actorKnown = false;
        Clock::time_point deadline{}, started{}, previous{}, nextDue{};
        Clock::duration period{};
        bool limited = false, invoked = false, overran = false, previousOverrun = false, directionFence = false;
        std::array<bool, static_cast<std::size_t>(ActionSlot::Count)> actionFence{};
        bool returnScrollRequested = false;
        unsigned trajectoryReads = 0;
        // Cross-session event bus cursor (last consumed seq, 0 when none) and
        // per-session acceptance/poll counters projected in the session status.
        std::uint64_t eventCursor = 0, eventReceived = 0, eventPublished = 0;
        std::uint64_t eventPollCalls = 0, eventOverBudget = 0;
        WaitSlot waitingSlot = WaitSlot::None;
        std::uint64_t index = 0, overruns = 0;
        Value initializationUs; // Null until the top-level chunk has actually run, including rejected starts.
        double time = 0, delta = 0, lastUs = 0, maxUs = 0;
        std::uint64_t generation = 0;
        std::array<PhaseTiming, kSessionPhaseNames.size()> phaseTimings;
        std::size_t phase = 0;
        Clock::time_point phaseStarted{};
        bool phaseActive = false;
        std::string overrunPhase, lastOverrunPhase;
        std::vector<std::string> logs;
        std::size_t logBytes = 0;
        std::vector<std::string> logTail;
        std::size_t logTailBytes = 0;

        bool Active() const { return status == "running" && finalStatus.empty(); }

        bool PackageMode() const { return !packageRoot.empty(); }

        void Close() {
            if (lua != nullptr) {
                lua_close(lua);
                lua = nullptr;
            }
            domains.clear();
            main = context = publicContext = game = LUA_NOREF;
        }

        bool Due(Clock::time_point now) const {
            return Active() && waitingSlot == WaitSlot::None
                   && (!invoked || config.gear == TickGear::Native || now >= nextDue);
        }
    };

    struct Draft {
        std::array<bool, 2> movementSet{};
        std::array<std::string, 2> movement;
        std::array<Session*, 2> movementOwner{};
        std::array<bool, 2> movementProtected{};
        bool forceMovementClear = false;
        std::array<bool, static_cast<std::size_t>(ActionSlot::Count)> actionSet{};
        std::array<Action, static_cast<std::size_t>(ActionSlot::Count)> action;
        std::array<Session*, static_cast<std::size_t>(ActionSlot::Count)> actionOwner{};
        std::array<bool, static_cast<std::size_t>(ActionSlot::Count)> actionProtected{};
        bool forceActionClear = false;
    };

    struct HeatSample {
        std::string key;
        std::uint32_t objectId = 0;
    };

    struct HeatHint {
        HeatSample sample;
        const Session* owner = nullptr;
        Clock::time_point expires;
    };

    struct SharedFact {
        std::string topic;
        SharedValue value;
        const Session* owner;
        Clock::time_point expires;
        bool roleScope;
        std::uint64_t generation;
    };

    struct Event {
        std::uint64_t seq = 0;
        std::string topic;
        std::string level;
        std::string source;
        std::string dedupe;
        SharedValue value;
        Clock::time_point expires;
        std::int64_t publishedMs = 0;
    };

    Impl(TickAdapter& native, Now scheduleNow) : adapter(native), now(std::move(scheduleNow)), boot(now()) {}

    TickAdapter& adapter;
    Now now;
    // Wall-clock origin for event published_ms; scheduling time only.
    Clock::time_point boot;
    std::vector<std::unique_ptr<Session>> sessions;
    State observed;
    bool sampled = false;
    std::uint64_t lastGeneration = 0;
    std::vector<std::pair<std::string, Value>> core, lazyDomains;
    // Only the current native scene is retained, including an unavailable result.
    // Transitions discard it; there is no per-map cache or background retry.
    Value scene;
    bool scenePending = true;
    Session* current = nullptr;
    Session* chatOwner = nullptr;
    // Completed action sessions stay in sessions. Keep only the predecessor identity, not a live Lua reader.
    const Session* chatHandoff = nullptr;
    std::array<Session*, 2> movementOwner{};

    struct MovementProtection {
        Session* owner = nullptr;
        Clock::time_point deadline{};
        bool releasing = false;
    };

    std::array<MovementProtection, 2> movementProtection{};
    std::array<Session*, static_cast<std::size_t>(ActionSlot::Count)> actionOwner{};
    std::array<Session*, static_cast<std::size_t>(ActionSlot::Count)> protectionOwner{};
    std::array<Clock::time_point, static_cast<std::size_t>(ActionSlot::Count)> protectionDeadline{};
    std::array<bool, static_cast<std::size_t>(ActionSlot::Count)> protectionReleasing{};
    std::array<std::string, static_cast<std::size_t>(ActionSlot::Count)> inputError;
    std::array<std::string, static_cast<std::size_t>(ActionSlot::Count)> inputErrorOwner;
    std::vector<std::pair<std::string, std::string>> cancellations;
    std::array<std::string, 2> movement;
    std::vector<std::string> held;
    std::array<Action, static_cast<std::size_t>(ActionSlot::Count)> input;
    std::array<bool, static_cast<std::size_t>(ActionSlot::Count)> inputActive{};
    bool updating = false;
    std::array<ActionResult, static_cast<std::size_t>(ActionSlot::Count)> result;
    std::string movementError;
    Draft draft;
    HeatSample heatSample; // Empty key means no uncommitted annotation.
    HeatHint heatHint;     // Null owner means no committed annotation.
    std::vector<SharedFact> sharedFacts, sharedDraft;
    std::deque<Event> events;
    // Events published by the session whose main is currently running. Only an
    // accepted main call commits them; any rejected/terminal call discards them.
    std::vector<Event> eventDraft;
    std::uint64_t nextEventSeq = 1;
    std::uint64_t eventsPublished = 0, eventsDelivered = 0, eventsDropped = 0, eventsExpired = 0,
                  eventsDedupeRejected = 0;

    // Plugin session starts requested from main(); created after the Lua frame
    // ends so the sessions container is never mutated while it is iterated.
    struct PendingPluginStart {
        std::string id, source, packageRoot;
    };

    std::vector<PendingPluginStart> pendingPluginStarts;
    unsigned pluginStartsThisTick = 0;
    std::uint64_t hostTickCalls = 0, activeFrames = 0, reentrantTickCalls = 0;
    Timing tickTiming, observeTiming, refreshCoreTiming, luaTiming;

    Value ProfileValue() const {
        return Value::Object({{"scope", "runtime_lifetime"},
                              {"host_tick_calls", hostTickCalls},
                              {"active_frames", activeFrames},
                              {"reentrant_tick_calls", reentrantTickCalls},
                              {"tick", tickTiming.Status()},
                              {"observe", observeTiming.Status()},
                              {"refresh_core", refreshCoreTiming.Status()},
                              {"lua", luaTiming.Status()},
                              {"events", Value::Object({{"published", eventsPublished},
                                                        {"delivered", eventsDelivered},
                                                        {"dropped", eventsDropped},
                                                        {"expired", eventsExpired},
                                                        {"dedupe_rejected", eventsDedupeRejected}})}});
    }

    static std::size_t PhaseIndex(const std::string& name) {
        for (std::size_t i = 0; i < kSessionPhaseNames.size(); ++i)
            if (name == kSessionPhaseNames[i]) return i;
        return kSessionPhaseNames.size();
    }

    static bool WallBudgetExceeded(const Session& session, Clock::time_point now) {
        return !session.config.budgetInstructions
               && std::chrono::duration<double, std::milli>(now - session.started).count() >= session.config.budgetMs;
    }

    static void NoteOverrun(Session& session) {
        if (session.overran) return;
        session.overran = true;
        if (session.phaseActive) session.overrunPhase = kSessionPhaseNames[session.phase];
    }

    static void FinishPhase(Session& session, Clock::time_point finished) {
        if (!session.phaseActive) return;
        session.phaseTimings[session.phase].Record(
            std::chrono::duration<double, std::micro>(finished - session.phaseStarted).count());
        session.phaseActive = false;
    }

    Value SessionProfileValue(const Session& session) const {
        auto phases = Value::Object({});
        for (std::size_t i = 0; i < kSessionPhaseNames.size(); ++i)
            phases[kSessionPhaseNames[i]] = session.phaseTimings[i].Status();
        return Value::Object(
            {{"scope", "session"},
             {"initialization_us", session.initializationUs},
             {"last_overrun_phase", session.lastOverrunPhase.empty() ? Value{} : Value(session.lastOverrunPhase)},
             {"phases", std::move(phases)}});
    }

    // Native I/O may pump a host frame. Defer cancellation until no Lua or
    // native submission is on the stack, and never recursively invoke main.
    struct UpdateScope {
        explicit UpdateScope(Impl& owner) : runtime(owner) { runtime.updating = true; }

        ~UpdateScope() {
            runtime.DrainCancellations();
            runtime.updating = false;
        }

        Impl& runtime;
    };

    void DrainCancellations() {
        while (!cancellations.empty()) {
            auto requests = std::move(cancellations);
            cancellations.clear();
            for (const auto& request : requests)
                for (auto& session : sessions)
                    if (session->id == request.first) {
                        Finish(*session, "cancelled", request.second);
                        break;
                    }
        }
    }

    static Session& Self(lua_State* lua) { return **static_cast<Session**>(lua_getextraspace(lua)); }

    // Package sessions keep the Lua stack trace of a failed call so require()
    // failures and module runtime errors retain their source module and line.
    static int Traceback(lua_State* lua) {
        const char* message = lua_tostring(lua, 1);
        std::string fallback;
        if (message == nullptr) {
            if (luaL_callmeta(lua, 1, "__tostring") && lua_type(lua, -1) == LUA_TSTRING)
                message = lua_tostring(lua, -1);
            else {
                fallback = std::string("(error object is a ") + luaL_typename(lua, 1) + " value)";
                message = fallback.c_str();
            }
        }
        luaL_traceback(lua, lua, message, 1);
        return 1;
    }

    // Wraps the native Lua file searcher without changing require() semantics:
    // the same loader and extra value are returned, and the resolved source file
    // is recorded so the session can report where each module came from.
    static int TrackModule(lua_State* lua) {
        lua_pushvalue(lua, lua_upvalueindex(1));
        lua_pushvalue(lua, 1);
        lua_call(lua, 1, 2);
        if (lua_isfunction(lua, -2)) {
            lua_Debug frame{};
            lua_pushvalue(lua, -2);
            if (lua_getinfo(lua, ">S", &frame) != 0 && frame.source != nullptr) {
                const auto* name = lua_tostring(lua, 1);
                if (name != nullptr)
                    Self(lua).modules.emplace_back(name, frame.source[0] == '@' ? frame.source + 1 : frame.source);
            }
        }
        return 2;
    }

    // Resolves require() inside this session against the package directory, then
    // falls back to the environment's own module path instead of replacing it.
    void OpenPackage(Session& session) {
        auto* lua = session.lua;
        lua_getglobal(lua, "package");
        lua_getfield(lua, -1, "path");
        const char* previous = lua_tostring(lua, -1);
        const std::string path = session.packageRoot + "/?.lua;" + session.packageRoot + "/?/init.lua;"
                                 + (previous != nullptr ? previous : "");
        lua_pop(lua, 1);
        lua_pushlstring(lua, path.data(), path.size());
        lua_setfield(lua, -2, "path");
        lua_getfield(lua, -1, "searchers");
        lua_rawgeti(lua, -1, 2);
        lua_pushcclosure(lua, TrackModule, 1);
        lua_rawseti(lua, -2, 2);
        lua_pop(lua, 2);
    }

    // Message handler for package sessions; zero means the call has no handler.
    int PushErrorHandler(Session& session) {
        if (!session.PackageMode()) return 0;
        lua_pushcfunction(session.lua, Traceback);
        return lua_gettop(session.lua);
    }

    static void Budget(lua_State* lua, lua_Debug*) {
        auto& session = Self(lua);
        if (session.config.budgetInstructions || WallBudgetExceeded(session, Clock::now())) {
            NoteOverrun(session);
            luaL_error(lua, "tick execution budget exceeded");
        }
    }

    static void BeginCall(Session& session) {
        // Reset the VM counter separately for initialization and every main call.
        // The steady clock still measures pauses for diagnostics, not as Lua work.
        if (session.config.budgetInstructions)
            lua_sethook(session.lua, Budget, LUA_MASKCOUNT, session.config.budgetInstructions);
        session.started = Clock::now();
    }

    static Session& Invocation(lua_State* lua) {
        auto& session = Self(lua);
        if (session.runtime.current != &session || !session.Active())
            luaL_error(lua, "player input is only available inside main(context)");
        return session;
    }

    static int RecordHeatSample(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session || session.observer)
            return luaL_error(lua, "heat_sample is only available inside action main(context)");
        runtime.heatSample.key.clear();
        if (lua_gettop(lua) < 1 || lua_gettop(lua) > 2 || lua_type(lua, 1) != LUA_TSTRING)
            return luaL_error(lua, "heat_sample expects a context key and an optional object id");
        std::size_t length = 0;
        const auto* key = lua_tolstring(lua, 1, &length);
        if (length == 0 || length > 256 || !std::all_of(key, key + length, [](char c) {
                return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
                       || c == ':' || c == '-' || c == '.';
            }))
            return luaL_error(lua, "invalid heat_sample context key");
        std::uint32_t objectId = 0;
        if (!lua_isnoneornil(lua, 2)) {
            int integral = 0;
            const auto id = lua_tointegerx(lua, 2, &integral);
            if (lua_type(lua, 2) != LUA_TNUMBER || !integral || id <= 0 || static_cast<std::uint64_t>(id) > UINT32_MAX)
                return luaL_error(lua, "heat_sample object id must be a positive uint32");
            objectId = static_cast<std::uint32_t>(id);
        }
        runtime.heatSample = HeatSample{std::string(key, length), objectId};
        return 0;
    }

    static int AttackTerrain(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session || session.observer)
            return luaL_error(lua, "attack_terrain is only available inside action main(context)");
        int validSkill = 0, validObject = 0;
        const auto skill = lua_tointegerx(lua, 1, &validSkill);
        const auto object = lua_tointegerx(lua, 2, &validObject);
        std::size_t length = 0;
        const auto* direction = lua_type(lua, 3) == LUA_TSTRING ? lua_tolstring(lua, 3, &length) : nullptr;
        const bool left = length == 4 && std::memcmp(direction, "left", 4) == 0;
        const bool right = length == 5 && std::memcmp(direction, "right", 5) == 0;
        const auto arity = lua_gettop(lua);
        int validFar = 0;
        const auto far = arity == 4 ? lua_tointegerx(lua, 4, &validFar) : 0;
        if (arity < 3 || arity > 4 || lua_type(lua, 1) != LUA_TNUMBER || lua_type(lua, 2) != LUA_TNUMBER || !validSkill
            || skill < 0 || (skill == 0 && arity != 4) || static_cast<std::uint64_t>(skill) > UINT32_MAX || !validObject
            || object <= 0 || static_cast<std::uint64_t>(object) > UINT32_MAX || (!left && !right)
            || (arity == 4 && (lua_type(lua, 4) != LUA_TNUMBER || !validFar || far <= 0 || far > INT32_MAX)))
            return luaL_error(lua,
                              "attack_terrain expects skill id, object id, left or right and optional far distance");
        auto result = Fact::Unknown;
        unsigned cost = 1;
        if (far != 0) {
            // Ordinary attacks use the current weapon; reserve the widest supported fan of rays.
            if (skill == 0 || skill == 5001003) cost = 3;
            if (skill == 3001004 || skill == 3001005 || skill == 3111006) cost = 2;
        }
        if (session.trajectoryReads + cost <= 12 && runtime.SameSharedRole(session) && runtime.observed.ready) {
            session.trajectoryReads += cost;
            result =
                runtime.adapter.AttackTerrain(static_cast<std::uint32_t>(skill), static_cast<std::uint32_t>(object),
                                              left, static_cast<std::int32_t>(far));
        }
        if (result == Fact::Unknown)
            lua_pushnil(lua);
        else
            lua_pushboolean(lua, result == Fact::True);
        return 1;
    }

    static int ProfileMark(lua_State* lua) {
        auto& session = Self(lua);
        if (session.runtime.current != &session || !session.Active())
            return luaL_error(lua, "tick profiling is only available inside main(context)");
        if (lua_gettop(lua) != 1) return luaL_error(lua, "profile_mark accepts one phase name");
        std::size_t length = 0;
        const char* value = luaL_checklstring(lua, 1, &length);
        const std::string name(value, length);
        const auto phase = PhaseIndex(name);
        if (phase == kSessionPhaseNames.size()) return luaL_error(lua, "undefined tick profile phase");
        const auto now = Clock::now();
        if (WallBudgetExceeded(session, now)) NoteOverrun(session);
        FinishPhase(session, now);
        session.phase = phase;
        session.phaseStarted = now;
        session.phaseActive = true;
        return 0;
    }

    static int Reply(lua_State* lua, bool ok, const char* reason = nullptr) {
        lua_pushboolean(lua, ok);
        if (reason != nullptr)
            lua_pushstring(lua, reason);
        else
            lua_pushnil(lua);
        return 2;
    }

    bool SameSharedRole(const Session& session) const {
        return session.actorKnown && session.actorId != 0 && observed.characterKnown
               && observed.character.id == session.actorId && observed.instanceId == session.instanceId;
    }

    static int SessionStatus(lua_State* lua) {
        auto& caller = Self(lua);
        auto& runtime = caller.runtime;
        if (lua_gettop(lua) != 1 || lua_type(lua, 1) != LUA_TSTRING)
            return luaL_error(lua, "session_status expects one session id");
        std::size_t length = 0;
        const char* id = lua_tolstring(lua, 1, &length);
        const bool publicId = length == 32 && std::all_of(id, id + length, [](char c) {
                                  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
                              });
        // Plugin ids use a namespaced form (for example `plugin:hunt:1`) so a
        // host can inspect an admitted or rejected plugin session.
        const bool pluginId = length > 0 && length <= kPluginIdBytes && std::find(id, id + length, ':') != id + length
                              && std::all_of(id, id + length, [](char c) {
                                     return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                                            || c == '.' || c == '_' || c == '-' || c == ':';
                                 });
        if (!publicId && !pluginId) return luaL_error(lua, "invalid session id");
        if (runtime.current == &caller && !caller.instanceId.empty() && runtime.SameSharedRole(caller)) {
            for (const auto& target : runtime.sessions) {
                if (!target->observer && target->id == std::string(id, length) && !target->instanceId.empty()
                    && runtime.SameSharedRole(*target)) {
                    PushValue(lua, Value::Object({{"status", target->status},
                                                  {"control_released", !runtime.OwnsInput(*target)},
                                                  {"reason", target->reason.empty() ? Value{} : Value(target->reason)},
                                                  {"return_reason", target->returnReason},
                                                  {"accepted_return_reason", target->acceptedReturnReason}}));
                    return 1;
                }
            }
        }
        lua_pushnil(lua);
        return 1;
    }

    void PruneSharedFacts(Clock::time_point at, bool changedScene = false) {
        sharedFacts.erase(
            std::remove_if(sharedFacts.begin(), sharedFacts.end(),
                           [&](const SharedFact& fact) {
                               return at >= fact.expires || !fact.owner->Active() || !SameSharedRole(*fact.owner)
                                      || (!fact.roleScope
                                          && (changedScene || fact.generation != observed.sceneGeneration));
                           }),
            sharedFacts.end());
    }

    static std::string SharedTopic(lua_State* lua) {
        if (lua_type(lua, 1) != LUA_TSTRING) return {};
        std::size_t length = 0;
        const auto* topic = lua_tolstring(lua, 1, &length);
        if (length == 0 || length > 64 || !std::all_of(topic, topic + length, [](char c) {
                return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.'
                       || c == '_' || c == '-';
            }))
            return {};
        return std::string(topic, length);
    }

    static int PublishSharedFact(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session || !runtime.SameSharedRole(session))
            return Reply(lua, false, "shared_role_unavailable");
        const auto topic = SharedTopic(lua);
        if (topic.empty()) return Reply(lua, false, "invalid_shared_topic");
        std::size_t scopeLength = 0;
        const auto* scope = lua_type(lua, 4) == LUA_TSTRING ? lua_tolstring(lua, 4, &scopeLength) : nullptr;
        const bool role = scopeLength == 4 && std::memcmp(scope, "role", 4) == 0;
        const bool scene = scopeLength == 5 && std::memcmp(scope, "scene", 5) == 0;
        if (lua_gettop(lua) != 4 || !lua_isinteger(lua, 3) || lua_tointeger(lua, 3) <= 0
            || static_cast<std::uint64_t>(lua_tointeger(lua, 3)) > UINT32_MAX || (!role && !scene))
            return Reply(lua, false, "invalid_shared_options");
        if (scene && runtime.observed.sceneGeneration == 0) return Reply(lua, false, "shared_scene_unavailable");
        const auto at = runtime.now();
        runtime.PruneSharedFacts(at);
        auto& facts = runtime.sharedFacts;
        auto& draft = runtime.sharedDraft;
        const auto hasTopic = [&](const SharedFact& fact) { return fact.topic == topic; };
        const auto existing = std::find_if(facts.begin(), facts.end(), hasTopic);
        if (existing != facts.end() && existing->owner != &session) return Reply(lua, false, "shared_topic_owned");
        const auto pending = std::find_if(draft.begin(), draft.end(), hasTopic);
        if (existing == facts.end() && pending == draft.end()
            && facts.size() + std::count_if(draft.begin(), draft.end(), [&](const SharedFact& fact) {
                   return std::none_of(facts.begin(), facts.end(),
                                       [&](const SharedFact& committed) { return committed.topic == fact.topic; });
               }) >= kSharedFactCount)
            return Reply(lua, false, "shared_capacity");
        SharedValue value;
        value.object = lua_istable(lua, 2);
        if (value.object) {
            std::size_t bytes = 2; // Braces, followed by each encoded key, colon, value, and separator.
            lua_pushnil(lua);
            while (lua_next(lua, 2) != 0) {
                std::string key;
                SharedScalar scalar;
                if (!ReadUtf8Text(lua, -2, key, kSharedFactBytes) || !ReadSharedScalar(lua, -1, scalar))
                    return Reply(lua, false, "invalid_shared_value");
                bytes += Value(key).Dump().size() + 1 + scalar.EncodedBytes() + !value.fields.empty();
                if (bytes > kSharedFactBytes) return Reply(lua, false, "shared_value_too_large");
                value.fields.emplace_back(std::move(key), std::move(scalar));
                lua_pop(lua, 1);
            }
        } else {
            if (!ReadSharedScalar(lua, 2, value.scalar)) return Reply(lua, false, "invalid_shared_value");
            if (value.scalar.EncodedBytes() > kSharedFactBytes) return Reply(lua, false, "shared_value_too_large");
        }
        SharedFact fact{topic,    std::move(value),
                        &session, at + std::chrono::milliseconds(lua_tointeger(lua, 3)),
                        role,     runtime.observed.sceneGeneration};
        if (pending == draft.end())
            draft.push_back(std::move(fact));
        else
            *pending = std::move(fact);
        return Reply(lua, true);
    }

    static int ReadSharedFact(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session || !runtime.SameSharedRole(session)) {
            lua_pushnil(lua);
            return 1;
        }
        const auto topic = SharedTopic(lua);
        const auto at = runtime.now();
        const auto found =
            std::find_if(runtime.sharedFacts.begin(), runtime.sharedFacts.end(),
                         [&](const SharedFact& fact) { return fact.topic == topic && at < fact.expires; });
        if (found == runtime.sharedFacts.end()) {
            lua_pushnil(lua);
        } else {
            lua_createtable(lua, 0, 3);
            found->value.Push(lua);
            lua_setfield(lua, -2, "value");
            lua_pushlstring(lua, found->owner->id.data(), found->owner->id.size());
            lua_setfield(lua, -2, "session_id");
            lua_pushstring(lua, found->roleScope ? "role" : "scene");
            lua_setfield(lua, -2, "scope");
        }
        return 1;
    }

    // Event topics are ASCII identifiers with `.` `_` `-` `:` separators.
    static bool ValidEventTopic(const char* text, std::size_t length) {
        if (text == nullptr || length == 0 || length > kEventTopicBytes) return false;
        return std::all_of(text, text + length, [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_'
                   || c == '-' || c == ':';
        });
    }

    static int EventError(lua_State* lua, const char* reason) {
        lua_pushnil(lua);
        lua_pushstring(lua, reason);
        return 2;
    }

    // Committed events older than their TTL are removed at the start of a host
    // tick; poll additionally skips events that expire while it is iterating.
    void PruneEvents(Clock::time_point at) {
        const auto previous = events.size();
        events.erase(
            std::remove_if(events.begin(), events.end(), [&](const Event& event) { return at >= event.expires; }),
            events.end());
        eventsExpired += previous - events.size();
    }

    void CommitEvents(Session& session) {
        std::size_t committed = 0;
        for (auto& pending : eventDraft) {
            events.push_back(std::move(pending));
            ++committed;
        }
        eventDraft.clear();
        session.eventPublished += committed;
        eventsPublished += committed;
        // The bus is bounded; admission already rejects a full bus, so this is
        // only a defensive bound under concurrent expiries and drafts.
        while (events.size() > kEventCount) {
            events.pop_front();
            ++eventsDropped;
        }
    }

    static int PublishEvent(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session) return EventError(lua, "outside_main");
        const int count = lua_gettop(lua);
        if (count < 2 || count > 3) return EventError(lua, "invalid_options");
        std::string topic;
        if (lua_type(lua, 1) == LUA_TSTRING) {
            std::size_t length = 0;
            const char* text = lua_tolstring(lua, 1, &length);
            if (!ValidEventTopic(text, length)) return EventError(lua, "invalid_topic");
            topic.assign(text, length);
        } else {
            return EventError(lua, "invalid_topic");
        }
        std::string level = "normal";
        std::int64_t ttlMs = kEventTtlDefaultMs;
        std::string dedupe;
        if (count == 3) {
            if (!lua_istable(lua, 3)) return EventError(lua, "invalid_options");
            lua_pushnil(lua);
            while (lua_next(lua, 3) != 0) {
                if (lua_type(lua, -2) != LUA_TSTRING) return EventError(lua, "invalid_options");
                const std::string key = lua_tostring(lua, -2);
                if (key == "level") {
                    if (lua_type(lua, -1) != LUA_TSTRING) return EventError(lua, "invalid_level");
                    level = lua_tostring(lua, -1);
                    if (level != "normal" && level != "urgent") return EventError(lua, "invalid_level");
                } else if (key == "ttl_ms") {
                    if (!lua_isinteger(lua, -1)) return EventError(lua, "invalid_ttl");
                    ttlMs = static_cast<std::int64_t>(lua_tointeger(lua, -1));
                    if (ttlMs < kEventTtlMinMs || ttlMs > kEventTtlMaxMs) return EventError(lua, "invalid_ttl");
                } else if (key == "dedupe") {
                    if (lua_type(lua, -1) != LUA_TSTRING) return EventError(lua, "invalid_dedupe");
                    std::size_t length = 0;
                    const char* text = lua_tolstring(lua, -1, &length);
                    if (length > kEventDedupeBytes) return EventError(lua, "invalid_dedupe");
                    dedupe.assign(text, length);
                } else {
                    return EventError(lua, "invalid_options");
                }
                lua_pop(lua, 1);
            }
        }
        SharedValue value;
        value.object = lua_istable(lua, 2);
        if (value.object) {
            std::size_t bytes = 2; // Braces, then each key, colon, value and separator.
            lua_pushnil(lua);
            while (lua_next(lua, 2) != 0) {
                std::string key;
                SharedScalar scalar;
                if (!ReadUtf8Text(lua, -2, key, kSharedFactBytes) || !ReadSharedScalar(lua, -1, scalar))
                    return EventError(lua, "invalid_value");
                bytes += Value(key).Dump().size() + 1 + scalar.EncodedBytes() + !value.fields.empty();
                if (bytes > kEventValueBytes) return EventError(lua, "event_value_too_large");
                value.fields.emplace_back(std::move(key), std::move(scalar));
                lua_pop(lua, 1);
            }
        } else {
            if (lua_type(lua, 2) == LUA_TSTRING && lua_rawlen(lua, 2) > kEventValueBytes)
                return EventError(lua, "event_value_too_large");
            if (!ReadSharedScalar(lua, 2, value.scalar)) return EventError(lua, "invalid_value");
            if (value.scalar.EncodedBytes() > kEventValueBytes) return EventError(lua, "event_value_too_large");
        }
        const auto at = runtime.now();
        if (!dedupe.empty()) {
            const auto repeated = [&](const Event& event) {
                return event.topic == topic && event.dedupe == dedupe && at < event.expires;
            };
            if (std::any_of(runtime.events.begin(), runtime.events.end(), repeated)
                || std::any_of(runtime.eventDraft.begin(), runtime.eventDraft.end(), repeated)) {
                ++runtime.eventsDedupeRejected;
                return EventError(lua, "dedupe_repeat");
            }
        }
        std::size_t active = runtime.eventDraft.size();
        for (const auto& event : runtime.events)
            if (at < event.expires) ++active;
        if (active >= kEventCount) return EventError(lua, "event_bus_full");
        Event event;
        event.seq = runtime.nextEventSeq++;
        event.topic = std::move(topic);
        event.level = std::move(level);
        event.dedupe = std::move(dedupe);
        event.source = session.id;
        event.value = std::move(value);
        event.publishedMs = std::chrono::duration_cast<std::chrono::milliseconds>(at - runtime.boot).count();
        event.expires = at + std::chrono::milliseconds(ttlMs);
        runtime.eventDraft.push_back(std::move(event));
        lua_pushinteger(lua, static_cast<lua_Integer>(runtime.eventDraft.back().seq));
        return 1;
    }

    static int PollEvents(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session) return EventError(lua, "outside_main");
        if (session.eventPollCalls >= kEventPollBudget) {
            ++session.eventOverBudget;
            return EventError(lua, "poll_budget_exceeded");
        }
        ++session.eventPollCalls;
        const auto at = runtime.now();
        lua_createtable(lua, 0, 2);
        lua_createtable(lua, 0, static_cast<int>(kEventPollBatch));
        int count = 0;
        for (const auto& event : runtime.events) {
            if (event.seq <= session.eventCursor) continue;
            if (at >= event.expires) {
                // Expired events advance the cursor so the poll never stalls on them.
                session.eventCursor = event.seq;
                continue;
            }
            if (count >= static_cast<int>(kEventPollBatch)) break;
            lua_createtable(lua, 0, 6);
            lua_pushinteger(lua, static_cast<lua_Integer>(event.seq));
            lua_setfield(lua, -2, "seq");
            lua_pushlstring(lua, event.topic.data(), event.topic.size());
            lua_setfield(lua, -2, "topic");
            lua_pushlstring(lua, event.level.data(), event.level.size());
            lua_setfield(lua, -2, "level");
            event.value.Push(lua);
            lua_setfield(lua, -2, "value");
            lua_pushlstring(lua, event.source.data(), event.source.size());
            lua_setfield(lua, -2, "source");
            lua_pushinteger(lua, static_cast<lua_Integer>(event.publishedMs));
            lua_setfield(lua, -2, "published_ms");
            lua_rawseti(lua, -2, ++count);
            session.eventCursor = event.seq;
            ++session.eventReceived;
            ++runtime.eventsDelivered;
        }
        lua_setfield(lua, -2, "events");
        lua_pushinteger(lua, static_cast<lua_Integer>(session.eventCursor));
        lua_setfield(lua, -2, "next");
        return 1;
    }

    void ReleaseChat(Session& session, bool completed = false) {
        if (chatOwner != &session) return;
        chatOwner = nullptr;
        const auto& fields = session.returnValue.Members();
        if (completed && session.PackageMode() && !session.instanceId.empty() && SameSharedRole(session)
            && std::any_of(fields.begin(), fields.end(), [](const auto& field) {
                   return field.first == "chat_handoff" && field.second.Type() == Value::Kind::Boolean
                          && field.second.Boolean();
               })) {
            chatHandoff = &session;
            return;
        }
        adapter.ReleaseChat();
    }

    void DropChatHandoff() {
        if (!chatHandoff) return;
        chatHandoff = nullptr;
        adapter.ReleaseChat();
    }

    enum class ChatRead { Poll, Sent, Info };

    static int ReadChat(lua_State* lua, ChatRead read) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        const bool poll = read == ChatRead::Poll;
        const int args = lua_gettop(lua);
        std::string previous;
        const char* reason = nullptr;
        if (runtime.current != &session)
            reason = "outside_main";
        else if (args > (poll ? 1 : 0) || (args == 1 && !lua_isnil(lua, 1) && !ReadChatText(lua, 1, previous, 128)))
            reason = "invalid_options";
        else if ((read == ChatRead::Sent || (poll && runtime.chatOwner)) && runtime.chatOwner != &session)
            reason = "chat_busy";
        else {
            if (poll && runtime.chatHandoff) {
                const auto& from = *runtime.chatHandoff;
                if (from.id == previous && from.status == "completed" && from.packageRoot == session.packageRoot
                    && runtime.SameSharedRole(from) && runtime.SameSharedRole(session)) {
                    runtime.chatHandoff = nullptr;
                    runtime.adapter.SentChat(); // Only incoming messages cross the handoff.
                } else {
                    runtime.DropChatHandoff(); // Ordinary readers start at the current tail.
                }
            }
            const auto value = poll                     ? runtime.adapter.PollChat()
                               : read == ChatRead::Sent ? runtime.adapter.SentChat()
                                                        : runtime.adapter.ChatInfo();
            if (value.Type() != Value::Kind::Null) {
                if (poll) runtime.chatOwner = &session;
                PushValue(lua, value);
                return 1;
            }
            if (poll) runtime.ReleaseChat(session);
            reason = "unsupported";
        }
        lua_pushnil(lua);
        lua_pushstring(lua, reason);
        return 2;
    }

    static int PollChat(lua_State* lua) { return ReadChat(lua, ChatRead::Poll); }

    static int SentChat(lua_State* lua) { return ReadChat(lua, ChatRead::Sent); }

    static int ChatInfo(lua_State* lua) { return ReadChat(lua, ChatRead::Info); }

    static int SendChat(lua_State* lua, bool whisper) {
        auto& session = Self(lua);
        if (session.runtime.current != &session) return Reply(lua, false, "outside_main");
        const int textIndex = whisper ? 2 : 1;
        const int count = lua_gettop(lua);
        ChatMetadata meta;
        if (count == textIndex + 1 && lua_istable(lua, count)) {
            lua_pushnil(lua);
            while (lua_next(lua, count)) {
                std::string key;
                if (!ReadUtf8Text(lua, -2, key, 8) || (key != "source" && key != "reply_to"))
                    return Reply(lua, false, "invalid_options");
                auto& value = key == "source" ? meta.source : meta.replyTo;
                if (!ReadChatText(lua, -1, value, key == "source" ? 32 : 128)
                    || value.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
                           != std::string::npos)
                    return Reply(lua, false, "invalid_options");
                lua_pop(lua, 1);
            }
        } else if (count != textIndex) {
            return Reply(lua, false, "invalid_options");
        }
        std::string target, text, error;
        if (whisper && !ReadChatText(lua, 1, target, kChatTargetBytes)) return Reply(lua, false, "invalid_target");
        if (!ReadChatText(lua, textIndex, text, kChatTextBytes)) return Reply(lua, false, "invalid_text");
        if (meta.source == "director" && !meta.replyTo.empty()) meta.scriptId = session.id;
        if (!session.runtime.adapter.SendChat(target, text, meta, error)) return Reply(lua, false, error.c_str());
        lua_pushboolean(lua, 1);
        return 1;
    }

    static int Whisper(lua_State* lua) { return SendChat(lua, true); }

    static int PartyChat(lua_State* lua) { return SendChat(lua, false); }

    static int ChangeChannel(lua_State* lua) {
        auto& session = Self(lua);
        if (session.runtime.current != &session) return Reply(lua, false, "outside_main");
        if (lua_gettop(lua) != 1 || !lua_isinteger(lua, 1)) return Reply(lua, false, "invalid_channel");
        const auto channel = lua_tointeger(lua, 1);
        if (channel < 1 || channel > 20) return Reply(lua, false, "invalid_channel");
        std::string error;
        if (!session.runtime.adapter.ChangeChannel(static_cast<std::uint32_t>(channel), error))
            return Reply(lua, false, error.c_str());
        lua_pushboolean(lua, 1);
        return 1;
    }

    // Plugin ids share the event topic character set: ASCII identifiers with
    // `.` `_` `-` `:` separators.
    static bool ValidPluginId(const char* text, std::size_t length) {
        if (text == nullptr || length == 0 || length > kPluginIdBytes) return false;
        return std::all_of(text, text + length, [](char c) {
            return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_'
                   || c == '-' || c == ':';
        });
    }

    static int PluginError(lua_State* lua, const char* reason) {
        lua_pushnil(lua);
        lua_pushstring(lua, reason);
        return 2;
    }

    // Queue a plugin session for delayed admission at the end of this host tick.
    static int StartPluginSession(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session) return PluginError(lua, "outside_main");
        if (lua_gettop(lua) < 2 || lua_gettop(lua) > 3) return PluginError(lua, "invalid_options");
        std::size_t idLength = 0;
        const char* id = lua_type(lua, 1) == LUA_TSTRING ? lua_tolstring(lua, 1, &idLength) : nullptr;
        if (!ValidPluginId(id, idLength)) return PluginError(lua, "invalid_id");
        if (lua_type(lua, 2) != LUA_TSTRING) return PluginError(lua, "invalid_source");
        std::size_t sourceLength = 0;
        const char* source = lua_tolstring(lua, 2, &sourceLength);
        if (sourceLength == 0 || !ValidUtf8Bytes(source, sourceLength)) return PluginError(lua, "invalid_source");
        if (sourceLength > kPluginSourceBytes) return PluginError(lua, "source_too_large");
        std::string packageRoot;
        if (lua_gettop(lua) == 3 && !lua_isnil(lua, 3)) {
            if (lua_type(lua, 3) != LUA_TSTRING) return PluginError(lua, "invalid_package_root");
            std::size_t length = 0;
            const char* text = lua_tolstring(lua, 3, &length);
            if (length > kPluginPackageRootBytes) return PluginError(lua, "package_root_too_large");
            packageRoot.assign(text, length);
        }
        const std::string scriptId(id, idLength);
        for (const auto& existing : runtime.sessions)
            if (existing->id == scriptId) return PluginError(lua, "script_session_exists");
        for (const auto& pending : runtime.pendingPluginStarts)
            if (pending.id == scriptId) return PluginError(lua, "script_session_exists");
        if (runtime.pluginStartsThisTick >= kPluginStartPerTick) return PluginError(lua, "plugin_start_queue_full");
        ++runtime.pluginStartsThisTick;
        runtime.pendingPluginStarts.push_back({scriptId, std::string(source, sourceLength), std::move(packageRoot)});
        lua_pushlstring(lua, scriptId.data(), scriptId.size());
        return 1;
    }

    static int StopPluginSession(lua_State* lua) {
        auto& session = Self(lua);
        auto& runtime = session.runtime;
        if (runtime.current != &session) return PluginError(lua, "outside_main");
        if (lua_gettop(lua) < 1 || lua_gettop(lua) > 2) return PluginError(lua, "invalid_options");
        std::size_t idLength = 0;
        const char* id = lua_type(lua, 1) == LUA_TSTRING ? lua_tolstring(lua, 1, &idLength) : nullptr;
        if (!ValidPluginId(id, idLength)) return PluginError(lua, "invalid_id");
        std::string reason = "plugin_stop";
        if (lua_gettop(lua) == 2 && !lua_isnil(lua, 2)) {
            if (lua_type(lua, 2) != LUA_TSTRING) return PluginError(lua, "invalid_reason");
            std::size_t length = 0;
            const char* text = lua_tolstring(lua, 2, &length);
            if (length > kPluginStopReasonBytes) return PluginError(lua, "invalid_reason");
            if (length != 0) reason.assign(text, length);
        }
        const std::string scriptId(id, idLength);
        Session* target = nullptr;
        for (auto& candidate : runtime.sessions)
            if (candidate->id == scriptId) {
                target = candidate.get();
                break;
            }
        if (target == nullptr) return PluginError(lua, "session_not_found");
        if (target == &session) return PluginError(lua, "cannot_stop_self");
        if (target->observer) return PluginError(lua, "observer_not_stoppable");
        if (target->status != "running") return PluginError(lua, "session_not_running");
        runtime.cancellations.emplace_back(scriptId, reason);
        lua_pushboolean(lua, 1);
        return 1;
    }

    bool DirectionBlocked(std::size_t axis, const Session& session) const {
        const auto& protection = movementProtection[axis];
        return protection.releasing || (protection.owner && protection.owner != &session)
               || (draft.movementSet[axis] && draft.movementProtected[axis] && draft.movementOwner[axis] != &session);
    }

    static int Move(lua_State* lua) {
        auto& session = Invocation(lua);
        const auto count = lua_gettop(lua);
        if (count > 2) return luaL_error(lua, "move accepts a direction or nil and optional axis");
        auto& target = session.runtime.draft;
        if (lua_isnoneornil(lua, 1)) {
            int axis = -1;
            if (count == 2) {
                luaL_checktype(lua, 2, LUA_TSTRING);
                const auto* name = lua_tostring(lua, 2);
                if (lua_rawlen(lua, 2) != 1 || (name[0] != 'x' && name[0] != 'y'))
                    return luaL_error(lua, "undefined movement axis");
                axis = name[0] == 'x' ? 0 : 1;
            }
            for (int i = 0; i < 2; ++i)
                if (axis < 0 || axis == i) {
                    const auto* owner = target.movementSet[i]
                                            ? (target.movement[i].empty() ? nullptr : target.movementOwner[i])
                                            : session.runtime.movementOwner[i];
                    if (owner != &session) continue;
                    target.movementSet[i] = true;
                    target.movement[i].clear();
                    target.movementOwner[i] = &session;
                    target.movementProtected[i] = false;
                }
        } else {
            const auto transaction = static_cast<std::size_t>(ActionSlot::Transaction);
            if (session.runtime.inputActive[transaction]
                || (target.actionSet[transaction] && target.action[transaction].kind != ActionKind::Stop))
                return Reply(lua, false, "input_busy");
            const bool protect = count == 2;
            if (protect
                && (lua_type(lua, 2) != LUA_TSTRING || lua_rawlen(lua, 2) != 9
                    || std::memcmp(lua_tostring(lua, 2), "protected", 9) != 0))
                return luaL_error(lua, "invalid movement protection mode");
            luaL_checktype(lua, 1, LUA_TSTRING);
            const auto* direction = lua_tostring(lua, 1);
            if (std::strlen(direction) != lua_rawlen(lua, 1)) return luaL_error(lua, "undefined movement direction");
            int axis = -1;
            if (std::strcmp(direction, "left") == 0 || std::strcmp(direction, "right") == 0) axis = 0;
            if (std::strcmp(direction, "up") == 0 || std::strcmp(direction, "down") == 0) axis = 1;
            if (axis < 0) return luaL_error(lua, "undefined movement direction");
            if (session.runtime.DirectionBlocked(axis, session)) return Reply(lua, false, "input_slot_protected");
            const bool retainProtection =
                target.movementSet[axis] && target.movementOwner[axis] == &session && target.movementProtected[axis];
            target.movementProtected[axis] = protect || retainProtection;
            target.movementSet[axis] = true;
            target.movement[axis] = direction;
            target.movementOwner[axis] = &session;
        }
        return Reply(lua, true);
    }

    static std::size_t SlotIndex(ActionKind kind) {
        switch (kind) {
        case ActionKind::Attack:
            return static_cast<std::size_t>(ActionSlot::Attack);
        case ActionKind::Jump:
            return static_cast<std::size_t>(ActionSlot::Jump);
        case ActionKind::UseItem:
            return static_cast<std::size_t>(ActionSlot::Item);
        case ActionKind::Pickup:
            return static_cast<std::size_t>(ActionSlot::Pickup);
        default:
            return static_cast<std::size_t>(ActionSlot::Transaction);
        }
    }

    bool TransactionBusy() const {
        if (!movement[0].empty() || !movement[1].empty() || !held.empty() || !adapter.HeldKeysSettled()) return true;
        for (std::size_t i = 0; i < input.size(); ++i)
            if (inputActive[i] || (draft.actionSet[i] && draft.action[i].kind != ActionKind::Stop)
                || !adapter.ActionIntentSettled(static_cast<ActionSlot>(i)))
                return true;
        return (draft.movementSet[0] && !draft.movement[0].empty())
               || (draft.movementSet[1] && !draft.movement[1].empty());
    }

    static int Submit(lua_State* lua, ActionKind kind, bool skill = false) {
        auto& session = Invocation(lua);
        const bool skillIdRequired = skill || kind == ActionKind::SkillUp;
        const bool itemIdRequired = kind == ActionKind::UseItem || kind == ActionKind::ReturnScroll;
        const bool idRequired = skillIdRequired || itemIdRequired;
        const auto slot = SlotIndex(kind);
        const bool toggle = kind == ActionKind::Jump || kind == ActionKind::Pickup;
        const bool protect = kind == ActionKind::UseItem && lua_gettop(lua) == 2;
        if (protect
            && (lua_type(lua, 2) != LUA_TSTRING || lua_rawlen(lua, 2) != 9
                || std::memcmp(lua_tostring(lua, 2), "protected", 9) != 0))
            return luaL_error(lua, "invalid item protection mode");
        if (!protect && (toggle ? lua_gettop(lua) > 1 : lua_gettop(lua) != (idRequired ? 1 : 0)))
            return luaL_error(lua, "invalid player action arguments");
        bool clear = (skill || kind == ActionKind::UseItem) && lua_isnil(lua, 1);
        if (protect && clear) return luaL_error(lua, "cannot protect a clear action");
        if (toggle && lua_gettop(lua) == 1) {
            if (!lua_isboolean(lua, 1)) return luaL_error(lua, "action toggle must be boolean");
            clear = !lua_toboolean(lua, 1);
        }
        if (clear) {
            auto& runtime = session.runtime;
            const auto* owner =
                runtime.draft.actionSet[slot]
                    ? (runtime.draft.action[slot].kind == ActionKind::Stop ? nullptr : runtime.draft.actionOwner[slot])
                    : runtime.actionOwner[slot];
            if (owner == &session) {
                runtime.draft.actionSet[slot] = true;
                runtime.draft.action[slot] = {};
                runtime.draft.actionOwner[slot] = &session;
                runtime.draft.actionProtected[slot] = false;
            }
            return Reply(lua, true);
        }
        auto& runtime = session.runtime;
        if ((runtime.draft.actionSet[slot] && runtime.draft.actionProtected[slot]
             && runtime.draft.actionOwner[slot] != &session)
            || (runtime.protectionOwner[slot] && runtime.protectionOwner[slot] != &session)
            || runtime.protectionReleasing[slot])
            return Reply(lua, false, "input_slot_protected");
        if (kind == ActionKind::Revive) {
            const auto& state = runtime.adapter.Observe();
            if (!state.ready || !state.characterKnown || !state.character.known[6])
                return Reply(lua, false, "character_unavailable");
            if (state.character.values[6] != 0) return Reply(lua, false, "already_alive");
            if (runtime.inputActive[slot] && runtime.input[slot].kind == ActionKind::Revive
                && runtime.actionOwner[slot] == &session)
                return Reply(lua, true, "already_requested");
            if (state.reviveRequestable == Fact::False) return Reply(lua, false, "revive_not_requestable");
        }
        lua_Integer id = 0;
        if (idRequired) {
            if (!lua_isinteger(lua, 1)) return luaL_error(lua, "action id must be an integer");
            id = lua_tointeger(lua, 1);
            if (id < 1 || id > 2147483647) return luaL_error(lua, "action id must be between 1 and 2147483647");
        }
        if (kind == ActionKind::ReturnScroll && session.returnScrollRequested)
            return Reply(lua, true, "already_requested");
        const auto transaction = static_cast<std::size_t>(ActionSlot::Transaction);
        const Action* existingTransaction =
            runtime.draft.actionSet[transaction]
                ? &runtime.draft.action[transaction]
                : (runtime.inputActive[transaction] ? &runtime.input[transaction] : nullptr);
        const bool sameTransaction = existingTransaction && existingTransaction->kind == kind
                                     && existingTransaction->sessionId == session.id
                                     && existingTransaction->skillId == static_cast<std::uint32_t>(id)
                                     && existingTransaction->itemId == static_cast<std::uint32_t>(id);
        if ((slot == transaction && !sameTransaction && runtime.TransactionBusy())
            || (slot != transaction && existingTransaction && existingTransaction->kind != ActionKind::Stop))
            return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(kind) || (skill && !runtime.adapter.SupportsSkill()))
            return Reply(lua, false, "unsupported");
        Action requested;
        requested.kind = kind;
        requested.skillId = skillIdRequired ? static_cast<std::uint32_t>(id) : 0;
        requested.itemId = itemIdRequired ? static_cast<std::uint32_t>(id) : 0;
        requested.sessionId = session.id;
        if (kind == ActionKind::AutoAp) {
            const auto& state = runtime.adapter.Observe();
            if (!state.ready || !state.characterKnown || state.instanceId.empty() || state.character.id == 0
                || state.sceneGeneration == 0)
                return Reply(lua, false, "auto_ap_state_unavailable");
            requested.autoApInstanceId = state.instanceId;
            requested.autoApCharacterId = state.character.id;
            requested.autoApSceneGeneration = state.sceneGeneration;
        }
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = requested;
        runtime.draft.actionOwner[slot] = &session;
        runtime.draft.actionProtected[slot] = protect;
        return Reply(lua, true);
    }

    static int Jump(lua_State* lua) { return Submit(lua, ActionKind::Jump); }

    static int Attack(lua_State* lua) { return Submit(lua, ActionKind::Attack); }

    static int Skill(lua_State* lua) { return Submit(lua, ActionKind::Attack, true); }

    static const char* WaitSlotName(WaitSlot slot) {
        switch (slot) {
        case WaitSlot::Item:
            return "item";
        case WaitSlot::MoveX:
            return "move_x";
        case WaitSlot::MoveY:
            return "move_y";
        default:
            return nullptr;
        }
    }

    bool SlotBlocked(WaitSlot dependency, const Session& session) const {
        if (dependency == WaitSlot::MoveX || dependency == WaitSlot::MoveY)
            return DirectionBlocked(dependency == WaitSlot::MoveX ? 0 : 1, session);
        if (dependency != WaitSlot::Item) return false;
        const auto slot = static_cast<std::size_t>(ActionSlot::Item);
        return protectionReleasing[slot] || (protectionOwner[slot] && protectionOwner[slot] != &session)
               || (draft.actionSet[slot] && draft.actionProtected[slot] && draft.actionOwner[slot] != &session);
    }

    static int AwaitSlot(lua_State* lua) {
        if (lua_gettop(lua) != 1 || lua_type(lua, 1) != LUA_TSTRING)
            return luaL_error(lua, "await_slot accepts item, move_x or move_y");
        std::size_t length = 0;
        const auto* name = lua_tolstring(lua, 1, &length);
        auto slot = WaitSlot::None;
        if (length == 4 && std::memcmp(name, "item", 4) == 0) slot = WaitSlot::Item;
        if (length == 6 && std::memcmp(name, "move_x", 6) == 0) slot = WaitSlot::MoveX;
        if (length == 6 && std::memcmp(name, "move_y", 6) == 0) slot = WaitSlot::MoveY;
        if (slot == WaitSlot::None) return luaL_error(lua, "await_slot accepts item, move_x or move_y");
        auto& session = Invocation(lua);
        if (session.observer) return luaL_error(lua, "await_slot is only available to action sessions");
        const bool blocked = session.runtime.SlotBlocked(slot, session);
        session.waitingSlot = blocked ? slot : WaitSlot::None;
        lua_pushboolean(lua, !blocked);
        return 1;
    }

    static int UseItem(lua_State* lua) { return Submit(lua, ActionKind::UseItem); }

    static int ReturnScroll(lua_State* lua) { return Submit(lua, ActionKind::ReturnScroll); }

    static int Pickup(lua_State* lua) { return Submit(lua, ActionKind::Pickup); }

    static int Revive(lua_State* lua) { return Submit(lua, ActionKind::Revive); }

    static int AutoAp(lua_State* lua) { return Submit(lua, ActionKind::AutoAp); }

    static int SkillUp(lua_State* lua) { return Submit(lua, ActionKind::SkillUp); }

    static int ShopTrade(lua_State* lua) {
        auto& session = Invocation(lua);
        if (lua_gettop(lua) != 1 || !lua_istable(lua, 1) || lua_getmetatable(lua, 1))
            return luaL_error(lua, "shop_trade requires one plain table");

        // Require every field for the selected operation and no others. Validate before constructing
        // the owning C++ request: argument errors can unwind the Lua stack with longjmp.
        int fields = 0;
        const auto integer = [&](const char* key, lua_Integer low, lua_Integer high) {
            lua_getfield(lua, 1, key);
            if (!lua_isinteger(lua, -1)) luaL_error(lua, "shop_trade %s must be an integer", key);
            const auto value = lua_tointeger(lua, -1);
            if (value < low || value > high) luaL_error(lua, "invalid shop_trade %s", key);
            lua_pop(lua, 1);
            ++fields;
            return value;
        };
        const auto text = [&](const char* key, bool fingerprint = false) {
            lua_getfield(lua, 1, key);
            std::size_t length = 0;
            const auto* value = lua_type(lua, -1) == LUA_TSTRING ? lua_tolstring(lua, -1, &length) : nullptr;
            if (!value || !length || length > 32 || std::strlen(value) != length
                || (fingerprint && (length != 32 || std::strspn(value, "0123456789abcdef") != 32)))
                luaL_error(lua, "invalid shop_trade %s", key);
            // Keep the strings on the Lua stack until their bytes are copied into the request.
            ++fields;
            return value;
        };
        const auto* kind = text("kind");
        const bool buying = std::strcmp(kind, "shop_buy") == 0;
        const bool dominated = std::strcmp(kind, "shop_sell_equipment") == 0;
        const bool incompatible = std::strcmp(kind, "shop_sell_incompatible") == 0;
        const bool equipment = dominated || incompatible;
        const bool ammoGroup = std::strcmp(kind, "shop_sell_ammo_group") == 0;
        if (!buying && !equipment && !ammoGroup && std::strcmp(kind, "shop_sell"))
            return luaL_error(lua, "invalid shop_trade kind");
        const auto* window = text("window_ref");
        const auto npc = integer("npc_id", 1, UINT32_MAX);
        const auto item = static_cast<std::uint32_t>(integer("item_id", 1000000, 4999999));
        const auto bag = item / 1000000;
        const bool chair = item / 10000 == 301;
        const bool rechargeable = item / 10000 == 207 || item / 10000 == 233;
        const bool allowed = equipment ? bag == 1 : bag == 2 || (!buying && (bag == 4 || chair));
        if (!allowed || rechargeable != ammoGroup) return luaL_error(lua, "unsupported shop_trade item");
        const auto count = integer("count", 1, equipment || chair ? 1 : ShopTradeRequest::CountLimit(item, !buying));
        const auto target = buying ? integer("index", 0, 4095) : integer("slot", 1, 0x7fff);
        const auto price = buying ? integer("unit_price", 1, INT32_MAX) : integer("max_proceeds", 1, UINT32_MAX);
        const auto tab = buying ? integer("buy_tab_index", 0, 1) : 0;
        const auto* subject = equipment ? text("subject_fingerprint", true) : "";
        const auto dominatorSlot = dominated ? integer("dominator_slot", -51, -1) : 0;
        const auto* dominator = dominated ? text("dominator_fingerprint", true) : "";
        lua_pushnil(lua);
        while (lua_next(lua, 1)) {
            if (--fields < 0) return luaL_error(lua, "unexpected shop_trade field");
            lua_pop(lua, 1);
        }

        auto& runtime = session.runtime;
        if (runtime.TransactionBusy()) return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(ActionKind::ShopTrade)) return Reply(lua, false, "unsupported");
        const auto slot = static_cast<std::size_t>(ActionSlot::Transaction);
        Action request;
        request.kind = ActionKind::ShopTrade;
        request.sessionId = session.id;
        request.itemId = item;
        request.shop.windowRef = window;
        request.shop.npc = static_cast<std::uint32_t>(npc);
        request.shop.target = static_cast<std::uint32_t>(target);
        request.shop.price = static_cast<std::uint32_t>(price);
        request.shop.buyTab = static_cast<std::uint32_t>(tab);
        request.shop.count = static_cast<std::uint32_t>(count);
        request.shop.selling = !buying;
        request.shop.incompatible = incompatible;
        request.shop.ammoGroup = ammoGroup;
        request.shop.subjectFingerprint = subject;
        request.shop.dominatorSlot = static_cast<std::int32_t>(dominatorSlot);
        request.shop.dominatorFingerprint = dominator;
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = std::move(request);
        runtime.draft.actionOwner[slot] = &session;
        return Reply(lua, true);
    }

    static int SetPetPotion(lua_State* lua) {
        auto& session = Invocation(lua);
        if (lua_gettop(lua) != 3 || lua_type(lua, 1) != LUA_TSTRING || lua_rawlen(lua, 1) != 2 || !lua_isinteger(lua, 2)
            || !lua_isinteger(lua, 3))
            return luaL_error(lua, "set_pet_potion accepts column, item_id and previous");
        const auto* column = lua_tostring(lua, 1);
        const auto item = lua_tointeger(lua, 2);
        const auto previous = lua_tointeger(lua, 3);
        if ((std::strcmp(column, "hp") && std::strcmp(column, "mp")) || item < 2000000 || item >= 2030000
            || previous < 0 || previous > 2147483647 || item == previous)
            return luaL_error(lua, "invalid pet potion column or item");
        auto& runtime = session.runtime;
        if (runtime.TransactionBusy()) return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(ActionKind::SetPetPotion)) return Reply(lua, false, "unsupported");
        Action request;
        request.kind = ActionKind::SetPetPotion;
        request.sessionId = session.id;
        request.itemId = static_cast<std::uint32_t>(item);
        request.potionMp = column[0] == 'm';
        request.previousPotion = static_cast<std::uint32_t>(previous);
        const auto slot = static_cast<std::size_t>(ActionSlot::Transaction);
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = std::move(request);
        runtime.draft.actionOwner[slot] = &session;
        return Reply(lua, true);
    }

    static int Equip(lua_State* lua) {
        auto& session = Invocation(lua);
        if (lua_gettop(lua) != 2) return luaL_error(lua, "equip accepts object_ref and destination_slot");
        std::size_t length = 0;
        const auto* reference = luaL_checklstring(lua, 1, &length);
        if (length == 0 || length > 512 || std::strlen(reference) != length)
            return luaL_error(lua, "equipment object_ref must be a non-empty opaque string");
        if (!lua_isinteger(lua, 2)) return luaL_error(lua, "equipment destination_slot must be an integer");
        const auto destination = lua_tointeger(lua, 2);
        if (destination > -1 || destination < -51)
            return luaL_error(lua, "equipment destination_slot must be between -51 and -1");
        auto& runtime = session.runtime;
        if (runtime.TransactionBusy()) return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(ActionKind::Equip)) return Reply(lua, false, "unsupported");
        Action requested;
        requested.kind = ActionKind::Equip;
        requested.sessionId = session.id;
        requested.equipmentReference.assign(reference, length);
        requested.equipmentDestination = static_cast<std::int32_t>(destination);
        const auto slot = static_cast<std::size_t>(ActionSlot::Transaction);
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = std::move(requested);
        runtime.draft.actionOwner[slot] = &session;
        return Reply(lua, true);
    }

    static int NpcAction(lua_State* lua, ActionKind kind) {
        auto& session = Invocation(lua);
        const bool reply = kind == ActionKind::NpcReply;
        const auto count = lua_gettop(lua);
        if (!lua_isinteger(lua, 1) || (!reply && count != 1))
            return luaL_error(lua, "expected npc_talk(id) or npc_reply(id, action [, address])");
        const auto id = lua_tointeger(lua, 1);
        auto response = NpcReply::Next;
        auto& runtime = session.runtime;
        Value* observedDialog = nullptr;
        if (reply) {
            std::size_t size = 0;
            const auto* text = lua_type(lua, 2) == LUA_TSTRING ? lua_tolstring(lua, 2, &size) : nullptr;
            if (count == 3 && size == 5 && std::memcmp(text, "close", 5) == 0) {
                response = NpcReply::Close;
                if (id <= 0 || static_cast<std::uint64_t>(id) > UINT32_MAX)
                    return luaL_error(lua, "invalid NPC template");
                const auto* address = lua_type(lua, 3) == LUA_TSTRING ? lua_tolstring(lua, 3, &size) : nullptr;
                if (!address || !size || std::strlen(address) != size)
                    return luaL_error(lua, "close expects a non-empty dialog address");
                const auto dialog = [](const auto& entry) { return entry.first == "dialog"; };
                auto& samples = runtime.lazyDomains;
                const auto sample = std::find_if(samples.begin(), samples.end(), dialog);
                if (sample == samples.end() || std::none_of(session.domains.begin(), session.domains.end(), dialog)
                    || sample->second["dialog_address"].Text() != address || sample->second["npc_id"].Number() != id)
                    return Reply(lua, false, "npc_page_mismatch");
                observedDialog = &sample->second;
            } else if (count == 2 && size == 3 && std::memcmp(text, "yes", 3) == 0)
                response = NpcReply::Yes;
            else if (count != 2 || size != 4 || std::memcmp(text, "next", 4) != 0)
                return luaL_error(lua, "npc_reply expects 'next', 'yes' or 'close', address");
        }
        if (response != NpcReply::Close && (id < 9020000 || id > 9020002)) {
            const auto rule = LudiNpcRule(id);
            if (!rule.map) return luaL_error(lua, "unsupported NPC template");
            if (response != NpcReply::Next) return luaL_error(lua, "Ludi PQ only accepts next");
            if (!runtime.observed.mapKnown || runtime.observed.mapId != rule.map)
                return Reply(lua, false, "npc_scene_mismatch");
        }
        if (runtime.TransactionBusy()) return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(kind)) return Reply(lua, false, "unsupported");
        Action requested;
        requested.kind = kind;
        requested.sessionId = session.id;
        requested.npcId = static_cast<std::uint32_t>(id);
        requested.npcReply = response;
        if (observedDialog) requested.npcClosePage = NpcClosePage(*observedDialog);
        const auto slot = static_cast<std::size_t>(ActionSlot::Transaction);
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = std::move(requested);
        runtime.draft.actionOwner[slot] = &session;
        return Reply(lua, true);
    }

    static int DropItem(lua_State* lua) {
        auto& session = Invocation(lua);
        if (lua_gettop(lua) != 2) return luaL_error(lua, "drop_item accepts drop_ref and count");
        std::size_t length = 0;
        const auto* reference = lua_type(lua, 1) == LUA_TSTRING ? lua_tolstring(lua, 1, &length) : nullptr;
        if (!reference || length == 0 || length > 512 || std::strlen(reference) != length)
            return luaL_error(lua, "drop_ref must be a non-empty opaque string of at most 512 bytes");
        if (!lua_isinteger(lua, 2)) return luaL_error(lua, "drop_item count must be an integer");
        const auto count = lua_tointeger(lua, 2);
        if (count < 1 || count > 32767) return luaL_error(lua, "drop_item count must be between 1 and 32767");
        auto& runtime = session.runtime;
        if (runtime.TransactionBusy()) return Reply(lua, false, "input_busy");
        if (!runtime.adapter.Supports(ActionKind::DropItem)) return Reply(lua, false, "unsupported");
        Action requested;
        requested.kind = ActionKind::DropItem;
        requested.sessionId = session.id;
        requested.dropReference.assign(reference, length);
        requested.dropCount = static_cast<std::uint32_t>(count);
        const auto slot = static_cast<std::size_t>(ActionSlot::Transaction);
        runtime.draft.actionSet[slot] = true;
        runtime.draft.action[slot] = std::move(requested);
        runtime.draft.actionOwner[slot] = &session;
        return Reply(lua, true);
    }

    static int Stop(lua_State* lua) {
        auto& session = Invocation(lua);
        const auto count = lua_gettop(lua);
        const bool owned = count == 1 && lua_type(lua, 1) == LUA_TSTRING && lua_rawlen(lua, 1) == 5
                           && std::memcmp(lua_tostring(lua, 1), "owned", 5) == 0;
        if (count != 0 && !owned) return luaL_error(lua, "stop accepts no arguments or 'owned'");
        auto& runtime = session.runtime;
        auto& target = runtime.draft;
        if (owned) {
            for (std::size_t i = 0; i < target.movement.size(); ++i) {
                const auto* owner = target.movementSet[i]
                                        ? (target.movement[i].empty() ? nullptr : target.movementOwner[i])
                                        : runtime.movementOwner[i];
                if (owner != &session) continue;
                target.movementSet[i] = true;
                target.movement[i].clear();
                target.movementOwner[i] = &session;
                target.movementProtected[i] = false;
            }
            for (std::size_t i = 0; i < target.action.size(); ++i) {
                const auto* owner = target.actionSet[i]
                                        ? (target.action[i].kind == ActionKind::Stop ? nullptr : target.actionOwner[i])
                                        : runtime.actionOwner[i];
                if (owner != &session) continue;
                target.actionSet[i] = true;
                target.action[i] = {};
                target.actionOwner[i] = &session;
                target.actionProtected[i] = false;
            }
            return Reply(lua, true);
        }
        target.movementSet = {{true, true}};
        target.movement = {};
        target.movementOwner = {{&session, &session}};
        target.movementProtected.fill(false);
        target.forceMovementClear = true;
        target.actionSet.fill(true);
        target.action = {};
        target.actionOwner.fill(&session);
        target.actionProtected.fill(false);
        target.forceActionClear = true;
        return Reply(lua, true);
    }

    Value Player() const {
        const auto* active = adapter.ActiveAction();
        const Action* desired = nullptr;
        const auto transaction = static_cast<std::size_t>(ActionSlot::Transaction);
        const bool pendingReceipt = current && draft.actionSet[transaction]
                                    && (draft.action[transaction].kind == ActionKind::ShopTrade
                                        || draft.action[transaction].kind == ActionKind::DropItem
                                        || draft.action[transaction].kind == ActionKind::NpcTalk
                                        || draft.action[transaction].kind == ActionKind::NpcReply);
        std::size_t desiredIndex = 0, count = 0;
        Value slots = Value::Object();
        Value keys = Value::Array();
        for (const auto& key : held) keys.Add(key);
        const char* names[] = {"attack", "jump", "item", "pickup", "transaction"};
        for (std::size_t i = 0; i < input.size(); ++i) {
            const auto* intent = current != nullptr && draft.actionSet[i]
                                     ? (draft.action[i].kind == ActionKind::Stop ? nullptr : &draft.action[i])
                                     : (inputActive[i] ? &input[i] : nullptr);
            auto entry = Value::Object(
                {{"input_action", intent ? Value(ActionName(*intent)) : Value{}},
                 {"input_skill_id", Value{}},
                 {"input_item_id", Value{}},
                 {"session_id", intent ? Value(intent->sessionId) : Value{}},
                 {"feedback_session_id", !inputError[i].empty()        ? Value(inputErrorOwner[i])
                                         : result[i].sessionId.empty() ? Value{}
                                                                       : Value(result[i].sessionId)},
                 {"reason", inputError[i].empty() ? result[i].reason : inputError[i]},
                 {"effect", inputError[i].empty()
                                ? result[i].effect
                                : (i == static_cast<std::size_t>(ActionSlot::Transaction) ? "rejected" : "unknown")},
                 {"dispatched", inputError[i].empty() ? Value(result[i].dispatched) : Value(false)}});
            if (i == static_cast<std::size_t>(ActionSlot::Item)) {
                const bool staged = current && draft.actionSet[i] && draft.actionProtected[i];
                entry["protected"] = intent && (staged || protectionOwner[i] != nullptr);
                entry["protection_releasing"] = protectionReleasing[i];
            }
            if (i == transaction && pendingReceipt) {
                // A new draft has no receipt yet, even if the previous request belonged to the same session.
                entry["feedback_session_id"] = Value{};
                entry["reason"] = "";
                entry["effect"] = "unknown";
                entry["dispatched"] = false;
            } else if (intent && intent->kind == ActionKind::ShopTrade && inputError[i].empty() && result[i].dispatched
                       && result[i].sessionId == intent->sessionId) {
                entry["shop_quote"] = result[i].shopQuote;
            }
            if (intent && intent->skillId) entry["input_skill_id"] = intent->skillId;
            if (intent && intent->itemId) entry["input_item_id"] = intent->itemId;
            slots[names[i]] = entry;
            if (intent) {
                desired = intent;
                desiredIndex = i;
                ++count;
            }
            if (inputActive[i] && i != static_cast<std::size_t>(ActionSlot::Transaction))
                keys.Add(ActionName(input[i]));
        }
        for (std::size_t axis = 0; axis < movement.size(); ++axis) {
            const bool staged = current && draft.movementSet[axis];
            const auto& direction = staged ? draft.movement[axis] : movement[axis];
            const auto* owner = staged ? draft.movementOwner[axis] : movementOwner[axis];
            const auto& protection = movementProtection[axis];
            slots[axis == 0 ? "move_x" : "move_y"] = Value::Object(
                {{"input_action", direction.empty() ? Value{} : Value(direction)},
                 {"session_id", owner && !direction.empty() ? Value(owner->id) : Value{}},
                 {"protected", !direction.empty() && ((staged && draft.movementProtected[axis]) || protection.owner)},
                 {"protection_releasing", protection.releasing}});
        }
        if (count != 1) desired = nullptr;
        const auto idle = current != nullptr ? observed.actionIdle : adapter.Observe().actionIdle;
        const bool nativeBusy = active != nullptr || idle == Fact::False;
        const Value busy = nativeBusy ? Value(true) : idle == Fact::True ? Value(false) : Value{};
        Value value = Value::Object(
            {{"moving",
              movement[0].empty() == movement[1].empty() ? Value{} : Value(movement[movement[0].empty() ? 1 : 0])},
             {"moving_x", movement[0].empty() ? Value{} : Value(movement[0])},
             {"moving_y", movement[1].empty() ? Value{} : Value(movement[1])},
             {"input_action", desired != nullptr ? Value(ActionName(*desired)) : Value{}},
             {"action", active != nullptr ? Value(ActionName(*active)) : Value{}},
             {"phase", nativeBusy           ? "running"
                       : idle == Fact::True ? "idle"
                                            : "unknown"},
             {"busy", busy},
             {"held", keys},
             {"slots", slots},
             {"reason",
              desired ? Value(inputError[desiredIndex].empty() ? result[desiredIndex].reason : inputError[desiredIndex])
              : movementError.empty() ? Value{}
                                      : Value(movementError)},
             {"effect",
              desired && inputError[desiredIndex].empty() ? Value(result[desiredIndex].effect) : Value("unknown")},
             {"dispatched",
              desired && inputError[desiredIndex].empty() ? Value(result[desiredIndex].dispatched) : Value{}}});
        if (pendingReceipt) {
            value["reason"] = "";
            value["effect"] = "unknown";
            value["dispatched"] = false;
        }
        if (desired != nullptr && desired->skillId != 0) value["input_skill_id"] = desired->skillId;
        if (desired != nullptr && desired->itemId != 0) value["input_item_id"] = desired->itemId;
        if (active != nullptr && active->skillId != 0) value["skill_id"] = active->skillId;
        if (active != nullptr && active->itemId != 0) value["item_id"] = active->itemId;
        return value;
    }

    void AddBlockedReason(Value& status) {
        if (current == nullptr) return;
        const auto dialog = Domain("dialog");
        for (const auto& field : dialog.Members())
            if (field.first == "input_blocked_reason" && field.second.Type() == Value::Kind::String
                && !field.second.Text().empty()) {
                status["blocked_reason"] = field.second;
                return;
            }
        for (const auto& field : dialog.Members())
            if (field.first == "input_blocked" && field.second.Type() == Value::Kind::Boolean
                && field.second.Boolean()) {
                status["blocked_reason"] = "input_blocked";
                return;
            }
        for (const auto& field : dialog.Members())
            if ((field.first == "dialog_open" || field.first == "script_dialog_open"
                 || field.first == "focused_talk_dialog_open" || field.first == "registered_talk_dialog_open")
                && field.second.Type() == Value::Kind::Boolean && field.second.Boolean()) {
                status["blocked_reason"] = "dialog_open";
                return;
            }
        status["blocked_reason"] = Value{};
    }

    static int PlayerStatus(lua_State* lua) {
        auto& runtime = Self(lua).runtime;
        auto status = runtime.Player();
        runtime.AddBlockedReason(status);
        PushValue(lua, status);
        Protect(lua);
        return 1;
    }

    static Value LuaResult(lua_State* lua, int index, unsigned depth, std::set<const void*>& visiting,
                           std::size_t& remaining) {
        if (remaining == 0) return Value("[truncated]");
        --remaining;
        switch (lua_type(lua, index)) {
        case LUA_TNIL:
            return {};
        case LUA_TBOOLEAN:
            return Value(lua_toboolean(lua, index) != 0);
        case LUA_TNUMBER:
            return Value(static_cast<double>(lua_tonumber(lua, index)));
        case LUA_TSTRING: {
            std::size_t length = 0;
            const auto* text = lua_tolstring(lua, index, &length);
            std::string result(text, (std::min)(length, std::size_t{4096}));
            if (length > 4096) result += "...[truncated]";
            return Value(result);
        }
        case LUA_TTABLE: {
            if (depth >= 6) return Value("[depth limit]");
            const auto* identity = lua_topointer(lua, index);
            if (!visiting.insert(identity).second) return Value("[cycle]");
            const int table = lua_absindex(lua, index);
            auto value = Value::Object();
            lua_pushnil(lua);
            while (lua_next(lua, table) != 0) {
                if (remaining == 0) {
                    lua_pop(lua, 2);
                    value["__truncated"] = true;
                    break;
                }
                std::string key;
                bool keyKnown = true;
                if (lua_type(lua, -2) == LUA_TSTRING) {
                    std::size_t length = 0;
                    const auto* text = lua_tolstring(lua, -2, &length);
                    key.assign(text, length);
                } else if (lua_type(lua, -2) == LUA_TNUMBER) {
                    key = std::to_string(lua_tonumber(lua, -2));
                } else
                    keyKnown = false;
                if (keyKnown)
                    value[key] = LuaResult(lua, -1, depth + 1, visiting, remaining);
                else
                    --remaining;
                lua_pop(lua, 1);
            }
            visiting.erase(identity);
            return value;
        }
        default:
            return Value(lua_typename(lua, lua_type(lua, index)));
        }
    }

    static Value ReturnValue(lua_State* lua, int index) {
        std::set<const void*> visiting;
        std::size_t remaining = 100;
        return LuaResult(lua, index, 0, visiting, remaining);
    }

    static int Log(lua_State* lua) {
        auto& session = Self(lua);
        luaL_checktype(lua, 1, LUA_TSTRING);
        std::size_t length = 0;
        const auto* text = lua_tolstring(lua, 1, &length);
        if (length > 4096 || session.logBytes + length > 65536)
            return luaL_error(lua, "script log limit exceeded for this tick");
        session.logs.emplace_back(text, length);
        session.logBytes += length;
        session.logTail.emplace_back(text, length);
        session.logTailBytes += length;
        while (session.logTail.size() > 20 || session.logTailBytes > 8192) {
            session.logTailBytes -= session.logTail.front().size();
            session.logTail.erase(session.logTail.begin());
        }
        return 0;
    }

    Value Domain(const std::string& name) {
        auto observation = adapter.ObserveDomain(name);
        Value value = Value::Object();
        Merge(value, observation.data);
        value["status"] = observation.status;
        if (!observation.error.empty()) value["error"] = observation.error;
        if (name == "character") {
            if (observed.characterKnown) {
                value["status"] = "ok";
                value["id"] = observed.character.id;
                value["name"] = observed.character.name;
                static const char* names[]{"level",          "job",          "strength",  "dexterity", "intelligence",
                                           "luck",           "hp",           "max_hp",    "mp",        "max_mp",
                                           "ability_points", "skill_points", "experience"};
                static const char* shortNames[]{"level",  "job", "str",    "dex", "int", "luk", "hp",
                                                "max_hp", "mp",  "max_mp", "ap",  "sp",  "exp"};
                for (std::size_t index = 0; index < observed.character.values.size(); ++index) {
                    if (!observed.character.known[index]) continue;
                    value[names[index]] = observed.character.values[index];
                    value[shortNames[index]] = observed.character.values[index];
                }
            }
            Merge(value, observed.character.MotionDocument());
            // Whole same-step physics sample: unknown record is nil, unknown
            // fields are nil, never the display x/y or the interval-mean vector.
            value["physics"] = observed.character.physics.Document();
            value["movement"] = observed.character.movement.Document();
            if (observed.characterUpdatesKnown) value["native_updates"] = observed.characterUpdates;
            observed.character.attackProfile.AddTo(value);
            SetFact(value, "magic_origin_is_caster", observed.character.magicOriginIsCaster);
            SetFact(value, "on_ground", observed.onGround);
            SetFact(value, "attacking", observed.attacking);
            SetFact(value, "action_idle", observed.actionIdle);
            SetFact(value, "drop_gate_open", observed.dropGateOpen);
        } else if (name == "world") {
            value["status"] = "ok";
            value["instance_id"] = observed.instanceId;
            value["scene_generation"] = observed.sceneGeneration;
            value["ready"] = observed.ready;
            value["in_game"] = observed.inGame;
            if (observed.mapKnown) value["map_id"] = observed.mapId;
            if (observed.positionKnown) {
                value["x"] = observed.x;
                value["y"] = observed.y;
                value["position"] = Value::Object({{"x", observed.x}, {"y", observed.y}});
            }
            if (observed.facingKnown) value["facing"] = observed.facingLeft ? "Left" : "Right";
            SetFact(value, "settled", observed.settled);
            SetFact(value, "dead", observed.dead);
            SetFact(value, "revive_requestable", observed.reviveRequestable);
        } else if (name == "scene") {
            if (observed.mapKnown) value["map_id"] = observed.mapId;
            // An explicit State sample owns both the list and its completeness.
            // With neither, leave the observation domain's pair intact.
            if (observed.monstersKnown || observed.monstersComplete != Fact::Unknown) {
                value["monsters_complete"] = FactValue(observed.monstersComplete);
                if (!observed.monstersKnown) value["monsters"] = {};
            }
            if (observed.dropsKnown || observed.dropsComplete != Fact::Unknown) {
                value["drops_complete"] = FactValue(observed.dropsComplete);
                if (!observed.dropsKnown) value["drops"] = {};
            }
            if (observed.monstersKnown) {
                value["monsters"] = Value::Array();
                for (const auto& monster : observed.monsters) {
                    auto item = monster.MotionDocument();
                    item["object_id"] = monster.objectId;
                    item["active"] = monster.active;
                    SetFact(item, "controlled", monster.controlled);
                    if (monster.templateKnown) item["template_id"] = monster.templateId;
                    if (!monster.name.empty()) item["name"] = monster.name;
                    monster.templateFacts.AddTo(item);
                    monster.AddAttackRect(item);
                    monster.AddHpFacts(item);
                    value["monsters"].Add(item);
                }
            }
            if (observed.dropsKnown) {
                value["drops"] = Value::Array();
                for (const auto& drop : observed.drops) {
                    auto item = drop.MotionDocument();
                    item["object_id"] = drop.objectId;
                    if (drop.itemKnown) item["item_id"] = drop.itemId;
                    if (drop.moneyKnown) item["money"] = drop.money;
                    SetFact(item, "landed", drop.landed);
                    value["drops"].Add(item);
                }
            }
            if (observed.playersKnown) {
                value["players"] = Value::Array();
                for (const auto& player : observed.players) {
                    auto item = player.MotionDocument();
                    item["reference"] = player.reference;
                    if (player.characterIdKnown) item["character_id"] = player.characterId;
                    if (!player.name.empty()) item["name"] = player.name;
                    if (player.levelKnown) item["level"] = player.level;
                    if (player.facingKnown) item["facing"] = player.facingLeft ? "Left" : "Right";
                    value["players"].Add(item);
                }
                SetFact(value, "players_complete", observed.playersComplete);
            }
            // Native NPC rows also carry interaction references and backend facts.
            // Both adapters serialize their typed movable objects here; preserve
            // those complete rows, using the snapshot only as a native-domain fallback.
            if (observed.npcsKnown && value["npcs"].Type() != Value::Kind::Array) {
                value["npcs"] = Value::Array();
                for (const auto& npc : observed.npcs) {
                    auto item = npc.MotionDocument();
                    item["object_id"] = npc.objectId;
                    item["template_id"] = npc.templateId;
                    if (!npc.name.empty()) item["name"] = npc.name;
                    value["npcs"].Add(item);
                }
            }
            if (observed.projectilesKnown) {
                value["projectiles"] = Value::Array();
                for (const auto& projectile : observed.projectiles)
                    value["projectiles"].Add(projectile.MotionDocument());
                SetFact(value, "projectiles_complete", observed.projectilesComplete);
            }
            if (observed.monstersKnown || observed.playersKnown || observed.dropsKnown || observed.npcsKnown
                || observed.projectilesKnown)
                value["status"] = "ok";
        }
        return value;
    }

    static int GameIndex(lua_State* lua) {
        auto& session = Self(lua);
        lua_pushvalue(lua, 2);
        lua_rawget(lua, lua_upvalueindex(1));
        if (!lua_isnil(lua, -1)) return 1;
        lua_pop(lua, 1);
        if (lua_type(lua, 2) != LUA_TSTRING) {
            lua_pushnil(lua);
            return 1;
        }
        const auto* key = lua_tostring(lua, 2);
        static const char* domains[]{"character",   "world",         "scene",          "inventory",    "quests",
                                     "chat",        "dialog",        "shop",           "ui",           "hotkeys",
                                     "interaction", "notifications", "remote_attacks", "local_attacks"};
        const bool observerRewards = session.observer && std::strcmp(key, "combat_rewards") == 0;
        if (!observerRewards && std::none_of(std::begin(domains), std::end(domains), [key](const char* name) {
                return std::string(name) == key;
            })) {
            lua_pushnil(lua);
            return 1;
        }
        for (const auto& cached : session.domains)
            if (cached.first == key) {
                lua_rawgeti(lua, LUA_REGISTRYINDEX, cached.second);
                return 1;
            }
        const auto& values = session.runtime.core;
        const auto cached =
            std::find_if(values.begin(), values.end(), [key](const auto& entry) { return entry.first == key; });
        if (cached != values.end())
            PushValue(lua, cached->second);
        else {
            auto& lazy = session.runtime.lazyDomains;
            auto sample =
                std::find_if(lazy.begin(), lazy.end(), [key](const auto& entry) { return entry.first == key; });
            if (sample == lazy.end()) {
                lazy.emplace_back(key, session.runtime.Domain(key));
                sample = lazy.end() - 1;
            }
            PushValue(lua, sample->second);
        }
        Protect(lua);
        lua_pushvalue(lua, -1);
        session.domains.emplace_back(key, luaL_ref(lua, LUA_REGISTRYINDEX));
        return 1;
    }

    void Open(Session& session) {
        auto* lua = session.lua;
        *static_cast<Session**>(lua_getextraspace(lua)) = &session;
        // Standard libraries are provided as-is; the runtime owns scheduling, budgets
        // and native I/O only, with no capability trimming for its own scripts.
        luaL_openlibs(lua);
        static const luaL_Reg player[]{{"move", Move},
                                       {"jump", Jump},
                                       {"attack", Attack},
                                       {"skill", Skill},
                                       {"use_item", UseItem},
                                       {"return_scroll", ReturnScroll},
                                       {"pickup", Pickup},
                                       {"revive", Revive},
                                       {"auto_ap", AutoAp},
                                       {"skill_up", SkillUp},
                                       {"equip", Equip},
                                       {"drop_item", DropItem},
                                       {"npc_talk", [](lua_State* l) { return NpcAction(l, ActionKind::NpcTalk); }},
                                       {"npc_reply", [](lua_State* l) { return NpcAction(l, ActionKind::NpcReply); }},
                                       {"stop", Stop},
                                       {"status", PlayerStatus},
                                       {"set_pet_potion", SetPetPotion},
                                       {"shop_trade", ShopTrade},
                                       {nullptr, nullptr}};
        lua_newtable(lua); // backing of game proxy
        if (!session.observer) {
            luaL_newlib(lua, player);
            Protect(lua);
            lua_setfield(lua, -2, "player");
            lua_pushcfunction(lua, RecordHeatSample);
            lua_setfield(lua, -2, "heat_sample");
            lua_pushcfunction(lua, AttackTerrain);
            lua_setfield(lua, -2, "attack_terrain");
        }
        lua_pushcfunction(lua, Log);
        lua_setfield(lua, -2, "log");
        lua_newtable(lua);
        lua_newtable(lua);
        lua_pushvalue(lua, -3);
        lua_pushcclosure(lua, GameIndex, 1);
        lua_setfield(lua, -2, "__index");
        lua_pushcfunction(lua, ReadOnly);
        lua_setfield(lua, -2, "__newindex");
        lua_pushboolean(lua, 0);
        lua_setfield(lua, -2, "__metatable");
        lua_setmetatable(lua, -2);
        lua_remove(lua, -2);
        lua_pushvalue(lua, -1);
        session.game = luaL_ref(lua, LUA_REGISTRYINDEX);
        lua_setglobal(lua, "game");
        if (!session.config.budgetInstructions) lua_sethook(lua, Budget, LUA_MASKCOUNT, 1000);
    }

    bool SameScene() {
        return scene.Type() == Value::Kind::Object && scene["instance_id"].Text() == observed.instanceId
               && scene["scene_generation"].Number() == observed.sceneGeneration
               && (scene["character_id"].Type() == Value::Kind::Number) == observed.characterKnown
               && (!observed.characterKnown || scene["character_id"].Number() == observed.character.id)
               && (scene["map_id"].Type() == Value::Kind::Number) == observed.mapKnown
               && (!observed.mapKnown || scene["map_id"].Number() == observed.mapId);
    }

    void InstallScene(Session& session) {
        if (session.lua == nullptr || session.context == LUA_NOREF) return;
        auto* lua = session.lua;
        lua_rawgeti(lua, LUA_REGISTRYINDEX, session.context);
        PushValue(lua, scene);
        Protect(lua);
        lua_setfield(lua, -2, "scene");
        lua_pop(lua, 1);
    }

    void RefreshScene(bool readTerrain) {
        if (!readTerrain) heatHint.owner = nullptr;
        Value terrain = Value::Object({{"status", "unavailable"}, {"error", "scene_transition"}});
        scenePending = !readTerrain;
        if (readTerrain) {
            if (observed.ready && observed.mapKnown && observed.characterKnown) {
                auto observation = adapter.ObserveDomain("terrain");
                // Geometry is validated at the resource boundary. Here only its
                // map identity may authorize attaching it to this native scene.
                if (observation.status == "ok") {
                    const auto& map = observation.data["map_id"];
                    if (map.Type() == Value::Kind::Number && map.Number() == observed.mapId) {
                        terrain = Value::Object({{"status", "available"}});
                        for (const auto& entry : observation.data.Members())
                            if (entry.first != "map_id") terrain[entry.first] = entry.second;
                    } else
                        terrain = Value::Object({{"status", "unavailable"}, {"error", "terrain_map_mismatch"}});
                } else {
                    terrain = Value::Object({{"status", observation.status}});
                    for (const auto& entry : observation.data.Members())
                        if (entry.first == "source" || entry.first == "message" || entry.first == "details"
                            || entry.first == "error")
                            terrain[entry.first] = entry.second;
                    if (!observation.error.empty()) terrain["error"] = observation.error;
                }
            } else
                terrain["error"] = "scene_identity_unavailable";
        }
        scene = Value::Object({{"instance_id", observed.instanceId},
                               {"scene_generation", observed.sceneGeneration},
                               {"terrain", std::move(terrain)}});
        if (observed.characterKnown) scene["character_id"] = observed.character.id;
        if (observed.mapKnown) scene["map_id"] = observed.mapId;
        // Replace whole read-only snapshots, never relabel old geometry. Even a
        // non-due session loses its old available scene as soon as it changes.
        for (auto& session : sessions) InstallScene(*session);
    }

    // Outside lua_pcall the host must not invoke __index (or its budget hook).
    static void RawField(lua_State* lua, int index, const char* key) {
        const int table = lua_absindex(lua, index);
        lua_pushstring(lua, key);
        lua_rawget(lua, table);
    }

    bool Context(Session& session, std::string& error) {
        auto* lua = session.lua;
        // The chunk result is the only wrapper protocol. Global main gets a new
        // empty context; user globals cannot smuggle stale CLI identity into it.
        if (lua_istable(lua, -1)) {
            RawField(lua, -1, "main");
            if (!lua_isfunction(lua, -1)) {
                error = "tick chunk must return a main function";
                return false;
            }
            session.main = luaL_ref(lua, LUA_REGISTRYINDEX);
            RawField(lua, -1, "context");
            if (!lua_istable(lua, -1)) {
                error = "tick chunk must return a context table";
                return false;
            }
        } else {
            lua_pushglobaltable(lua);
            RawField(lua, -1, "main");
            lua_remove(lua, -2);
            if (!lua_isfunction(lua, -1)) {
                error = "tick script must define main(context)";
                return false;
            }
            session.main = luaL_ref(lua, LUA_REGISTRYINDEX);
            lua_newtable(lua);
        }
        const int context = lua_absindex(lua, -1);
        if (lua_getmetatable(lua, context)) {
            error = "tick context must be a plain table";
            return false;
        }
        RawField(lua, context, "scene");
        if (!lua_isnil(lua, -1)) {
            if (!lua_istable(lua, -1)) {
                error = "context.scene must be a table";
                return false;
            }
            const int scene = lua_absindex(lua, -1);
            RawField(lua, scene, "instance_id");
            if (!lua_isnil(lua, -1)
                && (lua_type(lua, -1) != LUA_TSTRING || observed.instanceId.size() != lua_rawlen(lua, -1)
                    || observed.instanceId != lua_tostring(lua, -1))) {
                error = "strategy_context_changed: instance_id";
                return false;
            }
            lua_pop(lua, 1);
            const std::pair<const char*, std::pair<bool, std::uint64_t>> anchors[]{
                {"character_id", {observed.characterKnown, observed.character.id}},
                {"map_id", {observed.mapKnown, observed.mapId}},
                {"scene_generation", {true, observed.sceneGeneration}}};
            for (const auto& anchor : anchors) {
                RawField(lua, scene, anchor.first);
                if (!lua_isnil(lua, -1)
                    && (!anchor.second.first || !lua_isinteger(lua, -1) || lua_tointeger(lua, -1) < 0
                        || static_cast<std::uint64_t>(lua_tointeger(lua, -1)) != anchor.second.second)) {
                    error = std::string("strategy_context_changed: ") + anchor.first;
                    return false;
                }
                lua_pop(lua, 1);
            }
        }
        lua_pop(lua, 1);
        lua_newtable(lua);
        lua_setfield(lua, context, "state");
        lua_rawgeti(lua, LUA_REGISTRYINDEX, session.game);
        lua_setfield(lua, context, "game");
        lua_newtable(lua);
        lua_pushcfunction(lua, PublishSharedFact);
        lua_setfield(lua, -2, "publish");
        lua_pushcfunction(lua, ReadSharedFact);
        lua_setfield(lua, -2, "read");
        Protect(lua);
        lua_setfield(lua, context, "shared");
        lua_newtable(lua);
        lua_pushcfunction(lua, PublishEvent);
        lua_setfield(lua, -2, "publish");
        lua_pushcfunction(lua, PollEvents);
        lua_setfield(lua, -2, "poll");
        Protect(lua);
        lua_setfield(lua, context, "events");
        if (!session.observer && !session.plugin) {
            static const luaL_Reg chat[]{{"poll", PollChat},   {"sent", SentChat},   {"info", ChatInfo},
                                         {"whisper", Whisper}, {"party", PartyChat}, {"change_channel", ChangeChannel},
                                         {nullptr, nullptr}};
            luaL_newlib(lua, chat);
            Protect(lua);
        } else
            lua_pushnil(lua);
        lua_setfield(lua, context, "chat");
        lua_newtable(lua);
        lua_pushcfunction(lua, StartPluginSession);
        lua_setfield(lua, -2, "start");
        lua_pushcfunction(lua, StopPluginSession);
        lua_setfield(lua, -2, "stop");
        Protect(lua);
        lua_setfield(lua, context, "plugins");
        PushValue(lua, session.previousObservation);
        if (lua_istable(lua, -1)) Protect(lua);
        lua_setfield(lua, context, "previous_observation");
        // Keep runtime-owned slots behind a context proxy. Script state and
        // caller-supplied payload remain writable across ticks.
        lua_newtable(lua);
        lua_newtable(lua);
        lua_pushvalue(lua, context);
        lua_setfield(lua, -2, "__index");
        lua_pushvalue(lua, context);
        lua_pushcclosure(
            lua,
            [](lua_State* state) -> int {
                if (lua_type(state, 2) == LUA_TSTRING) {
                    const std::string key = lua_tostring(state, 2);
                    if (key == "game" || key == "tick" || key == "scene" || key == "shared" || key == "events"
                        || key == "chat" || key == "plugins" || key == "previous_observation")
                        return luaL_error(state, "runtime context slot is read-only");
                }
                lua_pushvalue(state, 2);
                lua_pushvalue(state, 3);
                lua_rawset(state, lua_upvalueindex(1));
                return 0;
            },
            1);
        lua_setfield(lua, -2, "__newindex");
        lua_pushboolean(lua, 0);
        lua_setfield(lua, -2, "__metatable");
        lua_setmetatable(lua, -2);
        session.publicContext = luaL_ref(lua, LUA_REGISTRYINDEX);
        lua_pushvalue(lua, context);
        session.context = luaL_ref(lua, LUA_REGISTRYINDEX);
        // Caller anchors above are checked before native scene replacement.
        // Initial terrain is sampled only on a stable, due host frame.
        if (SameScene())
            InstallScene(session);
        else
            RefreshScene(false);
        lua_settop(lua, 0);
        return true;
    }

    void ClearDomains(Session& session) {
        for (const auto& entry : session.domains) luaL_unref(session.lua, LUA_REGISTRYINDEX, entry.second);
        session.domains.clear();
    }

    void RefreshCore() {
        core.clear();
        lazyDomains.clear();
        for (const char* name : {"character", "world", "scene"}) core.emplace_back(name, Domain(name));
    }

    std::vector<std::string> WantedKeys() const {
        std::vector<std::string> wanted;
        for (const auto& axis : movement)
            if (!axis.empty()) wanted.push_back(axis);
        return wanted;
    }

    void SetMovement(std::size_t axis, const std::string& direction, Session* owner, bool protect = false) {
        auto& protection = movementProtection[axis];
        if (protection.owner && (direction.empty() || owner != protection.owner)) {
            protection.owner = nullptr;
            protection.releasing = true;
        }
        if (protect && !protection.owner) {
            protection.owner = owner;
            protection.deadline = now() + std::chrono::seconds(1);
        }
        if (movementOwner[axis] && movement[axis] != direction) movementOwner[axis]->directionFence = true;
        movement[axis] = direction;
        movementOwner[axis] = direction.empty() ? nullptr : owner;
    }

    void SyncHeld() {
        const auto wanted = WantedKeys();
        if (wanted == held) return;
        std::string error;
        if (adapter.SetHeldKeys(wanted, error)) {
            held = wanted;
            movementError.clear();
        } else {
            movementError = error.empty() ? "native_input_rejected" : error;
            // A native rejection is an action-level fact, not a Lua error.
        }
    }

    void SetInput(std::size_t index, const Action& requested, Session* owner, bool protect = false) {
        const auto slot = static_cast<ActionSlot>(index);
        auto* previousOwner = actionOwner[index];
        const bool active = requested.kind != ActionKind::Stop;
        if (protect && !protectionOwner[index]) {
            protectionOwner[index] = owner;
            protectionDeadline[index] = now() + std::chrono::seconds(1);
        }
        if (inputActive[index] == active && SameAction(input[index], requested) && previousOwner == owner) return;
        if (protectionOwner[index] && (!active || owner != protectionOwner[index])) {
            protectionOwner[index] = nullptr;
            protectionReleasing[index] = true;
        }
        std::string error;
        if (adapter.SetActionIntent(slot, requested, error)) {
            if (owner != nullptr && requested.kind == ActionKind::ReturnScroll) owner->returnScrollRequested = true;
            input[index] = requested;
            inputActive[index] = requested.kind != ActionKind::Stop;
            actionOwner[index] = inputActive[index] ? owner : nullptr;
            inputError[index].clear();
            inputErrorOwner[index].clear();
        } else {
            adapter.ReleaseAction(slot);
            if (auto* protectedOwner = protectionOwner[index]) {
                protectionOwner[index] = nullptr;
                protectionReleasing[index] = true;
                protectedOwner->actionFence[index] = !adapter.ActionIntentSettled(slot);
            }
            input[index] = {};
            inputActive[index] = false;
            actionOwner[index] = nullptr;
            inputError[index] = error.empty() ? "native_input_rejected" : error;
            inputErrorOwner[index] = requested.sessionId;
        }
        if (previousOwner != nullptr) previousOwner->actionFence[index] = !adapter.ActionIntentSettled(slot);
        result[index] = adapter.Result(slot);
    }

    void Poll() {
        for (std::size_t i = 0; i < result.size(); ++i) {
            const auto slot = static_cast<ActionSlot>(i);
            result[i] = adapter.Result(slot);
            if (inputActive[i] && input[i].kind == ActionKind::Revive && result[i].effect == "rejected") {
                adapter.ReleaseAction(slot);
                if (actionOwner[i] != nullptr) actionOwner[i]->actionFence[i] = !adapter.ActionIntentSettled(slot);
                input[i] = {};
                actionOwner[i] = nullptr;
                inputActive[i] = false;
            }
            if (protectionOwner[i] && now() >= protectionDeadline[i]) SetInput(i, {}, nullptr);
            if (adapter.ActionIntentSettled(slot)) {
                protectionReleasing[i] = false;
                for (auto& session : sessions) session->actionFence[i] = false;
            }
        }
        bool expiredMovement = false;
        for (std::size_t axis = 0; axis < movementProtection.size(); ++axis) {
            if (!movementProtection[axis].owner || now() < movementProtection[axis].deadline) continue;
            SetMovement(axis, {}, nullptr);
            expiredMovement = true;
        }
        if (expiredMovement) SyncHeld();
        if (adapter.HeldKeysSettled() && held == WantedKeys()) {
            for (auto& protection : movementProtection) protection.releasing = false;
            for (auto& session : sessions) session->directionFence = false;
        }
        for (auto& session : sessions) {
            if (session->finalStatus.empty()) continue;
            if (std::find(actionOwner.begin(), actionOwner.end(), session.get()) != actionOwner.end()
                || movementOwner[0] == session.get() || movementOwner[1] == session.get() || session->directionFence
                || std::any_of(session->actionFence.begin(), session->actionFence.end(),
                               [](bool value) { return value; }))
                continue;
            session->status = session->finalStatus;
            session->finalStatus.clear();
            session->Close();
        }
    }

    void Commit() {
        for (std::size_t i = 0; i < movement.size(); ++i) {
            if (!draft.movementSet[i]) continue;
            if (draft.movement[i].empty() && !draft.forceMovementClear && movementOwner[i] != draft.movementOwner[i])
                continue;
            SetMovement(i, draft.movement[i], draft.movementOwner[i], draft.movementProtected[i]);
        }
        for (std::size_t i = 0; i < input.size(); ++i) {
            if (!draft.actionSet[i]) continue;
            if (draft.action[i].kind == ActionKind::Stop && !draft.forceActionClear
                && actionOwner[i] != draft.actionOwner[i])
                continue;
            SetInput(i, draft.action[i], draft.actionOwner[i], draft.actionProtected[i]);
        }
        SyncHeld();
        draft = {};
    }

    void Finish(Session& session, const std::string& status, const std::string& reason) {
        if (session.status != "running" || !session.finalStatus.empty()) return;
        session.reason = reason;
        sharedFacts.erase(std::remove_if(sharedFacts.begin(), sharedFacts.end(),
                                         [&](const SharedFact& fact) { return fact.owner == &session; }),
                          sharedFacts.end());
        if (session.observer) {
            session.status = status;
            session.Close();
            return;
        }
        if (heatHint.owner == &session) heatHint.owner = nullptr;
        session.finalStatus = status;
        ReleaseChat(session, status == "completed" && reason == "script_returned");
        for (std::size_t i = 0; i < movement.size(); ++i)
            if (movementOwner[i] == &session) SetMovement(i, {}, nullptr);
        for (std::size_t i = 0; i < input.size(); ++i)
            if (actionOwner[i] == &session) SetInput(i, {}, nullptr);
        SyncHeld();
        Poll();
    }

    bool OwnsInput(const Session& session) const {
        return std::find(actionOwner.begin(), actionOwner.end(), &session) != actionOwner.end()
               || movementOwner[0] == &session || movementOwner[1] == &session || session.directionFence
               || std::any_of(session.actionFence.begin(), session.actionFence.end(), [](bool value) { return value; });
    }

    Value StatusValue(const Session& session) const {
        const bool owned = OwnsInput(session);
        auto logTail = Value::Array();
        for (const auto& line : session.logTail) logTail.Add(line);
        const auto budgetMs = session.config.budgetInstructions ? Value{} : Value(session.config.budgetMs);
        auto status =
            Value::Object({{"id", session.id},
                           {"status", session.status},
                           {"reason", session.reason.empty() ? Value{} : Value(session.reason)},
                           {"error", session.error.empty() ? Value{} : Value(session.error)},
                           {"return_value", session.returnValue},
                           {"return_reason", session.returnReason},
                           {"log_tail", std::move(logTail)},
                           {"mode", "tick"},
                           {"resumes", session.index},
                           {"budget_yields", session.overruns},
                           {"last_resume_us", session.lastUs},
                           {"max_resume_us", session.maxUs},
                           {"control_released", !owned},
                           {"waiting_slot", session.Active() && session.waitingSlot != WaitSlot::None
                                                ? Value(WaitSlotName(session.waitingSlot))
                                                : Value{}},
                           {"events", Value::Object({{"cursor", session.eventCursor},
                                                     {"poll_calls", session.eventPollCalls},
                                                     {"over_budget", session.eventOverBudget},
                                                     {"received", session.eventReceived},
                                                     {"published", session.eventPublished}})},
                           {"tick", Value::Object({{"index", session.index},
                                                   {"gear", static_cast<int>(session.config.gear)},
                                                   {"time", session.time},
                                                   {"delta", session.delta},
                                                   {"scene_generation", session.generation},
                                                   {"overrun", session.previousOverrun},
                                                   {"overruns", session.overruns},
                                                   {"budget_ms", budgetMs},
                                                   {"overrun_policy", session.config.skipOverrun ? "skip" : "abort"},
                                                   {"abort_commit", session.config.abortCommit},
                                                   {"profile", ProfileValue()},
                                                   {"session_profile", SessionProfileValue(session)}})},
                           {"player", session.observer ? Value{} : Player()}});
        if (session.config.budgetInstructions)
            status["tick"]["budget_instructions"] = session.config.budgetInstructions;
        if (session.PackageMode()) {
            // Only directory sessions expose package origin; single-file loading
            // keeps its existing status shape.
            auto modules = Value::Array();
            for (const auto& module : session.modules)
                modules.Add(Value::Object({{"name", module.first}, {"file", module.second}}));
            status["module_root"] = Value(session.packageRoot);
            status["modules"] = std::move(modules);
        }
        return status;
    }
};

TickRuntime::TickRuntime(TickAdapter& adapter, Now now) : impl(new Impl(adapter, std::move(now))) {}

TickRuntime::~TickRuntime() {
    CancelAll("runtime_closed");
}

bool TickRuntime::Start(const std::string& scriptId, const std::string& source, std::uint32_t limitMs,
                        std::string& error) {
    return StartPackage(scriptId, source, limitMs, std::string(), error);
}

bool TickRuntime::StartPackage(const std::string& scriptId, const std::string& source, std::uint32_t limitMs,
                               const std::string& packageRoot, std::string& error) {
    return StartSession(scriptId, source, limitMs, packageRoot, false, error);
}

bool TickRuntime::StartObserverPackage(const std::string& id, const std::string& source, const std::string& packageRoot,
                                       std::string& error) {
    return StartSession(id, source, 0, packageRoot, true, error);
}

bool TickRuntime::StartSession(const std::string& scriptId, const std::string& source, std::uint32_t limitMs,
                               const std::string& packageRoot, bool observer, std::string& error, bool allowBusy,
                               bool plugin) {
    auto& runtime = *impl;
    error.clear();
    if (runtime.updating && !allowBusy) {
        error = "tick_runtime_busy";
        return false;
    }
    std::unique_ptr<Impl::UpdateScope> scope;
    if (!allowBusy) scope = std::make_unique<Impl::UpdateScope>(runtime);
    if (scriptId.empty()) {
        error = "script_id_required";
        return false;
    }
    if (observer && scriptId.size() == 32
        && scriptId.find_first_not_of("0123456789abcdefABCDEF") == std::string::npos) {
        error = "observer_id_uses_public_namespace";
        return false;
    }
    const auto existing = std::find_if(runtime.sessions.begin(), runtime.sessions.end(),
                                       [&](const auto& session) { return session->id == scriptId; });
    if (existing != runtime.sessions.end()) {
        if (!observer || !(*existing)->observer || (*existing)->status == "running") {
            error = "script_session_exists";
            return false;
        }
    }
    const auto oldIndex = existing == runtime.sessions.end()
                              ? runtime.sessions.size()
                              : static_cast<std::size_t>(existing - runtime.sessions.begin());
    auto created = std::make_unique<Impl::Session>(runtime, observer);
    auto& session = *created;
    session.id = scriptId;
    session.plugin = plugin;
    // Admission starts after the currently committed events: a new session
    // never replays history from before it joined the runtime.
    session.eventCursor = runtime.nextEventSeq > 0 ? runtime.nextEventSeq - 1 : 0;
    session.packageRoot = packageRoot;
    runtime.sessions.push_back(std::move(created));
    auto reject = [&](const std::string& reason) {
        session.reason = reason;
        session.error = error;
        session.Close();
        if (oldIndex + 1 < runtime.sessions.size()) runtime.sessions.pop_back();
        return false;
    };
    if (!ParseTickConfig(source, session.config, error)) return reject("script_load_error");
    runtime.observed = runtime.adapter.Observe();
    if (!runtime.observed.ready || !runtime.observed.inGame) {
        error = "not_in_game";
        return reject("not_in_game");
    }
    if (!runtime.sampled) {
        runtime.lastGeneration = runtime.observed.sceneGeneration;
        runtime.sampled = true;
    }
    session.instanceId = runtime.observed.instanceId;
    session.actorId = runtime.observed.character.id;
    session.actorKnown = runtime.observed.characterKnown;
    if (oldIndex + 1 < runtime.sessions.size()) {
        const auto& old = *runtime.sessions[oldIndex];
        if (!session.instanceId.empty() && session.actorKnown && session.actorId != 0
            && old.instanceId == session.instanceId && old.actorKnown && old.actorId == session.actorId)
            session.lastObservation = session.previousObservation = old.lastObservation;
    }
    session.generation = runtime.observed.sceneGeneration;
    session.limited = limitMs != 0;
    if (session.limited) session.deadline = runtime.now() + std::chrono::milliseconds(limitMs);
    if (session.config.gear != TickGear::Native) {
        static const int rates[]{10, 20, 30};
        session.period = std::chrono::duration_cast<Clock::duration>(
            std::chrono::duration<double>(1.0 / rates[static_cast<int>(session.config.gear) - 1]));
    }
    session.lua = luaL_newstate();
    if (session.lua == nullptr) {
        error = "lua_state_unavailable";
        return reject("lua_state_unavailable");
    }
    runtime.Open(session);
    if (session.PackageMode()) runtime.OpenPackage(session);
    runtime.RefreshCore();
    // The handler stays below the entry chunk: lua_pcall always calls the
    // function on top, and package errors keep their traceback.
    const int msgh = runtime.PushErrorHandler(session);
    const char* chunk = session.PackageMode() ? "@main.lua" : scriptId.c_str();
    if (luaL_loadbufferx(session.lua, source.data(), source.size(), chunk, "t") != LUA_OK) {
        const auto* message = lua_tostring(session.lua, -1);
        error = message != nullptr ? message : "Lua load failed";
        return reject("script_load_error");
    }
    Impl::BeginCall(session);
    const int loaded = lua_pcall(session.lua, 0, 1, msgh);
    if (msgh != 0) lua_remove(session.lua, msgh);
    const auto finished = Clock::now();
    session.initializationUs = std::chrono::duration<double, std::micro>(finished - session.started).count();
    if (session.overran || Impl::WallBudgetExceeded(session, finished)) {
        error = "tick execution budget exceeded during initialization";
        return reject("tick_overrun");
    }
    if (loaded != LUA_OK) {
        const auto* message = lua_tostring(session.lua, -1);
        error = message != nullptr ? message : "Lua initialization failed";
        return reject("script_error");
    }
    if (!runtime.Context(session, error)) return reject("script_load_error");
    if (!session.logs.empty() && !runtime.adapter.Logs(session.id, session.logs)) {
        error = "script_log_write_failed";
        return reject("script_log_write_failed");
    }
    session.logs.clear();
    session.logBytes = 0;
    session.status = "running";
    if (oldIndex + 1 < runtime.sessions.size()) runtime.sessions.erase(runtime.sessions.begin() + oldIndex);
    return true;
}

void TickRuntime::Tick(bool sceneChanged) {
    auto& runtime = *impl;
    ScopedTiming tickTiming(runtime.tickTiming);
    ++runtime.hostTickCalls;
    if (runtime.updating) {
        ++runtime.reentrantTickCalls;
        return;
    }
    const bool running = Running();
    if (!running && !runtime.chatHandoff) return;
    Impl::UpdateScope scope(runtime);
    {
        ScopedTiming observeTiming(runtime.observeTiming);
        const auto& state = runtime.adapter.Observe();
        // While zoning even inGame can be false. Only a confirmed logout or identity change ends reception.
        const auto* from = runtime.chatHandoff;
        if (from
            && (state.LeftGame() || (!state.instanceId.empty() && state.instanceId != from->instanceId)
                || (state.characterKnown && state.character.id != 0 && state.character.id != from->actorId)))
            runtime.DropChatHandoff();
        if (!running) return;
        runtime.observed = state;
    }
    ++runtime.activeFrames;
    runtime.pluginStartsThisTick = 0;
    runtime.PruneEvents(runtime.now());
    const bool transition = sceneChanged || !runtime.observed.ready
                            || (runtime.sampled && runtime.lastGeneration != runtime.observed.sceneGeneration);
    runtime.sampled = true;
    runtime.lastGeneration = runtime.observed.sceneGeneration;
    const bool controlling = Controlling();
    if (controlling) runtime.Poll();
    const bool alive = runtime.observed.ready && runtime.observed.characterKnown && runtime.observed.character.known[6]
                       && runtime.observed.character.values[6] > 0;
    const auto transaction = static_cast<std::size_t>(ActionSlot::Transaction);
    if (alive && runtime.inputActive[transaction] && runtime.input[transaction].kind == ActionKind::Revive)
        runtime.SetInput(transaction, {}, nullptr);
    const auto now = runtime.now();
    if (!runtime.sharedFacts.empty()) runtime.PruneSharedFacts(now, transition);
    // A scene-transition frame still handles cancellation, deadlines and native
    // completion; only Lua invocation is deferred until the next stable frame.
    for (auto& session : runtime.sessions) {
        if (session->status != "running") continue;
        if (runtime.observed.instanceId != session->instanceId)
            runtime.Finish(*session, "cancelled", "instance_changed");
        else if (session->actorKnown && runtime.observed.characterKnown
                 && runtime.observed.character.id != session->actorId)
            runtime.Finish(*session, "cancelled", "character_changed");
        // Loading pauses action scripts without closing their inbox. The host manages observer logout.
        else if (runtime.observed.LeftGame() && !session->observer)
            runtime.Finish(*session, "cancelled", "left_game");
        else if (session->limited && now >= session->deadline)
            runtime.Finish(*session, "cancelled", "time_limit");
    }
    if (transition) {
        // Never replay an old scene's intent after the host has independently
        // released its input. A stable subsequent main call must choose again.
        if (controlling) {
            for (std::size_t i = 0; i < runtime.movement.size(); ++i) runtime.SetMovement(i, {}, nullptr);
            for (std::size_t i = 0; i < runtime.input.size(); ++i) runtime.SetInput(i, {}, nullptr);
            std::string error;
            if (runtime.adapter.SetHeldKeys({}, error))
                runtime.held.clear();
            else
                runtime.movementError = error;
        }
        runtime.RefreshScene(false);
    }
    runtime.draft = {};

    struct Ending {
        Impl::Session* session;
        std::string status, reason;
    };

    if (runtime.heatHint.owner && (now >= runtime.heatHint.expires || !runtime.observed.inGame || !runtime.SameScene()))
        runtime.heatHint.owner = nullptr;
    std::vector<Ending> endings;
    if (!transition && runtime.observed.inGame) {
        for (auto& session : runtime.sessions)
            if (session->waitingSlot != Impl::WaitSlot::None && !runtime.SlotBlocked(session->waitingSlot, *session))
                session->waitingSlot = Impl::WaitSlot::None;
        const bool hasDue = std::any_of(runtime.sessions.begin(), runtime.sessions.end(),
                                        [now](const auto& session) { return session->Due(now); });
        if (hasDue) {
            ScopedTiming refreshCoreTiming(runtime.refreshCoreTiming);
            if (runtime.scenePending || !runtime.SameScene()) runtime.RefreshScene(true);
            runtime.RefreshCore();
        }
        const auto runSession = [&](Impl::Session& session, const Impl::HeatSample* frameTarget, bool cadenceDue) {
            runtime.ClearDomains(session);
            const auto callAt = runtime.now();
            const auto* hint = frameTarget;
            if (session.observer && hint == nullptr && runtime.heatHint.owner && callAt < runtime.heatHint.expires)
                hint = &runtime.heatHint.sample;
            if (!session.invoked) session.nextDue = callAt;
            session.delta = session.invoked ? std::chrono::duration<double>(callAt - session.previous).count() : 0;
            session.previous = callAt;
            session.invoked = true;
            session.time = std::chrono::duration<double>(callAt.time_since_epoch()).count();
            session.generation = runtime.observed.sceneGeneration;
            ++session.index;
            session.trajectoryReads = 0;
            auto* lua = session.lua;
            lua_rawgeti(lua, LUA_REGISTRYINDEX, session.context);
            const int backing = lua_absindex(lua, -1);
            PushValue(lua, Value::Object({{"script_id", session.id},
                                          {"index", session.index},
                                          {"gear", static_cast<int>(session.config.gear)},
                                          {"time", session.time},
                                          {"delta", session.delta},
                                          {"scene_generation", session.generation},
                                          {"overrun", session.previousOverrun}}));
            if (hint != nullptr) {
                auto value = Value::Object({{"key", hint->key}});
                if (hint->objectId != 0) value["object_id"] = hint->objectId;
                PushValue(lua, value);
                lua_setfield(lua, -2, "heat_hint");
            }
            lua_pushboolean(lua, runtime.adapter.ReleasePending()
                                     || std::any_of(runtime.sessions.begin(), runtime.sessions.end(),
                                                    [](const auto& active) { return !active->finalStatus.empty(); }));
            lua_setfield(lua, -2, "control_release_pending");
            lua_pushcfunction(lua, Impl::SessionStatus);
            lua_setfield(lua, -2, "session_status");
            lua_pushcfunction(lua, Impl::ProfileMark);
            lua_setfield(lua, -2, "profile_mark");
            lua_pushcfunction(lua, Impl::AwaitSlot);
            lua_setfield(lua, -2, "await_slot");
            Protect(lua);
            lua_setfield(lua, backing, "tick");
            const int msgh = runtime.PushErrorHandler(session);
            lua_rawgeti(lua, LUA_REGISTRYINDEX, session.main);
            lua_rawgeti(lua, LUA_REGISTRYINDEX, session.publicContext);
            const auto before = runtime.draft;
            const auto waitingBefore = session.waitingSlot;
            runtime.current = &session;
            session.eventPollCalls = 0;
            session.overran = false;
            session.overrunPhase.clear();
            Impl::BeginCall(session);
            session.phase = 0;
            session.phaseStarted = session.started;
            session.phaseActive = true;
            const int called = lua_pcall(lua, 1, 2, msgh);
            const auto finished = Clock::now();
            session.lastUs = std::chrono::duration<double, std::micro>(finished - session.started).count();
            runtime.luaTiming.Record(session.lastUs);
            session.maxUs = (std::max)(session.maxUs, session.lastUs);
            if (Impl::WallBudgetExceeded(session, finished)) Impl::NoteOverrun(session);
            if (session.overran) {
                if (session.overrunPhase.empty()) session.overrunPhase = kSessionPhaseNames[session.phase];
                session.lastOverrunPhase = session.overrunPhase;
            }
            Impl::FinishPhase(session, finished);
            runtime.current = nullptr;
            bool done = false, returnedFailure = false;
            if (called == LUA_OK) {
                session.returnValue = Impl::ReturnValue(lua, -2);
                session.returnReason = Impl::ReturnValue(lua, -1);
                if (lua_type(lua, -2) == LUA_TSTRING) {
                    std::size_t length = 0;
                    const auto* value = lua_tolstring(lua, -2, &length);
                    done = value != nullptr && length == 4 && std::memcmp(value, "done", 4) == 0;
                    returnedFailure = value != nullptr && length == 6 && std::memcmp(value, "failed", 6) == 0;
                    if (returnedFailure)
                        session.error = session.returnReason.Type() == Value::Kind::String ? session.returnReason.Text()
                                                                                           : "script returned failed";
                } else if (lua_istable(lua, -2)) {
                    Impl::RawField(lua, -2, "done");
                    done = lua_toboolean(lua, -1) != 0;
                    lua_pop(lua, 1);
                }
            } else if (!session.overran) {
                const auto* message = lua_tostring(lua, -1);
                session.error = message != nullptr ? message : "Lua runtime error";
                runtime.draft = before;
                endings.push_back({&session, "cancelled", "script_error"});
            }
            if (session.overran) {
                ++session.overruns;
                if (!session.config.skipOverrun) {
                    if (!session.config.abortCommit) runtime.draft = before;
                    session.error = "tick execution budget exceeded";
                    endings.push_back({&session, "cancelled", "tick_overrun"});
                }
            } else if (returnedFailure && called == LUA_OK)
                endings.push_back({&session, "failed", "script_failed"});
            else if (done && called == LUA_OK)
                endings.push_back({&session, "completed", "script_returned"});
            session.previousOverrun = session.overran;
            lua_settop(lua, 0);
            const bool logsWritten = session.logs.empty() || runtime.adapter.Logs(session.id, session.logs);
            if (!logsWritten) endings.push_back({&session, "cancelled", "script_log_write_failed"});
            session.logs.clear();
            session.logBytes = 0;
            const bool accepted = called == LUA_OK && !session.overran && !returnedFailure && !done && logsWritten;
            if (!accepted) {
                session.waitingSlot = waitingBefore;
                for (std::size_t axis = 0; axis < before.movement.size(); ++axis) {
                    if (!runtime.draft.movementProtected[axis] || runtime.draft.movementOwner[axis] != &session)
                        continue;
                    runtime.draft.movementSet[axis] = before.movementSet[axis];
                    runtime.draft.movement[axis] = before.movement[axis];
                    runtime.draft.movementOwner[axis] = before.movementOwner[axis];
                    runtime.draft.movementProtected[axis] = before.movementProtected[axis];
                }
                const auto item = static_cast<std::size_t>(ActionSlot::Item);
                if (runtime.draft.actionProtected[item] && runtime.draft.actionOwner[item] == &session) {
                    runtime.draft.actionSet[item] = before.actionSet[item];
                    runtime.draft.action[item] = before.action[item];
                    runtime.draft.actionOwner[item] = before.actionOwner[item];
                    runtime.draft.actionProtected[item] = before.actionProtected[item];
                }
            }
            if (accepted) {
                if (session.observer)
                    session.lastObservation = session.returnValue;
                else
                    session.acceptedReturnReason = session.returnReason;
                for (auto& pending : runtime.sharedDraft) {
                    const auto existing =
                        std::find_if(runtime.sharedFacts.begin(), runtime.sharedFacts.end(),
                                     [&](const Impl::SharedFact& fact) { return fact.topic == pending.topic; });
                    if (existing == runtime.sharedFacts.end())
                        runtime.sharedFacts.push_back(std::move(pending));
                    else
                        *existing = std::move(pending);
                }
                runtime.CommitEvents(session);
            }
            runtime.sharedDraft.clear();
            runtime.eventDraft.clear();
            if (cadenceDue && session.config.gear != TickGear::Native) {
                // Preserve the absolute phase; discard missed intervals, including
                // time spent inside this main, rather than bursting to catch up.
                const auto after = runtime.now();
                session.nextDue += session.period * ((after - session.nextDue) / session.period + 1);
            }
            return called == LUA_OK && !session.overran && !returnedFailure && logsWritten;
        };

        // Action mains produce annotations first, on the same core/lazy samples
        // the observers read. A newly published target is visible this frame even
        // if neither the observer's cadence nor a later key-only sample would wake it.
        Impl::HeatSample frameTarget;
        for (auto& session : runtime.sessions) {
            if (session->observer || !session->Due(now)) continue;
            if (runtime.heatHint.owner == session.get()) runtime.heatHint.owner = nullptr;
            runtime.heatSample.key.clear();
            if (runSession(*session, nullptr, true) && !runtime.heatSample.key.empty() && runtime.observed.mapKnown
                && runtime.observed.sceneGeneration != 0) {
                if (runtime.heatSample.objectId != 0) frameTarget = runtime.heatSample;
                runtime.heatHint = Impl::HeatHint{std::move(runtime.heatSample), session.get(),
                                                  session->previous + std::chrono::milliseconds(250)};
            }
            runtime.heatSample.key.clear();
        }
        const auto* target = frameTarget.key.empty() ? nullptr : &frameTarget;
        for (auto& session : runtime.sessions) {
            if (!session->observer) continue;
            // The periodic due set stays fixed at frame start; a forced call
            // before its time does not shift the next periodic deadline.
            const bool due = session->Due(now);
            if (due || (target && session->Active())) runSession(*session, target, due);
        }
    }
    if (controlling) runtime.Commit();
    runtime.DrainCancellations();
    for (const auto& ending : endings) runtime.Finish(*ending.session, ending.status, ending.reason);
    if (controlling) runtime.Poll();
    // Plugin sessions are admitted only after the session loop has finished:
    // iterating containers stay stable while Lua frames run.
    if (!runtime.pendingPluginStarts.empty()) {
        auto pending = std::move(runtime.pendingPluginStarts);
        runtime.pendingPluginStarts.clear();
        for (auto& request : pending) {
            const bool exists = std::any_of(runtime.sessions.begin(), runtime.sessions.end(),
                                            [&](const auto& item) { return item->id == request.id; });
            if (exists) continue;
            std::string ignored;
            StartSession(request.id, request.source, 0, request.packageRoot, false, ignored, true, true);
        }
    }
    // Keep recent rejected admissions observable for plugin diagnostics without
    // growing the session list forever.
    std::size_t rejected = std::count_if(runtime.sessions.begin(), runtime.sessions.end(),
                                         [](const auto& item) { return item->plugin && item->status == "rejected"; });
    for (auto it = runtime.sessions.begin(); it != runtime.sessions.end() && rejected > kPluginRejectedLimit;) {
        if ((*it)->plugin && (*it)->status == "rejected") {
            it = runtime.sessions.erase(it);
            --rejected;
        } else {
            ++it;
        }
    }
}

void TickRuntime::Cancel(const std::string& scriptId, const std::string& reason) {
    if (impl->chatHandoff && impl->chatHandoff->id == scriptId) impl->DropChatHandoff();
    impl->cancellations.emplace_back(scriptId, reason);
    if (!impl->updating) {
        Impl::UpdateScope scope(*impl);
    }
}

void TickRuntime::CancelControls(const std::string& reason) {
    CancelSessions(reason, false);
}

void TickRuntime::CancelAll(const std::string& reason) {
    CancelSessions(reason, true);
}

void TickRuntime::CancelSessions(const std::string& reason, bool includeObservers) {
    impl->DropChatHandoff();
    for (const auto& session : impl->sessions)
        if (session->status == "running" && (includeObservers || !session->observer))
            impl->cancellations.emplace_back(session->id, reason);
    if (!impl->updating) {
        Impl::UpdateScope scope(*impl);
    }
}

bool TickRuntime::Controlling() const {
    return std::any_of(impl->sessions.begin(), impl->sessions.end(),
                       [](const auto& session) { return !session->observer && session->status == "running"; });
}

bool TickRuntime::Running() const {
    return std::any_of(impl->sessions.begin(), impl->sessions.end(),
                       [](const auto& session) { return session->status == "running"; });
}

Value TickRuntime::CurrentStatus(const std::string& scriptId) const {
    for (const auto& session : impl->sessions)
        if (session->id == scriptId) return impl->StatusValue(*session);
    return {};
}

Value TickRuntime::Statuses() const {
    auto values = Value::Array();
    for (const auto& session : impl->sessions)
        if (!session->observer) values.Add(impl->StatusValue(*session));
    return values;
}

Value TickRuntime::ObserverStatuses() const {
    auto values = Value::Array();
    for (const auto& session : impl->sessions)
        if (session->observer) values.Add(impl->StatusValue(*session));
    return values;
}

Value TickRuntime::Profile() const {
    return impl->ProfileValue();
}

}
