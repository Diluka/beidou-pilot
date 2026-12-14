-- 走真实任务入口：从任务配置选怪，到观察掉落、撤下拾取、核对库存及等待整单停止。
local terrain = require("lib.terrain")
local move = require("lib.move")
local events = require("lib.io")
local file = assert(io.open("bot/quest/hunt.lua"))
local tick = assert(load(file:read("*a") .. "\nreturn main"))()
file:close()

local old_open, old_event = io.open, events.event
local old_build, old_platform_at, old_plan = terrain.build, terrain.platform_at, terrain.plan
local old_set, old_step, old_stop = move.set_path, move.step, move.stop
local files = {
    ["/work/bot/quest.conf"] = {"quest_id=42", "mob_ids=210100", "item_targets=4000003:2,4000004:1", "count=1", "external_state=1"},
    ["/work/bot/config.conf"] = {"attack_mode=skill", "attack_skill_id=2001005"},
}
io.open = function(path)
    local lines = files[path]
    if not lines then return nil end
    local index = 0
    return {close = function() end, lines = function()
        return function() index = index + 1; return lines[index] end
    end}
end

local picked, released, skills, full, moved = 0, 0, 0, 0, 0
events.event = function(_, event)
    if event == "loot/inventory_full" then full = full + 1 end
end
terrain.build = function()
    return {model = {stand_height = 20}, platforms = {{left = -100, right = 200}, {left = -50, right = 100}}, candidates = {}}
end
terrain.platform_at = function(_, _, y) return y == 0 and 1 or 2 end
terrain.plan = function(_, from, to)
    return {{kind = "drop", from = from, to = to, x = 0, destination = 0, rise = 0}}
end
move.set_path = function(mover, edges) mover.status, mover.edges, mover.index = "running", edges, 1; return true end
move.stop = function(mover) mover.status = "done" end
move.step = function() moved = moved + 1; return "running" end

local actor = {id = 7, x = 0, y = 0, hp = 100, max_hp = 100, mp = 100, max_mp = 100,
    action_idle = true, on_ground = true, skills = {["2001005"] = {level = 20}}, magic_origin_is_caster = true}
local target = {template_id = 210100, object_id = 19, active = true, x = 45, y = 0,
    attack_rect = {left = 35, right = 55, top = -40, bottom = 2}}
local scene = {monsters_complete = true, drops_complete = true, monsters = {target}, drops = {}}
local inventory = {status = "ok", checksums_valid = true, unavailable = {}, capacities = {[4] = 3, [2] = 1}, items = {
    {item_id = 4000003, inventory_type = 4, slot = 1, quantity = 2},
}}
local ctx = {
    state = {}, tick = {time = 1}, scene = {terrain = {navigation = {}}},
    game = {
        world = {ready = true, map_id = 100, scene_generation = 1, facing = "Right"},
        character = actor, scene = scene, inventory = inventory, log = function() end,
        player = {
            move = function() return true end,
            skill = function(id) if id then assert(id == 2001005); skills = skills + 1 end; return true end,
            pickup = function(held)
                if held == false then released = released + 1 else picked = picked + 1 end
                return true
            end,
        },
    },
}
local function frame()
    ctx.tick.time = ctx.tick.time + 0.05
    return tick(ctx)
end

-- 不补已经够数的任务物品；无关物品、金币和未落地的物品也不能触发拾取。
local wanted = {object_id = 17, item_id = 4000004, x = 4, y = 0, landed = false}
scene.drops = {
    wanted,
    {object_id = 18, item_id = 4000003, x = 1, y = 0, landed = true},
    {object_id = 20, item_id = 4000005, x = 2, y = 0, landed = true},
    {object_id = 21, money = 100, x = 2, y = 0, landed = true},
}
assert(frame() == nil and skills == 1 and picked == 0)
wanted.landed, scene.drops_complete = true, false
assert(frame() == nil and picked == 0)
scene.drops_complete = true
assert(frame() == nil and picked == 1 and ctx.state.loot_mover.loot.object_id == 17 and not ctx.state.combat)
assert(frame() == nil and released == 1 and picked == 1)

-- 原版拾取没有对象参数。旁边药品栏满时，不在同一簇内继续按键；容量恢复后再处理。
inventory.items[2] = {item_id = 2000001, inventory_type = 2, slot = 1, quantity = 1}
scene.drops[5] = {object_id = 22, item_id = 2000002, x = 2, y = 0, landed = true}
assert(frame() == nil and picked == 1 and full == 1 and not ctx.state.loot_mover)
inventory.items[2] = nil
assert(frame() == nil and picked == 2)
scene.drops = {}
assert(frame() == nil and not ctx.state.loot_mover, "掉落消失不能当作已收集")

-- 怪物仍在身边时不跨平台追物品；威胁解除后按任务物品实际平台导航。
wanted.y = 150
scene.drops = {wanted}
assert(frame() == nil and moved == 0)
scene.monsters = {}
assert(frame() == nil and moved == 1 and ctx.state.loot_mover.edges[1].to == 2)
actor.y = 150
assert(frame() == nil and picked == 3)
inventory.items[2] = {item_id = 4000004, inventory_type = 4, slot = 2, quantity = 1}
scene.monsters, target.y, actor.y = {target}, 0, 0
local before = skills
assert(frame() == nil and picked == 3 and skills > before, "收集条件满足不能提前结束混合击杀任务")
files["/work/bot/quest.stop"] = {"stop"}
local status, reason = frame()
assert(status == "done" and reason == "external_stop" and not ctx.state.loot_mover)

ctx.state, files["/work/bot/quest.stop"], inventory.checksums_valid = {}, nil, false
status, reason = frame()
assert(status == "failed" and reason == "inventory_unknown" and picked == 3)
io.open, events.event = old_open, old_event
terrain.build, terrain.platform_at, terrain.plan = old_build, old_platform_at, old_plan
move.set_path, move.step, move.stop = old_set, old_step, old_stop
print("quest targeted collection tests passed")
