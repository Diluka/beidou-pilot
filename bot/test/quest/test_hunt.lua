package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local combat = require("lib.quest.combat")
local hunt = require("lib.quest.patrol")
local loot = require("lib.quest.loot")
local move = require("lib.move")
local sustain = require("lib.quest.sustain")
local terrain = require("lib.terrain")
local world_module = require("lib.world")

local saved = {
    combat_select = combat.select,
    combat_step = combat.step,
    hunt_step = hunt.step,
    loot_select = loot.select,
    loot_step = loot.step,
    move_new = move.new,
    move_stop = move.stop,
    sustain_step = sustain.step,
    terrain_build = terrain.build,
    terrain_platform_at = terrain.platform_at,
    world_observe = world_module.observe,
}

local file = assert(io.open("bot/quest/hunt.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main", "bot/quest/hunt.lua"))()
file:close()

local calls, logs, current_world
local target = {object_id = 10, template_id = 210100, x = 20, y = 0, active = true, hp_percent = 100}
local other = {object_id = 11, template_id = 100100, x = 30, y = 0, active = true, hp_percent = 100}

terrain.build = function() return {platforms = {{left = -100, right = 100}}, model = {stand_height = 70}} end
terrain.platform_at = function(_, _, _, tolerance)
    assert(tolerance == 70, "quest platform matching must use the observed stand height")
    return 1
end
move.new = function() return {status = "done"} end
move.stop = function() calls[#calls + 1] = "move_stop" end
world_module.observe = function() return current_world end
sustain.step = function() return false end
combat.select = function(world)
    assert(#world.mobs == 1 and world.mobs[1].template_id == 210100,
        "quest selection must expose only configured monster templates")
    calls[#calls + 1] = "combat_select"
    return world.mobs[1]
end
combat.step = function(_, _, mob)
    assert(mob.template_id == 210100)
    calls[#calls + 1] = "combat_step"
    return "running", "attacking"
end
hunt.step = function(_, world)
    assert(#world.mobs == 0, "patrol starts only when no configured target is selectable")
    calls[#calls + 1] = "hunt_step"
    return "running", "planned"
end
loot.select = function() return nil end
loot.step = function() error("loot.step must not run without a selected drop") end

local function context(progress, config)
    calls, logs = {}, {}
    current_world = {
        ready = true,
        map_id = 102050000,
        scene_generation = 1,
        now = 1,
        character = {x = 0, y = 0, hp = 100, max_hp = 100, mp = 100, max_mp = 100},
        mobs = {target, other},
        drops = {},
        inventory = {}, inventory_info = {status="ok", checksums_valid=true, unavailable={}},
    }
    return {
        state = {
            quest = {quest_id = 2132, count = 8, mob_ids = {[210100] = true}, seconds = 240},
            settings = config or {
                attack_mode = "skill",
                attack_skill_id = 2001005,
                skill_mp_cost = 14,
                hp_item = 2000000,
                mp_item = 2000003,
                pot_hp = 60,
                pot_mp = 30,
            },
        },
        tick = {time = 1},
        scene = {terrain = {navigation = {}}},
        game = {
            quests = {{quest_id = 2132, state = "started", progress = progress or "3"}},
            log = function(message) logs[#logs + 1] = message end,
            player = {
                pickup = function(held) assert(held == false) end,
                move = function(direction) calls[#calls + 1] = direction and "move" or "move_nil"; return true end,
                skill = function(skill_id) calls[#calls + 1] = skill_id and "skill" or "skill_nil"; return true end,
                use_item = function(item_id) calls[#calls + 1] = "item:" .. tostring(item_id); return true end,
            },
        },
    }
end

local ctx = context()
assert(tick(ctx) == nil)
assert(calls[1] == "combat_select" and calls[2] == "combat_step",
    "partial progress must continue only the configured quest target")

ctx = context()
ctx.state.quest.external_state = true
ctx.game.quests = {}
assert(tick(ctx) == nil and calls[1] == "combat_select" and calls[2] == "combat_step",
    "an externally verified supervisor slice may hunt when tick quest projection is unavailable")

ctx = context()
move.new = function() return {status = "running"} end
assert(tick(ctx) == nil and calls[1] == "combat_select" and calls[2] == "move_stop" and calls[3] == nil,
    "quest combat must release an active patrol route before attacking")
move.new = function() return {status = "done"} end

ctx = context()
local quest_combat_step = combat.step
combat.step = function() calls[#calls + 1] = "combat_retry"; return "failed", "target_platform_unreachable" end
assert(tick(ctx) == nil and calls[2] == "combat_retry" and ctx.state.target == nil,
    "a transient combat target failure must abandon that monster and continue the quest hunt")
combat.step = quest_combat_step

ctx = context()
combat.step = function() calls[#calls + 1] = "combat_rejected"; return "failed", "combat_action_cooldown" end
assert(tick(ctx) == "failed" and logs[1]:find("combat_action_cooldown", 1, true),
    "a native combat action rejection must propagate instead of being treated as a transient target failure")
combat.step = quest_combat_step

ctx = context()
local platform_at, patrol_step = terrain.platform_at, hunt.step
terrain.platform_at = function() return nil end
move.new = function() return {status = "running"} end
hunt.step = function() calls[#calls + 1] = "hunt_resume"; return "failed", "rope_source_mismatch" end
assert(tick(ctx) == nil and calls[1] == "hunt_resume",
    "a transient unknown platform must leave patrol recovery to the hunt controller")
terrain.platform_at, hunt.step = platform_at, patrol_step
move.new = function() return {status = "done"} end

ctx = context("8")
assert(tick(ctx) == "done" and logs[1]:find("objective_complete", 1, true),
    "objective-complete progress must stop without another combat action")
assert(#calls == 2 and calls[1] == "move_nil" and calls[2] == "skill_nil")

ctx = context()
ctx.state.quest.item_targets = {[4000003] = 2}
current_world.inventory = {{item_id = 4000003, quantity = 2}}
assert(tick(ctx) == "done" and logs[1]:find("item_objectives_complete", 1, true),
    "configured item objectives must stop as soon as inventory reaches the required quantities")
assert(#calls == 2 and calls[1] == "move_nil" and calls[2] == "skill_nil")

ctx = context()
local saved_open = io.open
io.open = function(path)
    if path == "/work/bot/config.conf" then return nil end
    assert(path == "/work/bot/quest.stop")
    return {close = function() end}
end
ctx.state.quest.stop_path = "/work/bot/quest.stop"
current_world.character.on_ground = true
assert(tick(ctx) == "done" and logs[1]:find("external_stop", 1, true),
    "an external stop request must finish only after the character reaches a platform")

ctx = context()
ctx.state.quest.stop_path = "/work/bot/quest.stop"
current_world.character.on_ground = false
assert(tick(ctx) == nil and calls[1] == "move_nil" and calls[2] == "skill_nil" and #calls == 2,
    "an airborne external stop must release input and skip sustain, combat, loot, and patrol")
io.open = saved_open

ctx = context("3/8")
assert(tick(ctx) == "failed" and logs[1]:find("quest_progress_unknown", 1, true),
    "unverified progress encodings must not be treated as zero")

ctx = context()
ctx.game.quests = {}
assert(tick(ctx) == "failed" and logs[1]:find("quest_state_missing", 1, true),
    "a missing task record must not be treated as an accepted quest")

ctx = context()
ctx.game.quests[1].state = "completed"
assert(tick(ctx) == "done" and logs[1]:find("quest_completed", 1, true),
    "completed quests must not replay combat")

ctx = context()
current_world.character.hp = 0
assert(tick(ctx) == nil and table.concat(calls, ","):find("skill_nil", 1, true),
    "a first zero-HP observation must release control without trusting a transient sample")
current_world.now = current_world.now + 1
assert(tick(ctx) == "failed" and logs[1]:find("player_dead", 1, true),
    "persistent death must fail safely instead of auto-reviving")

ctx = context(nil, {
    attack_mode = "melee", attack_skill_id = 0, skill_mp_cost = 14,
    hp_item = 0, mp_item = 0, pot_hp = 60, pot_mp = 30,
})
current_world.character.mp = 0
assert(tick(ctx) == nil and calls[1] == "combat_select" and calls[2] == "combat_step",
    "melee quest combat must not require a skill or MP")

ctx = context(nil, {
    attack_mode = "ranged", attack_skill_id = 0, skill_mp_cost = 14,
    hp_item = 0, mp_item = 0, pot_hp = 60, pot_mp = 30,
})
current_world.character.mp = 0
assert(tick(ctx) == nil and calls[1] == "combat_select" and calls[2] == "combat_step",
    "ranged quest combat must not require a configured active skill or MP")

ctx = context(nil, {
    attack_mode = "basic", attack_skill_id = 0, skill_mp_cost = 0,
    hp_item = 0, mp_item = 0, pot_hp = 60, pot_mp = 30,
})
assert(tick(ctx) == "failed" and logs[1]:find("attack_mode_unsupported", 1, true),
    "unknown attack modes must still fail explicitly")

ctx = context()
current_world.character.mp = 10
assert(tick(ctx) == "failed" and logs[1]:find("low_supply_mp", 1, true),
    "low MP without configured supplies must stop before combat")
assert(not table.concat(calls, ","):find("combat", 1, true))

ctx = context()
current_world.character.mp = 10
current_world.inventory = {{item_id = 2000003, quantity = 1}}
sustain.step = function() calls[#calls + 1] = "sustain"; return true, "mp_potion" end
assert(tick(ctx) == nil and calls[#calls] == "sustain", "available MP supplies must preempt combat for one tick")
assert(table.concat(calls, ","):find("move_nil", 1, true), "sustain takeover must release movement first")

ctx = context()
ctx.state.quest.heal_item = 2010002
current_world.character.hp = 50
current_world.inventory = {{item_id = 2010002, quantity = 1}}
sustain.step = saved.sustain_step
assert(tick(ctx) == nil, "the real sustain module must handle the quest heal item")
assert(calls[#calls] == "item:2010002",
    "quest heal_item must remain the final committed action after releasing combat")
assert(not table.concat(calls, ","):find("combat", 1, true), "healing must preempt quest combat")
sustain.step = function() return false end

ctx = context()
ctx.state.quest.item_targets = {[4000004] = 1}
current_world.mobs = {other}
current_world.drops = {{object_id = 20, item_id = 4000004, x = 4, y = 0, landed = true}}
loot.select = function(_, world)
    assert(world.drops[1].platform == 1)
    calls[#calls + 1] = "loot_select"
    return world.drops[1]
end
loot.step = function() calls[#calls + 1] = "loot_step"; return "running", "approaching" end
combat.select = function(world) assert(#world.mobs == 0); return nil end
assert(tick(ctx) == nil and calls[1] == "loot_select" and calls[2] == "loot_step",
    "quest hunting must reuse bounded loot handling when no target is active")

ctx = context()
ctx.state.quest.item_targets = {[4000004] = 1}
current_world.mobs = {other}
current_world.drops = {{object_id = 20, item_id = 4000004, x = 4, y = 0, landed = true}}
loot.step = function() calls[#calls + 1] = "loot_unsafe"; return "failed", "unsafe" end
assert(tick(ctx) == nil and calls[2] == "loot_unsafe" and ctx.state.loot_mover == nil,
    "an unsafe drop must be abandoned without interrupting the quest objective")

ctx = context()
current_world.mobs, current_world.drops = {other}, {}
combat.select = function(world) assert(#world.mobs == 0); return nil end
loot.select = function() return nil end
assert(tick(ctx) == nil and calls[1] == "hunt_step",
    "quest hunting must patrol the terrain until a configured monster is reachable")

ctx = context()
combat.select, combat.step = saved.combat_select, saved.combat_step
ctx.game.world, ctx.game.character = {facing = "Left"}, {action_idle = true}
current_world.character.skills, current_world.character.magic_origin_is_caster = {["2001005"] = {level = 20}}, true
current_world.monsters_complete = true
target.x, current_world.character.on_ground = 45, true
target.attack_rect = {left = 35, right = 55, top = -40, bottom = 2}
other.attack_rect = {left = -70, right = -51, top = -40, bottom = 2}
assert(tick(ctx) == nil and calls[#calls] == "move" and ctx.state.combat.target_key == 10,
    "quest hunt retains its filtered target rather than using a non-quest monster in the current facing")
ctx.game.world.facing = "Right"
ctx.tick.time = 1.04
assert(tick(ctx) == nil and calls[#calls] == "skill",
    "quest hunt shares the attack geometry check and waits for confirmed facing")
current_world.mobs = {other}
ctx.tick.time = 1.08
assert(tick(ctx) == nil and not ctx.state.combat and calls[#calls - 1] == "skill_nil" and calls[#calls] == "hunt_step",
    "quest target loss must clear the held skill without targeting a different template")
ctx = context()
ctx.game.world, ctx.game.character = {facing = "Right"}, {action_idle = true}
current_world.scene_generation, current_world.monsters_complete = 2, true
current_world.character.skills, current_world.character.magic_origin_is_caster = {["2001005"] = {level = 20}}, true
current_world.character.on_ground = true
other.attack_rect = {left = 35, right = 61, top = -40, bottom = 2}
assert(tick(ctx) == nil and ctx.state.target == nil and ctx.state.combat == nil,
    "the native selector can hit an overlapping non-quest template, so the quest must not cast")
for _, call in ipairs(calls) do assert(call ~= "skill") end

target.x, target.attack_rect, other.attack_rect = 20, nil, nil
hunt.step = saved.hunt_step
loot.select, loot.step = saved.loot_select, saved.loot_step
move.new, move.stop = saved.move_new, saved.move_stop
sustain.step = saved.sustain_step
terrain.build, terrain.platform_at = saved.terrain_build, saved.terrain_platform_at
world_module.observe = saved.world_observe
print("quest hunt tests passed")
