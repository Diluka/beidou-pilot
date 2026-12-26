-- 真实主控、状态管理器、B1/B2 文件和调度读取。替身只提供原生现场、会话、时钟与 shared。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local manager = require("lib.agent.manager")
local coordination = require("lib.agent.coordination")
local condition = require("lib.agent.condition")
local config = require("lib.config")
local mailbox = require("lib.io")
local protocol = require("lib.agent.protocol")
local opportunity = require("lib.hunt.opportunity")
local world = require("lib.world")
local root = assert(arg[1])
local function write(name, text)
    local out = assert(io.open(root .. "/" .. name, "wb"))
    assert(out:write(text))
    assert(out:close())
end
write("skills.tsv", "2\t2\t0\n2301002\t30\tmpCon=24\n2301004\t20\tmpCon=20\ttime=200\tpdd=20\tmdd=20\tacc=20\teva=20\n")
write("supply.tsv", "2\t2120000\t1\t0\n2000001\t100\t0\t150\t0\t0\t0\n")
local graph = {terrain_left = 0, terrain_right = 1600, platforms = {}, walls = {}, ropes = {}, model = {stand_height = 8},
    candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}}}
for i, y in ipairs({10, 100}) do
    graph.platforms[i] = {index = i, left = 0, right = 1600, segments = {0, 1600, y, y}}
end
local c = {id = 29, job = 231, level = 80, hp = 1000, max_hp = 1000, mp = 500, max_mp = 500, x = 100, y = 10,
    on_ground = true, on_rope = false, action_idle = true, buffs = {}, buffs_status = "ok", skills_complete = true,
    skills = {}, party = {status = "joined", id = 80, generation = 1, member_ids = {29, 30}}}
local p = {character_id = 30, x = 750, y = 100, report_x = 770, hp = 500, activity = "idle", mp = 500}
local scene = {players_complete = true, players = {p}, monsters_complete = true, monsters = {}}
local facts, sessions, state = {}, {}, manager.new()
local tick = {script_id = ("a"):rep(32), time = 10, index = 1, control_release_pending = false,
    session_status = function(id) return sessions[id] end}
os.time = function() return 1800000000 + math.floor(tick.time) end
local ctx = {state = {agent_manager = state, bot_root = root}, tick = tick, plugin_root = "bot", plugin_package_root = "bot",
    condition_catalog = root .. "/skills.tsv", supply_catalog = root .. "/supply.tsv",
    game = {character = c, world = {ready = true, map_id = 101, scene_generation = 4}, scene = scene,
        inventory = {status = "ok", checksums_valid = true, items = {}, equipped = {}},
        player = {status = function() return {slots = {attack = {}, item = {}, transaction = {}}} end}},
    scene = {terrain = {status = "available", navigation = graph}}, events = {publish = function() end},
    plugins = {start = function(id) sessions[id] = {status = "running", control_released = true}; return id end},
    shared = {read = function(k) return facts[k] end, publish = function(k, value, ttl, scope)
        if k == opportunity.TOPIC then
            assert(scope == "scene" and ttl > 0 and ttl <= 2500 and protocol.flat(value) and #mailbox.encode(value) <= 1024)
        end
        facts[k] = {session_id = tick.script_id, scope = scope, value = value}
        return true
    end}}
local function settings(extra)
    write("config.conf", "target_job=232\nmanage_rewards=0\nmanage_coordination=1\nmanage_buffs=1\n" .. (extra or ""))
    ctx.state.management = config.refresh(root)
end
settings()
local request = {kind = "hunt", request_id = "hunt-a", character_id = c.id, map_id = 101, scene_generation = 4, hp_floor = 0.3}
state.active_request, state.hunt = request, {request_id = request.request_id, phase = "fight"}
state.targets, state.targets_at, state.targets_map, state.targets_generation, state.observed_graph = {}, math.huge, 101, 4, graph
assert(manager.step(ctx, state))
local scheduler = state.sessions["agent:scheduler"].session_id
local goal = {id = scheduler .. ":g1", spec = request, runtime = {graph = graph}}
local function feedback(topic, owner, value)
    value.request_id, value.goal_id, value.map_id, value.scene_generation = request.request_id, goal.id, 101, 4
    facts[topic] = {session_id = owner, value = value}
    return value
end
feedback("agent.goal.status", scheduler, {state = "active"})
local order = feedback("agent.combat.directive", scheduler, {phase = "wait", version = 1})
for _, role in ipairs({"movement", "combat"}) do
    local task = scheduler .. role
    order[role .. "_id"] = task
    feedback(protocol.task_topic(role), scheduler, {task_id = task, hunt = true})
    feedback(protocol.state_topic(role), state.sessions["agent:" .. role].session_id, {task_id = task, hunt_version = 1})
end
local env = {controller = tick.script_id, read = ctx.shared.read, character = c, players = function() return scene end}
local function read(delay)
    env.real_now = tick.time + (delay or 0)
    return opportunity.read(goal, env, world.observe(ctx))
end
local function publish(options)
    options = options or {}
    tick.time, tick.index = tick.time + (options.delta or 1), tick.index + 1
    local sample = ctx.state.coordination
    local stamp = 1800000000000 + math.floor(tick.time * 1000) - 100
    local base = ("v1 %s 29 101 4 80 1 %d %d\n"):format(tick.script_id, sample.sample_seq, stamp + 2500)
    local support, field = base, base
    for _, player in ipairs(scene.players) do
        local id = player.character_id
        local key = ("%d mate%d 2 3 %d %d %d "):format(id, id, options.seq or sample.sample_seq + 25, stamp, stamp + 2500)
        support = support .. ("peer %s%d %d %s %d 1000 %d 500 %s%s\n"):format(key, player.report_x, player.y,
            player.activity, player.hp, player.mp, player.states or "0", player.pressure and " pressure" or "")
        field = field .. ("field %s%s 1 2 %s\n"):format(key, sample.terrain_version, player.data or "-")
    end
    write("support.conf", options.withdraw and "" or support)
    write("battlefield.conf", options.no_field and "" or field)
    if options.manager then
        assert(manager.step(ctx, state))
        return read()
    end
    local w = world.observe(ctx)
    if options.condition then condition.step(state.condition, ctx, state, w) end
    coordination.step(ctx, state, w, tick.time)
    assert(mailbox.publish(ctx, w, tick.time, "agent"))
    return read()
end

local learned = {["2301002"] = {level = 30}, ["2301004"] = {level = 20}}
c.skills = learned
local rows = assert(publish({manager = true, delta = 0.1}))
local row = rows[1]
assert(#rows == 1 and row.id == p.character_id and row.x == p.x and row.y == p.y and not row.active and row.platform == 2)
local bless = row.offers[1]
assert(#row.offers == 1, "不能为队友缺血预排追人落点")
assert(bless.kind == "attribute" and bless.mp == 20 and bless.skill_id == 2301004)
assert(bless.min_x == 470 and bless.max_x == 1050 and bless.min_y == -100 and bless.max_y == 300)
assert(read(0.25)[1].offers[1].remaining_ms == bless.remaining_ms - 250 and not read(2.5))
-- 不把能打到的怪群窗口等同于治疗框；只在双执行体确认同一指令时报告。
do
    local w = world.observe(ctx)
    local function plan()
        coordination.step(ctx,state,w,tick.time)
        local _,_,intent=require("lib.hunt.battlefield").observe(ctx,w,ctx.state.coordination,root,{},graph,os.time()*1000)
        return intent
    end
    order.phase,order.platform,order.region_left,order.region_right="fight",1,180,580
    order.region_top,order.region_bottom=-110,130
    assert(not plan())
    order.region_left,order.region_right=0,270
    assert(plan().heal==1)
    order.version=2
    assert(not plan())
    order.phase,order.version="wait",1
    assert(not plan())
end
local fact = facts[opportunity.TOPIC]
for key, value in pairs({session_id = "other", scope = "role"}) do
    local old = fact[key]; fact[key] = value; assert(not read()); fact[key] = old
end
for key, value in pairs({party_id = 1, party_generation = 2, scene_generation = 9, map_id = 99,
    character_id = 88, request_id = "old", goal_id = "old"}) do
    local old = fact.value[key]; fact.value[key] = value; assert(not read()); fact.value[key] = old
end
p.x = 170
assert(not read(), "自报与本端选框只在边界相接")
p.x = 750
scene.players_complete = false
assert(not read())
scene.players_complete = true
assert(not read() and publish())
scene.players = {}
assert(not read())
scene.players = {p}
assert(not read() and publish(), "重入不能恢复旧样本")
assert(not publish({withdraw = true}) and facts[opportunity.TOPIC].value.withdrawn)
assert(not publish({seq = 1}), "B2 已淘汰的旧序号不回填")
row = publish({no_field = true})[1]
assert(not row.platform and not row.active and #row.offers == 1, "单独 B1 提供支援但不假设同层")
-- 秒内新事实优先。限制只影响对应分支，不能继续依赖旧实学、成本或强度。
for _, stat in ipairs({"SEAL", "STUN", "MONSTER_RIDING"}) do
    c.buffs = {{stat = stat, disease = stat ~= "MONSTER_RIDING"}}
    assert(not read(), stat)
end
c.buffs = {{stat = "ZOMBIFY", disease = true}}
assert(read()[1].offers[1].kind == "attribute")
c.buffs = {{stat = "WDEF", value = 30}}
assert(not read())
c.buffs, c.skills = {}, {}
assert(not read())
c.skills = {["2301002"] = learned["2301002"]}
assert(not publish())
p.activity, p.pressure = "hunt", true
assert(not publish(), "即使有求助也不改变远处选场和走位")
p.activity, p.pressure = "idle", nil
c.skills = {["2301004"] = learned["2301004"]}
for _, stat in ipairs({"WDEF", "MDEF", "ACC", "AVOID"}) do
    c.buffs[#c.buffs + 1] = {stat = stat, value = 20, buff_id = 2301004, remaining_ms = 60000}
end
local ttl = publish()[1].offers[1].remaining_ms
tick.time, tick.index = tick.time + 0.5, tick.index + 1
assert(manager.step(ctx, state))
assert(read()[1].offers[1].remaining_ms == ttl - 500, "行动前重读同份报告不续期、不提前撤回")
for _, change in ipairs({"withdraw", "stronger"}) do
    p.hp = 500
    assert(publish()[1].offers[1].remaining_ms > 1000)
    local seq = ctx.state.coordination.sample_seq
    if change == "stronger" then p.states = "WDEF,0,40,1,30000" end
    assert(not publish({manager = true, delta = 0.55, withdraw = change == "withdraw"}))
    assert(ctx.state.coordination.sample_seq == seq and facts[opportunity.TOPIC].value.withdrawn,
        "行动前已读到撤回或属性冲突，未到发布周期也须撤销，不能靠强制读盘")
    if change == "withdraw" then assert(not publish(), "撤回后旧 ACK 不能恢复") end
end
c.skills = learned
p.states = nil
p.hp = 1000
assert(publish()[1].offers[1].kind == "attribute")
p.states = "WDEF,0,20,1,30000;MDEF,0,20,1,30000;ACC,0,20,1,30000;AVOID,0,20,1,30000"
assert(not publish(), "满血且已覆盖")
p.states = "WDEF,0,30,1,30000"
assert(not publish(), "任何一项降档都不能用其他收益抵消")
p.states, c.buffs = nil, {{stat = "WDEF", value = 30}}
assert(not publish())
p.hp = 700
c.buffs = {{stat = "INFINITY", remaining_ms = 200}}
assert(publish()[1].offers[1].remaining_ms == 200 and not read(0.21))
c.buffs = {}
assert(not read(), "实际减免已消失")
c.buffs = {{stat = "SEAL", disease = true}}
assert(not publish())
c.buffs = {}
c.mp = 19
assert(not publish())
c.mp, c.skills = 500, {}
assert(not publish())
c.skills = learned
state.condition.cooldown[2301002] = tick.time + 5
state.condition.unknown[1] = {effects = {WDEF = 1}}
assert(not publish())
state.condition.cooldown, state.condition.unknown = {}, {}
assert(publish())
settings("manage_buffs=0\n")
assert(not publish({delta = 0.1}), "关授权不等下一秒")
settings()
local other = {character_id = 8, x = 500, y = 100, report_x = 500, activity = "hunt", data = "2,12,1", hp = 400,
    mp = 500, states = "WDEF,0,40,1,30000"}
c.party.member_ids[3], scene.players[2] = 8, other
rows = publish()
assert(#rows == 1 and rows[1].id == 8 and rows[1].active)
assert(#rows[1].offers == 0, "另一名可见成员更强，不能据此引导群体降档")
other.hp = 1000
rows = publish()
assert(rows[1].active and #rows[1].offers == 0, "重复风险可以独立于支援收益存在")
other.hp = 400
assert(publish())
other.y = 10
assert(not read())
other.y, other.data = 100, "1,12,1"
assert(not publish(), "队友站位与怪物观察不同层")
other.states = nil
for i = 3, 5 do
    local id = 2000000000 + i
    c.party.member_ids[i + 1] = id
    scene.players[i] = {character_id = id, x = 760, y = 100, report_x = 770, hp = 400, mp = 500,
        activity = "hunt", data = "2,12,1"}
end
rows = publish()
assert(#rows == 5 and rows[5].id == 2000000005 and #rows[5].offers == 1 and rows[5].active)

-- 不靠角色职业；两次由本端实际回升与相邻队友报告的扣蓝配对。
c.party.member_ids, scene.players = {29, 30}, {p}
c.skills, c.hp, c.x, c.y, p.activity, p.hp = {}, 650, 730, 100, "hunt", 1000
for i = 0, 6 do
    if i == 1 or i == 6 then c.hp, p.mp = c.hp + 100, p.mp - 24 end
    ctx.state.force_publish = true
    rows = publish({delta = 0.25, condition = true})
    if i < 6 then assert(not rows, "一次实收不足以预期下一次") end
end
assert(state.condition.assistance.period and rows and rows[1].offers[1].kind == "incoming")
assert(rows[1].offers[1].min_x == 520 and rows[1].offers[1].mp == nil)
c.buffs = {{stat = "POISON", disease = true}}
assert(not read())
c.buffs = {}
c.hp = c.max_hp
assert(not read())
c.hp = 850
settings("manage_coordination=0\n")
assert(not publish() and facts[opportunity.TOPIC].value.withdrawn)
print("opportunity: ok")
