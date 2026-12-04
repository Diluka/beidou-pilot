package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local combat = require("legacy.lib.combat")
local hunt = require("legacy.lib.hunt")
local old_select, old_step = combat.select, hunt.step
combat.select = function() return nil end
local called = false
hunt.step = function(_, _, graph, mover)
    assert(graph.marker and mover.marker)
    called = true
    return "running"
end
local phase = require("legacy.lib.hunt_phase")
local ctx = {state = {bot = {config = {}}, graph = {marker = true}}, tick = {time = 1},
    game = {character = {}, player = {}}}
local world = {character = {on_ground = true, platform = 1, x = 0, y = 0},
    map_id = 1, scene_generation = 1, drops = {}}
local metrics = {}
local result = phase.step(ctx, world, function() return {marker = true} end,
    function() end, function() end, function(name) metrics[#metrics + 1] = name end)
assert(result == nil and called and ctx.state.hunt_action == "patrol")
assert(metrics[1] == "target")
combat.select, hunt.step = old_select, old_step
