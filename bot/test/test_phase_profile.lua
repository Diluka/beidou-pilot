package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local io_module = require("lib.io")
local world_module = require("lib.world")
local old_event, old_publish, old_observe = io_module.event, io_module.publish, world_module.observe

io_module.event = function() return true end
io_module.publish = function() return true end
world_module.observe = function() return nil, "phase_profile_probe" end

local phases = {}
local context = {
    tick = {
        time = 1,
        script_id = "phase-profile",
        profile_mark = function(phase) phases[#phases + 1] = phase end,
    },
    state = {
        bot_root = "/phase-profile",
        bot = {
            mode = "idle",
            config = {metrics_enabled = 0, memory_enabled = 0, resident_equipment_enabled = 0},
        },
    },
    game = {player = {}},
}

local file = assert(io.open("bot/main.lua", "r"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "@bot/main.lua"))()
file:close()
assert(tick(context) == nil)
assert(table.concat(phases, ",") == "metrics,entry,world,publish",
    "main must mark the observed early-return phases without adding file IO")

io_module.event, io_module.publish, world_module.observe = old_event, old_publish, old_observe
print("bot phase profile tests passed")
