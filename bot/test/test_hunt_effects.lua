-- 走普通 Hunt 的指令、世界投影和技能槽；只有现场、共享事实和输入为离线替身。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local protocol = require("lib.agent.protocol")
local executor = require("lib.combat.executor")
local world = require("lib.world")
local range = require("lib.hunt_range")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.platforms = {{index = 1, left = 0, right = 300, segments = {0, 300, 100, 100}}}
nav.walls, nav.ropes = {}, {}

-- TSV 只提供技能等级属性；怪物亡灵标记由当前场景提供。
local heal, claw = 2301002, 2001005
local ghost, normal = 3230101, 100101
local path = os.tmpname()
local cleanup <close> = setmetatable({}, {__close = function() assert(os.remove(path)) end})
local file = assert(io.open(path, "wb"))
assert(file:write("1\t2\n2301002\t30\tmpCon=24\n2001005\t20\tmpCon=20\tmad=40\n"))
assert(file:close())

local function mob(id, template, x, undead)
    return {object_id = id, template_id = template, x = x, y = 100, active = true, undead = undead,
        hp_source = "server_mob_hp", hp_sequence = 1, hp_percent = 100,
        attack_rect = {left = x - 16, right = x + 16, top = 70, bottom = 100}}
end

local function setup()
    local c = {id = 7, job = 231, x = 20, y = 100, hp = 1028, max_hp = 1028, mp = 500, max_mp = 500,
        on_ground = true, on_rope = false, action_idle = true, magic_origin_is_caster = true,
        party = {status = "none"}, buffs_status = "ok", buffs = {}, skills_complete = true, skills = {
            ["2301002"] = {level = 30, resource = {mpCon = 24, mobCount = 6}},
            ["2001005"] = {level = 20, resource = {mpCon = 20, mad = 40, attackCount = 2}},
        }}
    local scene = {players_complete = true, players = {}, monsters_complete = true,
        monsters = {mob(11, ghost, 120, true), mob(12, ghost, 160, true)}}
    local game = {character = c, scene = scene,
        world = {instance_id = "local", map_id = 1, scene_generation = 8, ready = true, facing = "right"},
        inventory = {status = "ok", checksums_valid = true, equipped = {{slot = -11, item_id = 1372016}}, items = {}}}
    local tick = {index = 0, time = 0, script_id = "combat"}
    local ctx = {game = game, tick = tick, state = {}, condition_catalog = path}
    local task = {executor = "combat", task_id = "c1", goal_id = "g1", request_id = "r1", map_id = 1,
        scene_generation = 8, hunt = true, directive_topic = "agent.combat.directive", hp_floor = 0.3}
    local order = {version = 1, goal_id = "g1", request_id = "r1", map_id = 1, scene_generation = 8,
        combat_id = "c1", movement_id = "m1", phase = "fight", platform = 1, mode = "area_continuous",
        region_left = 0, region_right = 300, region_top = 0, region_bottom = 200}
    local facts = {[protocol.task_topic("combat")] = task, [task.directive_topic] = order}
    local e = {context = ctx, character = c, script_id = tick.script_id, task = task, facts = facts,
        scene = scene, aim = range.aim}
    e.observe = function() return world.observe(ctx) end
    e.navigation = function() return nav end
    e.facing = function() return game.world.facing end
    e.attack_terrain = function() return nil end
    e.read = function(topic) if facts[topic] then return {value = facts[topic]} end end
    e.publish = function(topic, value)
        assert(protocol.flat(value))
        facts[topic] = value
        return true
    end
    e.event = function(topic, value)
        if topic == "combat.attack" then e.attack = value end
        if topic == "combat.hit" then e.hit = value end
        return true
    end
    e.player = {skill = function(id)
        if id then e.casts = e.casts + 1 end
        e.held = id
        return true
    end}
    game.player = e.player
    local state = {}
    function e.step(expected)
        tick.index, tick.time = tick.index + 1, tick.time + 0.2
        e.now, e.real_now, e.casts = tick.time, tick.time, 0
        assert(executor.step(state, e))
        local report = facts[protocol.state_topic("combat")]
        assert(e.held == expected and e.casts == (expected and 1 or 0),
            ("tick %d: expected %s, held %s, casts %d"):format(tick.index, expected, e.held, e.casts))
        if expected then assert(report.phase == "engaged" and report.skill_id == expected) end
        return report
    end
    return e
end

-- 只有群体治愈时，选场/走位的候选和实际出手都只能采用现场明确的亡灵。
do
    local e = setup()
    e.character.skills["2001005"] = nil
    e.scene.monsters = {mob(9, normal, 60, false), mob(10, 9999999, 80), mob(11, ghost, 120, true)}
    local view = e.observe()
    local loadout = assert(require("lib.combat.hunt_effects").fallback({}, view, e.task, e.character, path))
    assert(loadout.single.projection_only and #view.mobs == 1 and view.mobs[1].object_id == 11)
    assert(e.step(heal).target_id == 11 and e.attack.coverage == 1)
    e.scene.monsters[3].undead = nil
    e.step()
end

-- 满血时只因两只有效亡灵选择群体治愈；更近的普通怪不能抢占攻击目标。
local e = setup()
local report = e.step(heal)
assert(report.hits == 0 and e.attack.skill_id == heal and e.attack.template_id == ghost)
assert(e.attack.coverage == 2 and e.attack.mp_before == 500 and e.attack.basis == "coverage")
local sent, targets = report.mixed_at, report.mixed_targets
assert(sent == e.real_now and targets:find("11:3230101",1,true) and targets:find("12:3230101",1,true))
local target = e.scene.monsters[report.target_id == 11 and 1 or 2]
assert(target.object_id == report.target_id and e.attack.target_id == report.target_id)
e.character.mp = e.character.mp - 24
e.character.action_idle = false
report = e.step()
assert(report.reason == "posture_busy" and report.hits == 0, "MP consumption is not a hit")
assert(report.mixed_at == sent and report.mixed_targets == targets, "收招不会续期或重选")
target.hp_percent, target.hp_sequence = 75, 2
e.character.action_idle = true
assert(e.step(heal).hits == 1)
target.hp_percent, target.hp_sequence = 50, 4
assert(e.step(heal).hits == 1, "a missing HP update must not count as a hit")

-- 同技能连续续按不是新的按下边沿。中途换掉副目标也不能给上一发换名单或续期。
e = setup()
report = e.step(heal)
local index = report.target_id == 11 and 2 or 1
e.scene.monsters[index] = mob(15, ghost, 155, true)
local held = e.step(heal)
assert(held.mixed_at == report.mixed_at and held.mixed_targets == report.mixed_targets)
e.character.action_idle = false
assert(e.step().mixed_at == report.mixed_at)
e.character.action_idle = true
local fresh = e.step(heal)
assert(fresh.mixed_at == e.real_now and fresh.mixed_targets:find("15:3230101", 1, true))

e = setup()
report = e.step(heal)
local secondary = e.scene.monsters[report.target_id == 11 and 2 or 1]
secondary.hp_percent, secondary.hp_sequence = 32, 2
assert(e.step(heal).hits == 1 and e.hit.target_id == secondary.object_id and e.hit.attribution == "unknown")
assert(e.hit.before == 100 and e.hit.after == 32)

e = setup()
for _ = 1, 5 do e.step(heal) end
assert(e.step(claw).hits == 0, "no observed progress: reconsider the original shot")

e = setup()
table.insert(e.scene.monsters, 1, mob(10, normal, 80, false))
report = e.step(heal)
assert((report.target_id == 11 or report.target_id == 12) and e.attack.template_id == ghost and e.attack.coverage == 2)
-- 同号对象换模板也要重选；只剩一只亡灵，不能把两只普通怪计入群攻。
local replacement = mob(report.target_id, normal, 120, false)
replacement.hp_percent, replacement.hp_sequence = 60, 2
e.scene.monsters[report.target_id == 11 and 2 or 3] = replacement
assert(e.step(claw).hits == 0)
e.scene.monsters = {mob(13, normal, 120, false), mob(14, normal, 160, false)}
e.step(claw)

-- 现场有两只可覆盖的亡灵，但只有一只在本轮主攻列表里。
e = setup()
e.facts[e.task.directive_topic].skip_ids = "12"
report = e.step(claw)
assert(report.count == 1 and report.target_id == 11)
e = setup()
e.scene.monsters[2] = mob(12, 9999999, 160)
e.step(claw)
e = setup()
e.task.skill_id = claw
e.step(claw)
e = setup()
e.character.job, e.character.skills["2301002"] = 221, nil
e.step(claw)

-- 六人同场，近处队友姿态未知，不应连框外四人也扣掉。满血、缺报都不是腾出名额的依据。
e = setup()
e.character.party = {status = "joined", generation = 1, id = 9, member_ids = {7, 8, 9, 10, 11, 12}}
for i = 1, 5 do
    e.scene.players[i] = {character_id = 7 + i, x = i == 1 and 120 or 321, y = 100}
end
assert(e.step(heal).hits == 0)
assert(e.attack.present == 6 and e.attack.coverage == 2 and e.attack.reserved == 2 and e.attack.damage_limit == 4)
-- 贴边或坐标缺失也需预留。只剩一个伤害名额，同覆盖继续双击；占满时也不推断可打。
e.scene.players[2].x, e.scene.players[3].x, e.scene.players[4].y = 320, nil, 300
e.scene.players[4].x = 20
e.step(claw)
e.scene.players[5].x = 80
e.step(claw)
e.scene.players[4].y, e.scene.players[5].x = 301, 321
e.step(heal)
assert(e.attack.reserved == 4 and e.attack.damage_limit == 2)
e.scene.players_complete = false
e.step(claw)
e.scene.players_complete = true
e.scene.players[5].character_id = 8
e.step(claw)

-- 不提供双击：名额耗尽或身份不明必须停手，而非只在同分时输给原攻击。
e = setup()
e.character.skills["2001005"] = nil
e.character.party = {status = "joined", generation = 1, id = 9, member_ids = {7, 8, 9, 10, 11, 12}}
for i = 1, 5 do e.scene.players[i] = {character_id = 7 + i, x = 120, y = 100} end
e.step()
e.scene.players[5].x = 321
e.step(heal)
assert(e.attack.reserved == 5 and e.attack.damage_limit == 1 and e.attack.coverage == 1)
e.scene.players[5].character_id = nil
e.step()
e.scene.players[5].character_id = 12
e.character.party.status = "unknown"
e.step()
e.character.party = {status = "joined", generation = 2, id = 10, member_ids = {7, 12}}
e.step(heal)
assert(e.attack.present == 2 and e.attack.reserved == 1 and e.attack.damage_limit == 5)

-- 每次先占用技能槽，再撤掉前提；不能只清报告、留下旧输入，或同拍先施放再放键。
e = setup()
e.step(heal)
e.character.mp = 23
e.step(claw)
e.character.buffs = {{stat = "SEAL", disease = true}}
assert(e.step().reason == "restricted")
e.character.buffs = {}
e.character.mp = 19
assert(e.step().reason == "mp_insufficient")
e.character.mp = 100
e.step(heal)
e.character.buffs = {{stat = "SEAL", disease = true}}
assert(e.step().reason == "restricted")
e.character.buffs = {}
e.step(heal)
e.character.on_ground = false
assert(e.step().reason == "movement_priority")

e = setup()
e.step(heal)
e.scene.monsters_complete = false
assert(e.step().reason == "monsters_incomplete")
e.scene.monsters_complete = true
for _, m in ipairs(e.scene.monsters) do m.hp_percent, m.hp_sequence = 60, 2 end
assert(e.step(heal).hits == 0, "a gap in observation breaks target identity")
e.scene.monsters = {}
assert(e.step().phase == "area_empty")

e = setup()
e.step(heal)
e.context.game.world.map_id = 2
e.step()
assert(e.receipt.reason == "map_changed")
e = setup()
e.character.skills["2001005"] = nil
e.step(heal)
e.scene.monsters = {mob(11, normal, 120, false)}
e.step()
e.scene.monsters = {mob(12, ghost, 120, true)}
e.step(heal)
e = setup()
e.step(heal)
e.facts[protocol.control_topic("combat")] = {action = "cancel", task_id = e.task.task_id}
e.step()
assert(e.receipt.status == "cancelled")
e.facts[protocol.control_topic("combat")] = nil
e.step()
