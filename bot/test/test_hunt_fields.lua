local actions = dofile("bot/test/fixtures/weapon.lua")
local fields = require("lib.hunt.fields")
local terrain = require("lib.terrain")
local skills = require("lib.combat.skills")
local range = require("lib.hunt_range")

local function mob(id, x, y)
    return {object_id = id, x = x, y = y, attack_rect = {left = x - 15, right = x + 15, top = y - 40, bottom = y}}
end

local c = {x = 100, y = 100, on_ground = true, magic_origin_is_caster = true, job = 200, mp = 60,
    skills_complete = true, skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}}}}
local world = {character = c, monsters_complete = true, mobs = {}}
local shot = assert(skills.choose(c))
local options = {speed = 125, max_jump_height = 77.00625}
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms, nav.ropes, nav.walls, nav.terrain_right = {}, {}, {}, 2800
for index, y in ipairs({100, 350, -600, 435}) do
    nav.platforms[index] = {index = index, left = 0, right = 2800, open_left = true, open_right = true,
        segments = {0, 2800, y, y}, foothold_ids = {100 + index}}
end
for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
local graph = assert(terrain.build(nav))

-- 8 只分散在长平台，5 只挤在下层，最高处 6 只无路。相邻下层再有一只不叠加。
for i = 1, 8 do world.mobs[i] = mob(i, i * 200, 100) end
for i = 9, 13 do world.mobs[i] = mob(i, 1700 + (i - 9) * 50, 350) end
for i = 14, 19 do world.mobs[i] = mob(i, 500 + i, -600) end
world.mobs[20] = mob(20, 1850, 435)
world.mobs[21] = mob(9, 1700, 350)
world.mobs[22] = mob(22, 1750, 350)
world.mobs[22].active = false
world.mobs[23] = mob(23, 1760, 350)
world.mobs[23].hp_percent = 0
world.mobs[24] = mob(24, 1770, 395)
local all = fields.scan(graph, world, shot, options)
local function on_platform(list, platform)
    for _, field in ipairs(list) do if field.platform == platform then return field end end
end
local first = assert(on_platform(all, 2))
assert(first.platform == 2 and first.count == 5 and first.eta > 0)
assert(first.right - first.left == 400 and first.bottom - first.top == 240)
assert(#fields.members(graph, world, first) == 5 and not first.ids[20] and not first.ids[24])
assert(all[1].platform == 1 and all[1].count == 3 and all[1].eta == 0 and all[1].x == c.x)
assert(all[1].ids[1] and all[1].ids[2] and all[1].ids[3] and not all[1].ids[4])
for _, field in ipairs(all) do assert(field.platform ~= 3) end
local tier = fields.scan(graph, world, shot, {best_only = true})
assert(#tier == 1 and fields.same(tier[1], all[1]), "do not discard three immediate targets for five distant ones")
assert(#fields.scan(graph, world, shot, {min_count = 6}) == 0)
assert(fields.scan(graph, world, shot, {exclude = {first}})[1].count == 3)
local skipped = on_platform(fields.scan(graph, world, shot, {skip_ids = {[10] = true}}), 2)
assert(skipped.count == 4 and not skipped.ids[10] and fields.same(skipped, first))
assert(not fields.same(first, all[1]))
-- 两边都要走时，少量密度差不足以换层，真正的大群仍能吸引转场。
world.mobs = {mob(1, 560, 100), mob(2, 580, 100), mob(3, 590, 350), mob(4, 610, 350), mob(5, 630, 350)}
assert(fields.scan(graph, world, shot, {best_only = true, speed = 125})[1].platform == 1)
for i=6,14 do world.mobs[i] = mob(i, 630+i*10, 350) end
assert(fields.scan(graph, world, shot, options)[1].platform == 2)
c.x = 1100
world.mobs = {mob(1,600,100),mob(2,1610,100)}
assert(fields.scan(graph, world, shot, {direction = 1})[1].ids[2])
assert(fields.scan(graph, world, shot, {direction = -1})[1].ids[1])
c.x = 100

-- 区域不跟着怪漂移；重数时同区新对象能进来。无对象和无可用站位分开报告。
world.mobs = {mob(9, 1720, 350), mob(10, 1740, 350), mob(11, 1760, 350), mob(40, 1860, 350)}
local drift = fields.scan(graph, world, shot, options)[1]
assert(drift.left ~= first.left and fields.same(first, drift))
local updated = assert(fields.refresh(graph, world, shot, first, options))
assert(updated.count == 4 and updated.ids[40] and updated.left == first.left and updated.right == first.right)
world.mobs = {mob(9, first.right + 1, 350), mob(41, 1700, 435)}
assert(select(2, fields.refresh(graph, world, shot, first, options)) == "empty")
world.mobs = {mob(9, 1720, 350)}
assert(select(2, fields.refresh(graph, world, shot, first, {skip_ids = {[9] = true}})) == "blocked")
world.mobs[1].attack_rect = nil
assert(select(2, fields.refresh(graph, world, shot, first, options)) == "blocked")
assert(#fields.scan(graph, world, shot, options) == 0)

-- 同数先比剩余代价，站在怪群右侧时从右边接战；速度变化不能复用旧时间。
world.mobs = {mob(1, 500, 100), mob(2, 1900, 100)}
c.x = 2600
local near = fields.scan(graph, world, shot, options)[1]
assert(near.ids[2] and near.x > 1900 and near.x < c.x and near.eta == (c.x - near.x) / 125)
assert(range.aim(shot, {x = near.x, y = near.y, magic_origin_is_caster = true}, world.mobs[2]) == "inside")
assert(fields.refresh(graph, world, shot, near, {speed = 250}).eta == near.eta / 2)
c.x = 100
assert(fields.scan(graph, world, shot, options)[1].ids[1])

-- 同一受击框：地面怪跳起和来源不明不能脱离脚下平台，已知飞行怪从角色站位即可打。
local function flyer(id, x, y)
    local m = mob(id, x, y)
    m.can_fly = true
    return m
end
local air = flyer(31, 290, 54)
local jumping = mob(32, 290, 54)
jumping.can_fly = false
local missing = flyer(33, 280, 45)
missing.attack_rect = nil
world.mobs = {air, air, jumping, mob(34, 280, 54), missing, flyer(35, 260, -180)}
local current = assert(fields.scan(graph, world, shot, options)[1])
assert(current.platform == 1 and current.eta == 0 and current.count == 1 and current.ids[31])
assert(#fields.scan(graph, world, shot, {skip_ids = {[31] = true}}) == 0)
world.mobs[#world.mobs + 1] = mob(36, 240, 100)
local mixed = assert(fields.refresh(graph, world, shot, current, options))
assert(mixed.count == 2 and mixed.ids[31] and mixed.ids[36] and fields.covers(graph, world, shot, current, mixed))
world.mobs = {flyer(31, 290, -60)}
assert(not fields.refresh(graph, world, shot, current, options), "do not follow a stale aerial position")
air = flyer(31, 1300, 55)
world.mobs = {air, air}
local distant = assert(fields.scan(graph, world, shot, options)[1])
assert(distant.count == 1 and distant.platform == 1 and distant.y == 100 and distant.x < air.x and distant.eta > 0)
assert(range.aim(shot, {x=distant.x, y=distant.y, magic_origin_is_caster=true}, air) == "inside")
world.mobs = {flyer(31, 450, -640)}
assert(#fields.scan(graph, world, shot, options) == 0, "a valid stance on an unreachable floor is not a field")

-- 空中同一对象可从不同高度接战；每个平台独立评估，不能把同一个落点和耗时套在两层上。
world.mobs = {flyer(31, 1500, 370)}
local levels = fields.scan(graph, world, shot, options)
assert(#levels == 2 and levels[1].platform ~= levels[2].platform)
for _, level in ipairs(levels) do
    assert(level.count == 1 and level.ids[31] and level.eta > 0)
    assert(terrain.platform_at(graph, level.x, level.y, 12) == level.platform)
    assert(fields.refresh(graph, world, shot, level, options).eta == level.eta)
end

-- 刷怪记录只用于探路，按脚点投影，过滤已访问和不可达位置。
world.mobs = {}
local spawns = {{x = 600, y = -600}, {x = 1450, y = 306}, {x = 1500, y = 415, foothold = 102}, {x = 700, y = 100}}
local visited = {}
assert(#fields.scan(graph, world, shot, options) == 0)
assert(fields.scout(graph, world, spawns, visited, options).platform == 1)
visited[1] = true
local next_spawn = assert(fields.scout(graph, world, spawns, visited, options))
assert(next_spawn.platform == 2 and next_spawn.x == 1450 and next_spawn.y == 350)
visited[2] = true
assert(not fields.scout(graph, world, spawns, visited, options))
assert(not fields.scout(graph, world, spawns, {[1] = true}, {blocked = {["1:2"] = true}}))
-- 挂接已核验的同图传送门后，原来不可达的平台可经捷径到达；限制这条边时重新计算。
graph.shortcuts = {{kind = "portal", source_index = 1, shortcut_id = "test", from = 1, to = 3, x = 225, y = 100,
    destination = 475, target_y = -600, activation = "up", name = "a", target_name = "b", trigger_cost = 0.5}}
local portal = assert(fields.scout(graph, world, spawns, visited, options))
assert(portal.platform == 3 and portal.eta == 2.5)
assert(not fields.scout(graph, world, spawns, visited, {blocked = {["1:3:portal"] = true}}))
assert(fields.scout(graph, world, spawns, visited, options).eta == 2.5)

-- 落脚点本身正好是高空目标的狭窄出手窗口，不需要从入口再多走一步。
local short = dofile("bot/test/fixtures/synthetic.lua").navigation
short.terrain_right, short.platforms, short.walls, short.ropes = 280, {}, {}, {}
for i, y in ipairs({100, -300}) do
    short.platforms[i] = {index=i, left=0, right=280, open_left=false, open_right=false, segments={0,280,y,y}}
end
for kind in pairs(short.candidates) do short.candidates[kind] = {} end
local ledge = assert(require("lib.movement.graph").build({navigation=short, portals={
    {index=0, name="entry", type=1, x=100, y=100, target_map_id=1, target_name="exit"},
    {index=1, name="exit", type=1, x=100, y=-300},
}}, 1))
local high = flyer(77, 390, -381)
high.attack_rect = {left=370, right=410, top=-441, bottom=-396}
world.mobs = {high}
local landing = assert(fields.scan(ledge, world, shot, options)[1])
assert(landing.platform == 2 and landing.x == 100 and landing.y == -300 and landing.eta == 0.2)
assert(#fields.scan(ledge, world, shot, {blocked={["portal:0:1"]=true}}) == 0)

-- 训练场Ⅰ：选场要计入绕到侧面绳子的路程；只有整段绳候选时不能把怪群算作可达。
do
    local movement = require("lib.movement.graph")
    local nav = dofile("bot/test/fixtures/map_104040000.lua")
    local training = assert(movement.build({navigation = nav}, 104040000))
    c.x, c.y = 663, 215
    world.mobs = {mob(1, 850, -85)}
    local direct = assert(fields.scan(training, world, shot, options)[1])
    local detour = {speed = 125, max_jump_height = 77.00625, blocked = {["41:6"] = true}}
    local other = assert(fields.refresh(training, world, shot, direct, detour))
    assert(other.platform == 6 and other.eta > direct.eta)
    local landing = terrain.arrivals(training, detour)(1, c.x)[6][1]
    assert(landing.x == -70 or landing.x == 1280, "enter the upper floor by either side rope")
    detour.blocked["1:2"], detour.blocked["1:5"] = true, true
    assert(#fields.scan(training, world, shot, detour) == 0)
    assert(fields.scan(training, world, shot, options)[1].eta == direct.eta)

    -- 左侧通路被封时，不能凭相邻的绳子把上层落点算作可达。
    local chain = dofile("bot/test/fixtures/map_103030100.lua")
    local blocked = {blocked = {["1:15"] = true, ["15:2"] = true, ["2:3"] = true}}
    local graph = assert(movement.build(chain, chain.map_id))
    assert(terrain.arrivals(graph, options)(1, 1267)[3])
    assert(not terrain.arrivals(graph, blocked)(1, 1267)[3])
end

-- 真实地形：P69 到 P33 跨多平台，P67 怪也能从 P69 的边缘接战。
local real = assert(terrain.build(dofile("bot/test/fixtures/map_100030000.lua").navigation))
c.x, c.y = -3850, -505
world.mobs = {mob(1, -947, -865), mob(2, -1347, -865), mob(3, -3800, -505), mob(4, -3100, -565)}
local candidates = fields.scan(real, world, shot, options)
local far = assert(on_platform(candidates, 33))
assert(far.count == 2 and far.eta > 0)
assert(candidates[1].platform == 69 and candidates[1].eta == 0)
local cross = on_platform(candidates, 67)
assert(cross.platform == 67 and terrain.platform_at(real, cross.x, cross.y, 12) == 69)
assert(terrain.plan(real, 69, terrain.platform_at(real, far.x, far.y, 12), options))

-- 同区两个投射候选允许原版任选；行走中进入射程即可接战。
c.x, c.y, c.job = 100, 100, 400
c.attack_profile = {family = "swordOL", weapon_id = 1472061, action_set = 7, move_action = 4, actions = actions.swordOL}
c.skills = {[4001344] = {level = 16, resource = {mpCon = 14, damage = 130, bulletCount = 2}}}
local projectile = assert(skills.choose(c, {status = "ok", checksums_valid = true,
    equipped = {{slot = -11, item_id = 1472061}}, items = {{item_id = 2070015, quantity = 50}}}))
world.mobs = {mob(1, 270, 100), mob(2, 280, 100)}
local ranged = fields.scan(graph, world, projectile, options)[1]
assert(ranged.eta == 0 and ranged.count == 2 and not projectile.interchangeable)
c.attack_profile.move_action = 2
assert(fields.refresh(graph, world, projectile, ranged, options).eta == 0)

-- 同一脚点和方向，在不同区域可被原版选中的对象不变，但允许对象会变。
-- 放宽和收紧选区都要重新判断，不能缓存整次「可攻击」结果。
c.attack_profile.move_action = 4
local probe = {effects = projectile.effects, skill_id = projectile.skill_id, scan_cache = {left = {}, right = {}},
    interchangeable = {[1] = true, [2] = true}}
local function evaluate(target)
    return range.evaluate(probe, c, target, "right", function() return true end, world)
end
assert(evaluate(world.mobs[1]) == "inside")
probe.interchangeable = {[2] = true}
assert(select(2, evaluate(world.mobs[2])) == "projectile_target_varies")
probe.interchangeable[1] = true
assert(evaluate(world.mobs[2]) == "inside")

-- 连续滑窗时缓存与逐个固定区域独立重算的结果一致，下一拍贴身干扰要立即生效。
world.mobs = {mob(1, 300, 100), mob(2, 400, 100), mob(3, 700, 100), mob(4, 800, 100)}
local windows = fields.scan(graph, world, projectile, options)
assert(#windows == 2)
for _, field in ipairs(windows) do
    local fresh = assert(fields.refresh(graph, world, projectile, field, options))
    assert(fresh.count == field.count and fresh.eta == field.eta)
    for id in pairs(fresh.ids) do assert(field.ids[id]) end
end
world.mobs = {mob(1, 270, 100), mob(2, 280, 100), mob(3, 140, 100)}
assert(fields.scan(graph, world, projectile, options)[1].eta > 0)
-- 站位只有一侧可用，蓝蜗牛前的普通蜗牛不能让投射主攻被判整图无解；也不能算两只主攻。
local span = dofile("bot/test/fixtures/synthetic.lua").navigation
span.terrain_left, span.terrain_right, span.walls, span.ropes = 0, 440, {}, {}
span.platforms = {{index=1,left=0,right=440,open_left=false,open_right=false,segments={0,440,100,100}}}
for k in pairs(span.candidates) do span.candidates[k] = {} end
local flat = assert(terrain.build(span))
c.x = 125
c.skills[4000001] = {level = 8}
local thrown = assert(skills.choose(c, {status="ok", checksums_valid=true,
    equipped={{slot=-11,item_id=1472061}},items={{item_id=2070015,quantity=50}}}))
world.mobs = {mob(11,365,100), mob(22,255,100)}
world.mobs[1].template_id, world.mobs[2].template_id = 100101, 100100
local filtered = {types = {[100101]=true}, speed=125, max_jump_height=77}
local target = assert(fields.scan(flat, world, thrown, filtered)[1])
assert(target.count == 1 and target.ids[11] and not target.ids[22] and target.eta == 0)
assert(fields.refresh(flat, world, thrown, target, filtered).eta == 0)
world.mobs[2].x = 398
world.mobs[2].attack_rect = mob(22,398,100).attack_rect
local passed = fields.scan(flat, world, thrown, filtered)[1]
assert(passed and passed.eta == 0 and passed.count == 1 and passed.ids[11] and not passed.ids[22],
    "an incidental mob behind the target must not force a detour or inflate the count")
print("hunt fields ok")
