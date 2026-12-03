package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local commands, receipts, facts, published, starts = {}, {}, {}, {}, 0
local results = {}
local can_write_result = false
package.loaded["lib.io"] = {
    poll = function() local result = commands; commands = {}; return result end,
    publish = function() return true end,
    move_result = function(_, id, reason)
        if not can_write_result then return false end
        results[id] = reason or "ok"
        return true
    end,
}
package.loaded["lib.receipts"] = {offer = function(_, command) receipts[#receipts + 1] = command end}
package.loaded["lib.world"] = {observe = function() return {ready = true, map_id = 1, scene_generation = 1} end}
package.loaded["lib.terrain"] = {build = function() return {platforms = {{left = 0, right = 10, segments = {0, 2}}}} end}
local manager = require("lib.agent.manager")
local context = {
    state = {bot_root = "tmp/bot-test-build"},
    tick = {time = 1, session_status = function() return {status = "running"} end},
    plugin_root = "bot", plugin_package_root = "bot",
    plugins = {start = function(id) starts = starts + 1; return id end},
    events = {publish = function() end},
    shared = {
        publish = function(topic, value) published[topic] = value end,
        read = function(topic) return facts[topic] end,
    },
    scene = {terrain = {navigation = {}}},
    game = {scene = {npcs = {{name = 'A\n"B', x = 2, y = 3}}, players = {}}},
}
local state = manager.new()
commands = {{id = "bad", kind = "move", _ok = false, _reason = "expired"},
    {id = "good", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
assert(manager.step(context, state))
assert(starts == 3 and #receipts == 2 and receipts[1]._ok == false)
assert(published["agent.goal.request"].request_id == "good")
assert(published["agent.goal.request"].target_kind == "point")
local file = assert(io.open("tmp/bot-test-build/targets.json")); local text = file:read("*a"); file:close()
assert(text:find('A\\n\\"B', 1, true))
facts["agent.goal.status"] = {value = {request_id = "good", state = "done"}}
manager.step(context, state)
assert(state.pending_moves.good and not results.good)
can_write_result = true
manager.step(context, state)
assert(results.good == "ok" and not state.pending_moves.good)
context.tick.time = 3
context.game.scene.npcs[1].x = 9
commands = {{id = "next", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].x == 9)
commands = {{id = "new", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(results.next == "superseded")
print("agent manager integration tests passed")
