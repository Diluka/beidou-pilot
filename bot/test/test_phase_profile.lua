package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local follow_crossmap_module = require("lib.follow_crossmap")
local io_module = require("lib.io")
local resident_module = require("lib.resident")
local supply_module = require("lib.supply")
local world_module = require("lib.world")
local old_event, old_publish, old_observe = io_module.event, io_module.publish, world_module.observe
local old_follow_crossmap = follow_crossmap_module.step
local old_resident, old_supply = resident_module.step, supply_module.current

io_module.event = function() return true end
io_module.publish = function() return true end
world_module.observe = function() return nil, "phase_profile_probe" end

local phases, stops = {}, 0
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
    game = {player = {stop = function() stops = stops + 1; return true end}},
}

local file = assert(io.open("bot/main.lua", "r"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "@bot/main.lua"))()
file:close()
assert(tick(context) == nil)
assert(stops == 1, "unavailable world must release all inputs")
assert(table.concat(phases, ",") == "metrics,entry,world,publish",
    "main must mark the observed early-return phases without adding file IO")

phases = {}
follow_crossmap_module.step = function() return false end
resident_module.step = function() return {module = "none", status = "idle", block_dynamic = false} end
supply_module.current = function() return {status = "not_configured", reason = "not_configured"} end
world_module.observe = function()
    return {
        ready = true,
        map_id = 100000000,
        scene_generation = 1,
        character = {hp = 100, x = 0, y = 0, on_ground = true},
        mobs = {},
        drops = {},
        inventory = {},
    }
end
context = {
    tick = {
        time = 1,
        script_id = "phase-profile-mainline",
        profile_mark = function(phase) phases[#phases + 1] = phase end,
    },
    state = {
        bot_root = "/phase-profile",
        last_poll = 1,
        bot = {
            mode = "idle",
            config = {metrics_enabled = 0, memory_enabled = 0, resident_equipment_enabled = 0},
        },
    },
    scene = {terrain = {status = "unavailable"}},
    game = {
        inventory = {status = "unavailable"},
        player = {
            move = function() end,
            skill = function() end,
            stop = function() end,
        },
    },
}
assert(tick(context) == nil)
assert(table.concat(phases, ",")
        == "metrics,entry,world,poll,resident,supply,terrain,supply,terrain,travel,publish",
    "normal idle mainline must attribute supply guards and plan reads before terrain and travel completion")

io_module.event, io_module.publish, world_module.observe = old_event, old_publish, old_observe
follow_crossmap_module.step = old_follow_crossmap
resident_module.step, supply_module.current = old_resident, old_supply
print("bot phase profile tests passed")
