package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local band = require("lib.hunt.band")
local fields = require("lib.hunt.fields")
local skills = require("lib.combat.skills")
local terrain = require("lib.terrain")

local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.terrain_right, nav.platforms, nav.ropes, nav.walls = 1980, {}, {}, {}
for k in pairs(nav.candidates) do nav.candidates[k] = {} end
for i, y in ipairs({100, 350, -600}) do
    nav.platforms[i] = {index = i, left = 0, right = 1980, open_left = true, open_right = true,
        segments = {0, 1980, y, y}}
end
local graph = assert(terrain.build(nav))
local c = {id = 7, x = 800, y = 100, hp = 100, max_hp = 100, on_ground = true, magic_origin_is_caster = true,
    job = 230, mp = 60, skills_complete = true, skills = {[2001005] = {level = 20, resource = {mpCon = 20, mad = 40}},
        [2301004] = {level = 20, resource = {mpCon = 24}}}}
local shot = assert(skills.choose(c))
local world = {character = c, mobs = {}, monsters_complete = true, map_id = 1, scene_generation = 8, ready = true}
c.party = {status = "joined", id = 42, generation = 6, member_ids = {7, 8}}
local function mob(id, x, y)
    y = y or 100
    return {object_id = id, template_id = 10, x = x, y = y,
        attack_rect = {left = x-15, right = x+15, top = y-40, bottom = y}}
end
local function assignment(seq, left, right)
    return {goal_id = "goal", request_id = "hunt", map_id = 1, scene_generation = 8, scope_seq = seq, revision = seq,
        character_id = 7, party_id = 42, party_generation = 6, participants = "7,8",
        phase = "active", deadline = 100, terrain_left = 0, x_min = left, x_max = right,
        x_max_inclusive = right == 1980, assist_px = 20}
end
local left, right = assignment(2, 0, 990), assignment(4, 990, 1980)
-- 两处原地可打、同分同耗时。只在没有硬区、风险或收益差时才可参考同场队友。
world.mobs = {mob(1, 550), mob(2, 1050)}
local peer = {x = 1050, y = 100}
local options = {best_only = true, target_scope = "primary", peer = peer}
assert(fields.scan(graph, world, shot, {best_only = true})[1].left == 350)
assert(fields.scan(graph, world, shot, options)[1].left == 850)
options.band = left
assert(fields.scan(graph, world, shot, options)[1].left == 350)
options.band = nil
world.mobs[3] = mob(3, 550)
assert(fields.scan(graph, world, shot, options)[1].left == 350)
local function scan(a, scope)
    return fields.scan(graph, world, shot, {band = a, target_scope = scope})[1]
end

-- 主区无缝，切点归右。两端各自读到 992、975 时，都可以从本区补打。
for _, x in ipairs({970, 975, 989, 990, 992, 1009, 1010}) do
    world.mobs = {mob(1, x)}
    for i, a in ipairs({left, right}) do
        c.x = i == 1 and 800 or 1180
        local primary, edge = scan(a, "primary"), scan(a, "edge")
        assert((primary ~= nil) == ((i == 1) == (x < 990)))
        assert((edge ~= nil) == (not primary and x < 1010))
        if primary or edge then assert(band.inside(a, (primary or edge).x)) end
    end
end
c.x, world.mobs = 1980, {mob(1, 1980)}
assert(scan(right, "primary").right == 1980)
c.x, world.mobs = 120, {mob(1, 970), mob(2, 990), mob(3, 993), mob(4, 1010)}
local home, edge = scan(left, "primary"), scan(left, "edge")
assert(home.count == 1 and home.right == 989 and edge.count == 2 and edge.left == 990 and edge.right == 1009)
assert(edge.eta > 0 and edge.x < 990 and #fields.members(graph, world, edge) == 2)
local fly = mob(2, 991, 64)
fly.can_fly = true
world.mobs = {fly}
assert(fields.refresh(graph, world, shot, edge, {band = left}).count == 1)
fly.x = 1010 -- 受击框仍跨线，按脚点撤下。
assert(not fields.refresh(graph, world, shot, edge, {band = left}) and not scan(left, "edge"))
local middle = assignment(6, 900, 1100)
c.x, world.mobs = 1000, {mob(1, 899), mob(2, 1101)}
assert(scan(middle, "edge").count == 1)
local spawns = {{x = 990, y = 350}, {x = 300, y = 350}, {x = 400, y = -600}}
assert(fields.scout(graph, world, spawns, {}, {band = left}).x == 300)
assert(not fields.scout(graph, world, spawns, {}, {band = left, blocked = {["1:2"] = true}}))
assert(band.inside(left, fields.entry(graph, world, {band = left}).x))

-- 相同 X 的上下层只有指定层允许接战、选站位和探路。临时禁边也参与本端判定。
local scope = {platforms = "2:200:900", terrain_version = require("lib.hunt.geometry").version(nav)}
assert(band.bind(scope, nav))
c.x, c.y = 300, 100
world.mobs = {mob(1, 300, 100), mob(2, 450, 350), mob(3, 901, 350)}
assert(not fields.reachable(graph, c, {band = scope, blocked = {["1:2"] = true}}))
assert(fields.scout(graph, world, spawns, {}, {band = scope}).x == 300)
assert(not fields.scout(graph, world, {{x=300,y=100}, {x=901,y=350}}, {}, {band = scope}))
assert(not scan(scope, "edge"))
local only = scan(scope, "primary")
assert(only.count == 1 and only.ids[2] and only.platform == 2 and only.y == 350)
