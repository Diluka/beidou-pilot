-- 以原版角色、背包和怪物观察为边界，实际执行自动选技、施放条件和射程判定。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local attack = require("lib.kpq.attack")
local c = {
    x = 0, y = 100, on_ground = true, on_rope = false, action_idle = true,
    level = 30, job = 100, hp = 649, max_hp = 649, mp = 48, max_mp = 48,
    skills_complete = true, buffs_status = "ok", buffs = {},
    skills = { ["1001004"] = { level = 20, resource = { mpCon = 12, damage = 260 } } },
}
local weapon = { slot = -11, item_id = 1302008 }
local game = {
    character = c, world = { facing = "Right" }, scene = { monsters_complete = true },
    inventory = { status = "ok", checksums_valid = true, equipped = { weapon } },
}
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = { { left = -350, right = 350, segments = { -350, 350, 100, 100 } } }
local ctx = { game = game, scene = { terrain = { navigation = nav } }, state = {} }
local s, q = {}, { catalog = { skills = { [1001004] = { [20] = { mpCon = 12 } } } } }
local move, cast
game.player = {
    move = function(dir) move = dir; return true end,
    skill = function(id) assert(id and not cast); cast = id; return true end,
    attack = function() assert(not cast); cast = "basic"; return true end,
}
local function step(x, y)
    move, cast = nil, nil
    y = y or 100
    local mob = {
        object_id = 17, active = true, x = x, y = y,
        attack_rect = { left = x - 20, right = x + 20, top = y - 60, bottom = y },
    }
    game.scene.monsters = { mob }
    return attack.step(ctx, s, q, mob)
end

-- 实跑战剑没有可核验动作框；仅近身、面向正确且条件齐全才尝试挥击。
assert(step(100) == false and not cast)
assert(step(50, 160) == false and not cast)
assert(step(-60) and move == "left" and not cast)
game.world.facing = "Left"
assert(step(-60) and not move and cast == 1001004)
c.action_idle = false
assert(step(-60) and not cast)
c.action_idle = true
c.mp = 11
assert(step(-60) and not cast)
c.mp = 12
assert(step(-60) and cast == 1001004)
q.catalog.skills[1001004][20].mpCon = 10
local ok, reason = step(-60)
assert(ok == nil and reason == "resource_conflict" and not cast)
q.catalog.skills[1001004][20].mpCon = 12
weapon.item_id = 1452012
ok, reason = step(-60)
assert(ok == nil and reason == "weapon_mismatch" and not cast)
weapon.item_id = 1322005
c.attack_profile = { weapon_id = 1322005, family = "mace", action_set = 1 }
assert(step(-80) and cast == 1001004)
c.attack_profile = nil
assert(step(-60) and not cast) -- 同一武器短暂缺样不降级

-- 同一目标由本拍已学等级、蓝量及原版几何决定是否可打，不按固定距离或职业选招。
s = {}
c.job, c.mp, c.magic_origin_is_caster = 200, 80, true
c.skills = {
    ["2001002"] = { level = 20, resource = { mpCon = 12 } },
    ["2001004"] = { level = 1, resource = { mpCon = 6, mad = 20 } },
    ["2001005"] = { level = 20, resource = { mpCon = 20, mad = 40, attackCount = 2 } },
}
assert(step(-270) and cast == 2001005)
assert(step(-340) == false and not cast)
assert(step(-5) and move == "right" and not cast)
assert(step(200) and move == "right" and not cast)
game.world.facing = "Right"
assert(step(200) and not move and cast == 2001005)
q.hold = true
assert(step(-200) and not cast and not move)
q.hold = false
c.mp = 6
local clear = false
game.attack_terrain = function(skill, object, dir)
    assert(skill == 2001004 and object == 17 and dir == "right")
    return clear
end
assert(step(150) == false and not cast)
clear = true
assert(step(150) and cast == 2001004)
game.player.skill = function() return false, "input_busy" end
ok, reason = step(150)
assert(ok == nil and reason == "input_busy")

c.skills = {}
ok, reason = step(60)
assert(ok == nil and reason == "no_attack_skill" and not cast)
c.job = 0
c.attack_profile = { weapon_id = 1322005, family = "mace", action_set = 1 }
assert(step(60) and cast == "basic")
print("kpq attack ok")
