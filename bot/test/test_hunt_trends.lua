-- 用执行体真实时钟、同一份导航格和主控轮次；可选目录保存给读端复核。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local trends = require("lib.hunt.trends")
local geometry = require("lib.hunt.geometry")
local cells = require("lib.hunt.cells")
local priority = require("lib.hunt.priority")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
local scene = {run_id = "ctrl:1", request_id = "req", map_id = 12, generation = 7, character_id = 1,
    terrain_version = assert(geometry.version(nav)), start = 91, observed_at = 91}
local fact = {session_id = "ctrl", scope = "scene", value = scene}
local actor = {id = 1, hp = 100, max_hp = 100, level = 9, x = 5, y = 100, on_ground = true, experience = 100}
local mob = {object_id = 13, template_id = 90, active = true, x = 95, y = 100}
local world = {ready = true, character = actor, map_id = 12, scene_generation = 7, monsters_complete = true,
    mobs = {mob, {active = true, x = 605, y = 100}, {active = true, x = 605, y = 101}}}
local remote = {status = "ok", map_id = 12, scene_generation = 7, first_seq = 1, last_seq = 0, events = {}}
local game = {character = actor, remote_attacks = remote, scene = {players_complete = true, players = {}}}
local state = {task_id = "task", params = {request_id = "req"}, attacks = 99}
local env = {controller = "ctrl", context = {tick = {}, game = game}, bot_root = arg[1], character = actor,
    read = function(topic) assert(topic == "agent.hunt.scene"); return fact end}
local function step(ms, list)
    env.now, env.real_now = 0, scene.start + ms / 1000 -- active_time 不可作为观测时钟
    scene.observed_at = env.real_now
    return trends.sample(state, env, world, list or {mob}, nav)
end
local function first(graph)
    assert(#graph.encounter == 1 and graph.encounter[1].samples == 1 and graph.encounter[1].observed_ms == 0)
    assert(graph.encounter[1].hp_down_observed == nil and graph.encounter[1].exp_received == nil)
    assert(graph.targets[1].direction == "unknown" and #graph.targets[1].points == 1)
end
first(step(0))
assert(not step(20))
for ms = 50, 350, 50 do
    mob.x = 95 - ms / 10
    if ms == 50 then actor.hp = 70 end
    if ms == 100 then actor.hp, actor.experience = 90, 107 end
    step(ms)
end
-- 广播在 240/290ms 收到；以收到时间分桶，不能把两条都记到 400ms。
remote.last_seq = 2
remote.events = {{seq = 1, parsed = true, character_id = 2, age_ms = 160},
    {seq = 2, parsed = true, character_id = 2, age_ms = 110}}
mob.x = 55
local g = assert(step(400))
local t, e = g.targets[1], g.encounter[1]
assert(g.last_sample_ms == 400 and g.bin_ms == 250 and g.nearby_radius == 600)
assert(t.direction == "approaching" and math.abs(t.closing_speed - 100) < 0.01)
assert(t.points[1].samples == 5 and t.points[1].x == 85 and t.points[1].relative_dx == 80)
assert(t.points[1].distance == 80 and t.points[2].samples == 4 and t.points[2].at_ms == 250)
assert(e.nearby_count == 2 and e.hp_down_observed == 30 and e.hp_up_observed == 20 and e.exp_received == 7)
assert(e.hp_observed_ms == 200 and e.exp_observed_ms == 200 and e.observed_ms == 200)
assert(e.actor_cell_id == cells.at(cells.grid(nav), 1, actor.x).id and t.points[1].cell_id == nil)
assert(e.remote_attacks == 1 and e.remote_observed_ms == 250 and g.encounter[2].remote_attacks == 1)
assert(not e.attacks and not e.hp_potions_used and not t.hp_down_observed and not t.exp_received)
assert(g.exp_source == "unknown" and g.player_context.other_players == "none")
if arg[1] then
    assert(trends.publish(state, env, g, priority.rank(g, 400)))
    assert(not trends.publish(state, env, g, priority.rank(g, 400)))
    local file = assert(io.open(arg[1] .. "/hunt-trends.json", "rb"))
    local data = file:read("a")
    file:close()
    for _, value in ipairs({'"schema":"beidou-hunt-maps/v1"', '"run_id":"ctrl:1"', '"request_id":"req"',
        '"ranking":', '"trends":', '"last_sample_ms":400', '"remote_attacks":1'}) do
        assert(data:find(value, 1, true))
    end
end
remote.first_seq, remote.last_seq, remote.events = 5, 4, {} -- 缺序号，不补零
for ms = 450, 600, 50 do
    mob.x = 95
    actor.level, actor.experience = 10, 1
    step(ms)
end
g = assert(step(650))
assert(g.targets[1].direction == "receding" and g.targets[1].closing_speed < 0)
assert(g.encounter[3].remote_attacks == nil and g.encounter[2].exp_observed_ms == 200)
for ms = 700, 2850, 50 do step(ms) end
g = assert(step(2900))
assert(#g.encounter == 8 and #g.targets[1].points == 8 and g.to_ms - g.from_ms <= 2000)
assert(g.targets[1].direction == "stationary" and g.targets[1].points[8].cell_id)
assert(g.encounter[8].remote_attacks == 0 and g.encounter[8].exp_received == 0)
local absent, continuing = step(2910, {})
assert(not absent and not continuing)
g = assert(step(2950))
assert(g.targets[1].direction == "unknown" and #g.targets[1].points == 1 and #g.encounter == 8)
mob.template_id = 91
assert(step(3000).targets[1].points[1].samples == 1)
actor.hp = 60
first(step(3300)) -- 时钟断档
world.monsters_complete = false
assert(not step(3320))
world.monsters_complete = true
first(step(3350))
scene.generation, world.scene_generation = 8, 8
first(step(3400)) -- 同图重进
scene.run_id = "ctrl:2"
first(step(3450))
scene.request_id, state.params.request_id = "new", "new"
first(step(3500))
game.scene.players = {{character_id = 2}}
first(step(3550))
actor.party = {status = "joined", generation = 2, id = 51, member_ids = {1, 2}}
g = assert(step(3600))
first(g)
assert(g.player_context.party_relation == "teammate" and g.player_context.exp_sharing == "unknown")
fact.session_id = "previous-controller"
g = assert(step(3650))
first(g)
assert(not trends.publish(state, env, g, priority.rank(g, g.last_sample_ms)))
fact.session_id = "ctrl"
first(step(3700))
first(step(3680)) -- 时钟倒退
trends.reset(state)
local points
for i = 0, 30 do
    g = step(math.floor(i * 1000 / 30))
    if g then points = g.targets[1].points end
end
-- 30Hz 执行体上的第一秒应有约 20 个真实样本，不能每次简单等待至少 50ms。
local samples = 0
for _, p in ipairs(points) do if p.at_ms < 1000 then samples = samples + p.samples end end
assert(samples == 20)

-- 恰在换桶时跨格：增量属于场景，不能把上个站位的区间记作新格压力。
trends.reset(state)
for ms = 0, 200, 50 do step(ms) end
actor.x, actor.hp = 40, 30
for ms = 250, 350, 50 do step(ms) end
g = assert(step(400))
assert(g.encounter[1].actor_cell_id and not g.encounter[2].actor_cell_id)
assert(g.encounter[2].from_ms == 200 and g.encounter[2].hp_down_observed == 30)
assert(g.encounter[1].observed_ms + g.encounter[2].observed_ms == g.to_ms - g.from_ms)
-- 中途不可读不能靠后续恢复补算；同一次 HP 上升也不能证明用药。
actor.experience, actor.hp = nil, nil
step(425)
actor.experience, actor.hp = 200, 100
for ms = 450, 600, 50 do step(ms) end
g = assert(step(650))
assert(g.encounter[2].exp_received == 0 and g.encounter[2].hp_up_observed == 0)
assert(g.encounter[2].exp_observed_ms == 200 and g.encounter[2].hp_observed_ms == 200)
-- 候选超预算时不保留部分排序；恢复后从单点重新开始。
local crowded = {}
for i = 1, 33 do crowded[i] = {object_id = i, x = i, y = 100} end
local result, keep = step(700, crowded)
assert(not result and not keep)
first(step(750))
-- 相对距离也会因本人移动缩短；怪物的绝对位置不得随之改变。
trends.reset(state)
for ms = 0, 350, 50 do
    actor.x = 10 + ms / 10
    step(ms)
end
actor.x = 50
g = assert(step(400))
t = g.targets[1]
assert(t.direction == "approaching" and t.points[1].x == t.points[2].x)
assert(g.encounter[1].actor_x < g.encounter[2].actor_x)
-- 抖动的时钟也不能让第一笔差量或目标轨迹越过 2 秒边界。
for i = 1, 180 do
    g = step(400 + i * 47)
    if g then
        assert(g.to_ms - g.from_ms <= 2000 and #g.encounter <= 8)
        assert(g.targets[1].points[1].at_ms == g.encounter[1].at_ms)
    end
end
-- x=100 处上下平台分别为 y=80/100。等距时只保留轨迹，不能把角色和怪物都吸到第一层。
trends.reset(state)
actor.x, actor.y, mob.x, mob.y = 100, 90, 100, 90
g = assert(step(0))
assert(not g.encounter[1].actor_cell_id and not g.targets[1].points[1].cell_id)
assert(g.targets[1].points[1].distance == 0)
actor.y, mob.y = 91, 89
for ms = 50, 350, 50 do step(ms) end
g = assert(step(400))
assert(not g.encounter[1].actor_cell_id and not g.targets[1].points[1].cell_id)
local grid = cells.grid(nav)
assert(g.encounter[2].actor_cell_id == cells.at(grid, 1, 100).id)
assert(g.targets[1].points[2].cell_id == cells.at(grid, 2, 100).id)
print("hunt trends ok")
