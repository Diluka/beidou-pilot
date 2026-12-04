package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local world_module = require("lib.world")
local saved_observe = world_module.observe
local current
world_module.observe = function() return current end

local file = assert(io.open("bot/legacy/movement_probe.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/legacy/movement_probe.lua"))()
file:close()

local calls = {}
local context = {
    state = {},
    tick = {time = 1},
    game = {player = {
        move = function(direction) calls[#calls + 1] = direction or "stop"; return true end,
        skill = function(skill) calls[#calls + 1] = skill and "skill" or "skill_stop"; return true end,
    }},
}
current = {ready = true, character = {x = 10, on_ground = true}}
assert(tick(context) == nil)
assert(calls[1] == "skill_stop" and calls[2] == "right", "probe must start with a bounded movement input")

calls = {}
context.tick.time = 1.2
current.character.x = 16
local status, reason = tick(context)
assert(status == "done" and reason == "movement_confirmed")
assert(calls[1] == "stop" and calls[2] == "skill_stop", "confirmed movement must release all inputs")

calls = {}
context = {
    state = {}, tick = {time = 1},
    game = {player = {
        move = function(direction) calls[#calls + 1] = direction or "stop"; return true end,
        skill = function(skill) calls[#calls + 1] = skill and "skill" or "skill_stop"; return true end,
    }},
}
current = {ready = true, character = {x = 10, on_ground = false}}
status, reason = tick(context)
assert(status == "failed" and reason == "ground_unconfirmed")
assert(calls[1] == "stop" and calls[2] == "skill_stop")

world_module.observe = saved_observe
print("movement probe tests passed")
