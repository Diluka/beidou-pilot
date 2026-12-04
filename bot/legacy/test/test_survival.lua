package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local entry = assert(io.open("bot/legacy/survival.lua", "r"))
local source = entry:read("*a")
entry:close()
local dependencies = {}
for name in source:gmatch('require%(["\']([^"\']+)["\']%)') do dependencies[#dependencies + 1] = name end
assert(#dependencies == 1 and dependencies[1] == "legacy.lib.survival",
    "the sidecar entry must expose one unique direct module dependency")
assert(not source:find("lib.world", 1, true), "survival entry must not load world projection or navigation")
assert(source:find("function main(context)", 1, true), "survival entry must define the runtime main callback")
assert(source:find("-- @tick.gear 1", 1, true), "survival sidecar must use the 10Hz runtime gear")

for _, path in ipairs({"bot/legacy/main.lua", "bot/legacy/lib/state.lua", "bot/legacy/lib/ap_guard.lua",
    "bot/legacy/lib/skill_allocator.lua", "bot/legacy/lib/follow_crossmap.lua", "bot/legacy/lib/travel.lua",
    "bot/legacy/lib/return_scroll.lua"}) do
    local file = assert(io.open(path, "r"))
    local dynamic_source = file:read("*a")
    file:close()
    assert(not dynamic_source:find("player.stop()", 1, true),
        path .. " must not globally clear another Lua session")
    assert(not dynamic_source:find("p.stop()", 1, true),
        path .. " must not globally clear another Lua session through a player alias")
end

local sustain_calls, signal_calls, stop_scope = 0, 0, nil
package.loaded["legacy.lib.survival"] = nil
package.loaded["legacy.lib.sustain"] = {step = function(_, world)
    sustain_calls = sustain_calls + 1
    assert(world.now ~= nil and world.inventory[1].item_id == 2000000)
    assert(world.character.hp == 50 and world.character.max_hp == 100
        and world.character.mp == 20 and world.character.max_mp == 40)
    for key in pairs(world.character) do
        assert(key == "hp" or key == "max_hp" or key == "mp" or key == "max_mp",
            "survival observation leaked an unrelated character field")
    end
    return true, "hp_potion", true
end}
local handoff = false
package.loaded["legacy.lib.survival_signal"] = {consume = function(root, session_id, map_id)
    signal_calls = signal_calls + 1
    assert(root == "/survival" and session_id == "survival-session" and map_id == 100)
    return handoff
end}
local survival = require("legacy.lib.survival")
local context = {
    tick = {time = 0, script_id = "survival-session"},
    state = {bot_root = "/survival"},
    game = {
        character = {hp = 50, max_hp = 100, mp = 20, max_mp = 40, x = 999, job = 100},
        inventory = {status = "ok", items = {{item_id = 2000000, quantity = 3}}},
        world = {ready = true, map_id = 100, scene_generation = 7},
        player = {stop = function(scope) stop_scope = scope; return true end},
        log = function() end,
    },
}
for tick = 0, 19 do
    context.tick.time = tick / 20
    local status = survival.step(context)
    assert(status == "protecting")
end
assert(sustain_calls == 5 and signal_calls == 5, "survival must retain the 0.2 second cadence")
context.tick.time, handoff = 1, true
local status, reason = survival.step(context)
assert(status == "done" and reason == "supply_handoff" and stop_scope == "owned",
    "matching handoff must consume only sidecar-owned input and finish")

package.loaded["legacy.lib.survival"] = nil
package.loaded["legacy.lib.sustain"] = nil
package.loaded["legacy.lib.survival_signal"] = nil
local signal = require("legacy.lib.survival_signal")
local root = "tmp/bot-survival-signal-test"
os.execute("mkdir -p " .. root)
local session_id = "session/with unsafe path bytes"
assert(signal.publish(root, session_id, 100000000, "dynamic-1"))
assert(not signal.consume(root, session_id, 200000000), "a different map must not consume the handoff")
local real_open = io.open
io.open = function(path, mode)
    if mode == "r" and path:find("survival%-handoff%-") then
        return {read = function() return nil, "forced_read_failure" end, close = function() return true end}
    end
    return real_open(path, mode)
end
local read_ok, read_error = signal.consume(root, session_id, 100000000)
io.open = real_open
assert(not read_ok and read_error == "survival_handoff_read_failed:forced_read_failure",
    "handoff read failures must remain a reported waiting state")
local consumed, target = signal.consume(root, session_id, 100000000)
assert(consumed and target == 100000000, "the matching sidecar and safe map must consume the handoff")
assert(signal.publish(root, session_id, 100000000, "dynamic-1"))
local published, conflict = signal.publish(root, session_id, 200000000, "dynamic-2")
assert(not published and conflict == "survival_handoff_conflict",
    "an unconsumed handoff must not be overwritten with a different destination")
assert(signal.consume(root, session_id, 100000000))
print("survival sidecar tests passed")
