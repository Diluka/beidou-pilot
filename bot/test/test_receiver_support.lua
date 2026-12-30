-- 普通 Hunt 无怪时走主控状态维护；只替换时钟、原生现场、会话和输入。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local condition = require("lib.agent.condition")
local protocol = require("lib.agent.protocol")
local world = require("lib.world")
local config = require("lib.config")
local root = assert(arg[1])
local heal, bless, dispel, rage = 2301002, 2301004, 2311001, 1101006
local function write(name, text)
    local file = assert(io.open(root .. "/" .. name, "wb"))
    assert(file:write(text))
    assert(file:close())
end

write("skills.tsv", "1\t3\n2301002\t30\tmpCon=24\n"
    .. "2301004\t20\tmpCon=24\ttime=200\tpdd=20\tmdd=20\tacc=20\teva=20\n"
    .. "2311001\t3\tmpCon=15\tprop=42\n")
write("fighter.tsv", "1\t1\n1101006\t1\tmpCon=12\ttime=46\tpad=3\tpdd=-3\n")
local clock, ctx, state, plan, actor, peer, released, shots, releases
os.time = function() return 1800000000 + math.floor(clock) end

local function setup(id, supply)
    clock, released, shots, releases = 10, true, {}, 0
    write("config.conf", "manage_coordination=1\nmanage_buffs=1\nmanage_potions=1\n")
    config.refresh(root)
    actor = {id = 29, level = 80, job = id == rage and 111 or 231, hp = 900, max_hp = 900, mp = 500, max_mp = 500,
        x = 750, y = -200, on_ground = true, on_rope = false, action_idle = true, magic_origin_is_caster = true,
        skills_complete = true, skills = {}, buffs_status = "ok", buffs = {},
        party = {status = "joined", id = 80, generation = 1, member_ids = {29, 30}}}
    peer = {character_id = 30, x = actor.x + 50, y = actor.y}
    local shared = {}
    ctx = {
        state = {bot_root = root, coordination = {sample_seq = 8}, support_activity = "hunt"},
        condition_catalog = root .. (id == rage and "/fighter.tsv" or "/skills.tsv"),
        supply_catalog = supply,
        tick = {time = clock, index = 0, script_id = "me", control_release_pending = false,
            session_status = function() return {status = "running", control_released = released} end},
        game = {character = actor, world = {ready = true, instance_id = "local", map_id = 101, scene_generation = 4},
            scene = {players_complete = true, players = {peer}, monsters_complete = true, monsters = {}},
            inventory = {status = "ok", checksums_valid = true, items = {},
                equipped = {{slot = -11, item_id = id == rage and 1302000 or 1372016}}},
            player = {
                status = function() return {slots = {attack = {}, item = {}, transaction = {}}} end,
                skill = function(skill)
                    if skill then
                        assert(released and not protocol.active_time(ctx), "技能必须等待执行体放键并独占")
                        shots[#shots + 1] = skill
                    else
                        releases = releases + 1
                    end
                    return true
                end,
            }},
        shared = {
            read = function(k) return shared[k] end,
            publish = function(k, v)
                shared[k] = {value = v}
                return true
            end,
        },
    }
    state = {sessions = {{session_id = "combat"}}, profession = {}, active_request = {
        kind = "hunt", request_id = "hunt-a", character_id = 29, map_id = 101, scene_generation = 4, hp_floor = 0.3}}
    plan = condition.new(ctx, nil, actor.id)
    assert(plan.catalog, plan.report.catalog_error)
    -- 原生技能资源不含 prop 和祝福属性，它们只能来自对应等级的静态目录。
    local learned = {
        [heal] = {level = 30, resource = {mpCon = 24, mobCount = 6}},
        [bless] = {level = 20, resource = {mpCon = 24}},
        [dispel] = {level = 3, resource = {mpCon = 15}},
        [rage] = {level = 1, resource = {mpCon = 12}},
    }
    actor.skills[tostring(id)] = learned[id]
    if id == dispel then actor.skills[tostring(heal)] = learned[heal] end
end

local function report(hp, states, session, other_vitals, max_hp)
    local seq = ctx.state.coordination.sample_seq
    local ms = os.time() * 1000
    local text = ("v1 me 29 101 4 80 1 %d %d\npeer 30 %s 9 3 %d %d %d %d %d hunt %d %d 5 50 %s\n")
        :format(seq, ms + 2400, session or "teammate", seq + 25, ms - 100, ms + 2400, peer.x, peer.y,
            hp, max_hp or 1000, states or "0")
    local other = ctx.game.scene.players[2]
    if other then
        text = text .. ("peer 31 other 7 2 88 %d %d %d %d hunt %s %s\n")
            :format(ms - 100, ms + 2400, other.x, other.y, other_vitals or "500 500 5 50",
                other.states or "WDEF,0,40,2001003,60000")
    end
    write("support.conf", text)
end

local function step(delta)
    clock = clock + (delta or 0.1)
    ctx.tick.time, ctx.tick.index = clock, ctx.tick.index + 1
    return condition.step(plan, ctx, state, world.observe(ctx))
end

local function cast(id)
    assert(step() and not protocol.active_time(ctx) and #shots == 0, "应先申请独占：" .. id)
    assert(step() and #shots == 1 and shots[1] == id, "应提交技能：" .. id)
    assert(plan.report.last.status == "submitted")
    local result = plan.report.support
    assert(result.status == "submitted" and result.target_id == peer.character_id)
    if id == dispel then assert(result.level == 3 and result.chance == 42) end
end

local function skip(reason)
    assert(not step() and protocol.active_time(ctx) and #shots == 0, reason)
end

-- 扣蓝、本人已有状态和同一份队友报告都不能作为施法结果。
local function outcome(hp, states, expected, max_hp)
    actor.mp = actor.mp - actor.skills[tostring(shots[1])].resource.mpCon
    step()
    assert(releases == 1 and protocol.active_time(ctx))
    assert(plan.report.last.status ~= "confirmed")
    assert(not plan.report.support or plan.report.support.status ~= "observed")
    clock = clock + 1.8
    ctx.state.coordination.sample_seq = ctx.state.coordination.sample_seq + 1
    report(hp, states, nil, nil, max_hp)
    step()
    step(1)
    assert(plan.report.support.status == expected, "接收端结果应为 " .. expected)
    assert(plan.report.support.attribution == "unknown" and plan.report.last.status ~= "confirmed")
    assert(#shots == 1 and protocol.active_time(ctx), "等待结果期间不得重复申请支援")
end

setup(heal)
report(350)
released = false
assert(step() and not protocol.active_time(ctx), "无怪且本人满血，队友实读缺血应申请治疗")
assert(step() and #shots == 0)
released = true
assert(step() and shots[1] == heal)
outcome(1000, "0", "observed")
assert(plan.report.support.missing_hp == 650 and plan.report.support.hp_after == 1000)

for _, maximum in ipairs({800, 1600}) do
    setup(heal)
    report(350)
    cast(heal)
    outcome(700, "0", "unknown", maximum)
    local event = plan.report.support
    assert(event.reason == "max_hp_changed" and event.max_hp_before == 1000 and event.changed_max_hp == maximum)
    assert(event.hp_after == 700 and not plan.receiving and plan.cooldown[heal] > clock)
end

-- 先见上限变化、再回到原值。未满一秒仍等新报，但不能把这段变化回证成恢复。
setup(heal)
clock = 10.55
-- 提供上一秒的真实时钟边界，保证 10.9s 的短报晚于本次提交的保守时间上界。
ctx.state.support_second, ctx.state.support_tick = os.time() - 1, 9.95
report(350)
cast(heal)
clock, ctx.state.coordination.sample_seq = 11, 9
report(500, "0", nil, nil, 1600)
step()
assert(plan.receiving and plan.receiving.receivers[30].changed_max_hp == 1600 and plan.report.support.status == "submitted")
clock, ctx.state.coordination.sample_seq = 12, 10
report(700)
step()
assert(plan.report.support.status == "unknown" and plan.report.support.changed_max_hp == 1600)
assert(not plan.receiving and #shots == 1 and protocol.active_time(ctx))

-- 长帧：第一次撤输入时接收端已经回报上限变化，撤输入不能抹掉同一拍的保护冷却。
setup(heal)
report(350)
cast(heal)
clock, ctx.state.coordination.sample_seq = clock + 2, 9
report(700, "0", nil, nil, 1600)
step()
assert(plan.report.support.status == "unknown" and not plan.pending and not plan.receiving)
assert(plan.cooldown[heal] >= clock + 2.5 and protocol.active_time(ctx), "迟到的输入确认覆盖了恢复保护期")
assert(not step(0.6) and #shots == 1 and protocol.active_time(ctx), "不能立即重复施放")
clock, ctx.state.coordination.sample_seq = clock + 2.1, 10
report(700, "0", nil, nil, 1600)
assert(step() and step() and #shots == 2, "保护期结束后依新报告恢复施法")

setup(heal)
report(1000)
skip("无怪、双方满血")

-- 给空档施法一次机会。冷却结束后只见同一缺口，不能把新序号当作新收益。
for _, change in ipairs({"loss", "pressure", "session"}) do
    setup(heal)
    report(400)
    cast(heal)
    outcome(400, "0", "unchanged")
    for _ = 1, 4 do
        clock, ctx.state.coordination.sample_seq = clock + 1, ctx.state.coordination.sample_seq + 1
        report(400)
        assert(not step() and protocol.active_time(ctx) and #shots == 1, "同样的缺口没有观察到净变化")
    end
    assert(clock > plan.cooldown[heal])
    clock, ctx.state.coordination.sample_seq = clock + 1, ctx.state.coordination.sample_seq + 1
    report(change == "loss" and 350 or 400, change == "pressure" and "0 pressure" or "0",
        change == "session" and "new" or nil)
    assert(step() and step() and #shots == 2 and shots[2] == heal, change)
end

-- 地铁实测单人缺 1 HP 也会申请独占。沿用真实主控选择、短租约和输入，仅替换执行体反馈。
local function fighting()
    setup(heal)
    local order = {request_id = "hunt-a", map_id = 101, scene_generation = 4, goal_id = "g", version = 8,
        phase = "fight", combat_id = "c", movement_id = "m"}
    local function fact(topic, session, value)
        state.sessions["agent:" .. session] = {session_id = session}
        ctx.shared.publish(topic, value)
        ctx.shared.read(topic).session_id = session
    end
    fact(require("lib.agent.hunt_order").TOPIC, "scheduler", order)
    local combat = {request_id = "hunt-a", map_id = 101, scene_generation = 4, goal_id = "g", hunt_version = 8,
        task_id = "c", phase = "engaged", target_id = 99}
    fact(protocol.state_topic("combat"), "combat", combat)
    local move = {request_id = "hunt-a", map_id = 101, scene_generation = 4, goal_id = "g", hunt_version = 8,
        task_id = "m", phase = "holding", can_redirect = true}
    fact(protocol.state_topic("movement"), "movement", move)
    ctx.game.scene.monsters = {{object_id = 99, template_id = 2130103, active = true, x = 860, y = -200}}
    report(999)
    return order, combat, move
end

local order, combat, move = fighting()
skip("微量治疗不能为了申请独占先打断交战")
assert(not plan.exclusive and not plan.pending and not plan.receiving)
ctx.state.coordination.sample_seq = 9
report(350)
assert(not step(0.6) and not plan.exclusive, "一个缺口再大也不是对方发出的求助")
report(350, "0 pressure")
assert(step(0.6) and step() and shots[1] == heal and plan.report.support.pressure)
order, combat, move = fighting()
report(350, "0 pressure")
assert(step() and plan.exclusive)
combat.phase = "paused"
ctx.state.coordination.sample_seq = 9
report(350)
skip("交接期间撤销求助，暂停不是新空档")
fighting()
peer.x = actor.x + 301
report(350, "0 pressure")
peer.x = actor.x + 25
skip("本端见到不够，求助者实读也必须入框")
for _, change in ipairs({
    function(o) o.version = 9 end,
    function(o) o.request_id = "previous" end,
    function(_, c) c.scene_generation = 3 end,
    function(_, c) c.phase = "blocked" end,
    function() ctx.game.scene.monsters_complete = false end,
    function(o) o.phase = "paused"; o.reason = "coord_hold" end,
    function() state.sessions["agent:combat"].session_id = "replacement" end,
    function() ctx.shared.read(protocol.state_topic("combat")).value = nil end,
}) do
    change(fighting())
    skip("没看到正在出手，不能据此断定没有战斗机会")
end
order = fighting()
order.phase = "paused"
actor.party.member_ids[3] = 31
ctx.game.scene.players[2] = {character_id = 31, x = 800, y = -200}
report(999, nil, nil, "499 500 5 50")
skip("地铁交接时两人各缺 1 HP，停手不等于有空")
order.phase = "wait"
assert(step(0.6) and step() and shots[1] == heal, "相同缺口下，已确认等待才有空档")
order = fighting()
state.coord = {live = {phase = "hold"}, scope_seq = 2}
ctx.game.scene.monsters = {}
ctx.shared.read(require("lib.agent.hunt_order").TOPIC).value = nil
skip("交接中指令先过期，空场也不能擅自开槽")
order = fighting()
state.coord = {live = {phase = "active"}, scope_seq = 2}
order.phase, order.scope_seq = "wait", 1
skip("旧分区等待不能代表新分区有空")
order.scope_seq = 2
assert(step(0.6) and step() and shots[1] == heal, "当前分区等待可重评")
order = fighting()
order.phase = "wait"
assert(step() and plan.exclusive)
order.phase = "fight"
skip("交还时已有战斗，新动作必须重查")
order = fighting()
order.phase = "paused"
report(350, "0 pressure")
cast(heal)
order, combat, move = fighting()
order.phase, move.phase = "travel", "executing"
skip("正在赶路时不抢微量恢复")
order, combat, move = fighting()
move.phase, move.can_redirect = "executing", false
report(350, "0 pressure")
skip("原移动尚未交还时不申请技能独占")
move.can_redirect = true
assert(step(0.6) and step() and shots[1] == heal)
-- 同一地面空闲帧的移动还未交还。祝福不能占技能槽，也不能挡住独立的魔攻药。
for _, mode in ipairs({"independent", "covered", "disabled", "protected", "urgent", "motion"}) do
    local decision, _, moving = fighting()
    decision.phase, moving.edge_phase = "travel", "settle"
    moving.phase, moving.can_redirect = "executing", false
    actor.skills[tostring(bless)] = {level = 20, resource = {mpCon = 24}}
    if mode == "urgent" then actor.hp = 300 end
    write("config.conf", "manage_coordination=1\nmanage_buffs=1\nmanage_potions=1\nmanage_buff_items="
        .. (mode == "disabled" and "0" or "1") .. "\n")
    config.refresh(root)
    local inventory = ctx.game.inventory.items
    inventory[1] = {inventory_type = 2, item_id = 2002008, quantity = 2, slot = 1} -- 命中 +10，被祝福覆盖
    if mode ~= "covered" then inventory[2] = {inventory_type = 2, item_id = 2002003, quantity = 2, slot = 2} end
    if mode == "motion" then
        inventory[1].item_id, inventory[2] = 2002001, nil
        actor.skills[tostring(bless)] = nil
    end
    inventory[#inventory + 1] = {inventory_type = 2, item_id = 2000001, quantity = 2, slot = 3}
    plan.items = {[2000001] = {req_level = 0, recovery = {hp = 150, mp = 0, hpR = 0, mpR = 0}}}
    local used
    ctx.game.player.status = function() return {slots = {item = {protected = mode == "protected"}}} end
    ctx.game.player.use_item = function(id)
        if id then assert(not used); used = id end
        return true
    end
    if mode == "independent" then
        assert(step() and used == 2002003 and protocol.active_time(ctx), "不得用被锁住的技能挡掉独立物品")
        inventory[2].quantity = 1
        actor.buffs = {{stat = "MATK", value = 10, buff_id = -2002003, remaining_ms = 10000}}
        assert(step() and not step() and plan.report.last.status == "confirmed")
    elseif mode == "urgent" then
        assert(step() and used == 2000001 and protocol.active_time(ctx))
    elseif mode == "motion" then
        skip("已进入起跳准备时不能改变移速")
        moving.edge_phase, moving.can_redirect = "align", true
        assert(not used and step(0.6) and used == 2002001 and protocol.active_time(ctx))
    else
        skip(mode)
        assert(not used)
    end
    assert(not plan.exclusive and #shots == 0)
end
order, combat, move = fighting()
order.scope_seq = 2
move.phase, move.reason, move.scope_seq = "executing", "finishing_edge", 1
skip("分区变化但明确还在收尾，不为支援抢断")
move.reason = nil
report(350, "0 pressure")
assert(step(0.6) and step() and shots[1] == heal, "旧分区行走不能续期")
fighting()
actor.hp = 700
skip("本人和队友都有普通缺口，不能叠加成求助")
fighting()
actor.hp = 500
cast(heal)
fighting()
actor.max_mp, actor.mp = 30, 30
report(350, "0 pressure")
cast(heal)
fighting()
actor.job = 232
actor.buffs = {{stat = "INFINITY", value = 1, remaining_ms = 10000}}
skip("免蓝不免打断，单个最小生命单位不能抢走交战窗口")
ctx.state.coordination.sample_seq = 9
report(900)
assert(not step(0.6) and not plan.exclusive, "免蓝也有停手成本")
fighting()
actor.party.member_ids[3] = 31
ctx.game.scene.players[2] = {character_id = 31, x = 800, y = -200}
report(999, nil, nil, "300 500 5 50")
skip("多人缺口不等于求助")
report(999, "0 pressure", nil, "300 500 5 50")
assert(step(0.6) and step() and shots[1] == heal, "可见求助触发的施法仍保留所有接收者")
assert(plan.receiving.receivers[30] and plan.receiving.receivers[31])

setup(heal)
report(350)
actor.buffs = {{stat = "ZOMBIFY", disease = true}}
skip("活死人反转施法者的恢复效果")

-- 等待放键时失联，复见同一角色不能沿用离场前的报告；新投影到达后可以恢复。
setup(heal)
report(350)
assert(step() and not protocol.active_time(ctx))
ctx.game.scene.players = {}
skip("队友离场必须交还动作槽")
ctx.game.scene.players = {peer}
step(0.6)
assert(protocol.active_time(ctx) and #shots == 0, "不能复用旧需求")
ctx.state.coordination.sample_seq = ctx.state.coordination.sample_seq + 1
clock = clock + 0.6
report(350)
cast(heal)
condition.withdraw(plan, ctx)
assert(releases == 1 and protocol.active_time(ctx), "取消后放键并撤销独占")

for reason, change in pairs({
    scene_changed = function() ctx.game.world.scene_generation = 5 end,
    party_changed = function() actor.party.generation = 2 end,
    visibility_unknown = function() ctx.game.scene.players_complete = false end,
    out_of_range = function() peer.x = actor.x + 301 end,
    withdrawn = function() write("support.conf", "") end,
    expired = function() clock = clock + 3 end,
    coordination_off = function() write("config.conf", "manage_coordination=0\n") end,
    buffs_off = function() write("config.conf", "manage_buffs=0\n") end,
}) do
    setup(heal)
    report(350)
    assert(step() and not protocol.active_time(ctx))
    change()
    config.refresh(root)
    skip("交接后必须按最新现场和配置重算：" .. reason)
end

local covered = "WDEF,0,20,2301004,60000;MDEF,0,20,2301004,60000;ACC,0,20,2301004,60000;AVOID,0,20,2301004,60000"
-- A 的净变化持续为零，B 新缺血。不能因 A 凑足两人，使恢复压过本人缺少的祝福。
setup(heal)
actor.party.member_ids[3] = 31
ctx.game.scene.players[2] = {character_id = 31, x = 800, y = -200, states = covered}
report(400, covered)
cast(heal)
outcome(400, covered, "unchanged")
for _ = 1, 2 do
    clock, ctx.state.coordination.sample_seq = clock + 1, ctx.state.coordination.sample_seq + 1
    report(400, covered)
    assert(not step())
end
actor.skills[tostring(bless)] = {level = 20, resource = {mpCon = 24}}
clock, ctx.state.coordination.sample_seq = clock + 1, ctx.state.coordination.sample_seq + 1
report(400, covered, nil, "499 500 5 50")
assert(step() and step() and shots[2] == bless and plan.report.last.basis == "personal", "旧缺口不得参与计分")
-- 同一维护窗口：仅队友生命和已有状态变化，本人缺祝福。用真实选择、放键重查与提交路径。
local function compete(hp, states)
    setup(heal)
    actor.skills[tostring(bless)] = {level = 20, resource = {mpCon = 24}}
    report(hp, states)
end
for _, hp in ipairs({1000, 999}) do
    compete(hp, covered)
    assert(step() and step() and shots[1] == bless and not plan.receiving,
        "微量恢复不能绕过本人防护的比较")
    if hp == 999 then assert(plan.report.last.compared_id == heal and plan.report.last.basis == "personal") end
end
compete(350, covered .. " pressure")
cast(heal)
assert(plan.report.last.compared_id == bless and plan.report.last.basis == "recovery_pressure")
for _, boundary in ipairs({{0.3, 600}, {0.8, 800}}) do
    local requested, hp = table.unpack(boundary)
    compete(hp, covered)
    state.active_request.hp_floor = requested
    assert(step() and step() and shots[1] == bless, "本人的保护线不能替队友判断风险")
    compete(hp + 1, covered)
    state.active_request.hp_floor = requested
    assert(step() and step() and shots[1] == bless and plan.report.last.basis == "personal")
end
for _, hp in ipairs({350, 999, 600}) do
    setup(heal)
    report(hp, hp ~= 999 and "0 pressure" or "0")
    write("config.conf", "manage_coordination=1\nmanage_buffs=1\nmanage_buff_items=1\n")
    config.refresh(root)
    ctx.game.inventory.items = {{inventory_type = 2, item_id = 2002003, quantity = 2, slot = 1}}
    local used
    ctx.game.player.use_item = function(id) used = id; return true end
    if hp == 350 then
        cast(heal)
        assert(not used and plan.report.last.compared_id == 2002003)
    else
        if hp == 600 then
            assert(step() and not protocol.active_time(ctx) and not used)
            ctx.state.coordination.sample_seq = 9
            report(999)
        end
        assert(step() and used == 2002003 and #shots == 0 and not plan.exclusive and not plan.receiving)
        if hp == 600 then
            assert(not plan.report.last.compared_id, "撤销求助后不以独占造成的暂停为由重提")
        else
            assert(plan.report.last.compared_id == heal and plan.report.last.basis == "personal")
        end
    end
end
compete(350, "0")
cast(bless) -- 没有求助，不把普通缺口当作风险。
compete(350, "0 pressure")
cast(heal)
compete(999, "0")
cast(bless) -- 同一祝福覆盖本人和队友，只交一次，保留接收端核验。
compete(999, covered)
assert(step() and not protocol.active_time(ctx))
ctx.state.coordination.sample_seq = 9
report(350, covered .. " pressure")
assert(step() and shots[1] == heal and plan.receiving, "放键期间恶化必须重选")
compete(350, covered .. " pressure")
assert(step() and not protocol.active_time(ctx))
write("support.conf", "")
assert(step() and shots[1] == bless and not plan.receiving, "失联不执行旧支援，保留自主维护")

local function blessed()
    setup(bless)
    for _, stat in ipairs({"WDEF", "MDEF", "ACC", "AVOID"}) do
        actor.buffs[#actor.buffs + 1] = {stat = stat, value = 20, buff_id = bless, remaining_ms = 60000}
    end
end

blessed()
report(1000)
cast(bless)
outcome(1000, covered, "observed", 1600)
assert(not plan.report.support.reason, "生命上限变化不影响属性确认")

-- 同一笔祝福也可能已作用于本人。队友失联、本人收包尚未更新，不能切回自身路径重复提交。
setup(bless)
report(1000)
cast(bless)
write("support.conf", "")
step()
for _ = 1, 12 do
    step(0.6)
    assert(#shots == 1, "队友失联后不能按本人缺祝福重放同一笔技能，时刻：" .. clock)
end
assert(protocol.active_time(ctx))
assert(step(200) and step() and shots[2] == bless, "祝福持续期结束后仍可按本人新需求施放")
condition.withdraw(plan, ctx)

for _, states in ipairs({covered, (covered:gsub(",20,", ",30,")), "WDEF,0,40,2001003,60000", "-"}) do
    blessed()
    report(1000, states)
    skip("已覆盖、会降低任一属性或状态未知时不补祝福：" .. states)
end
setup(bless)
report(1000, "WDEF,0,40,2001003,60000")
skip("本人缺祝福也不能损失队友的更强防御")
blessed()
actor.buffs[1].value = 40
report(1000)
skip("为队友补祝福不能损失本人更强防御")
-- 不能把「不确定会选中」当作「一定不受影响」。只有两个位置都明确在框外才排除冲突。
for _, case in ipairs({
    {x = -40},
    {x = -40, vitals = "- - - -"},
    {x = -300},
    {x = -300, visible = -301},
    {x = -301, outside = true},
}) do
    blessed()
    actor.party.member_ids[3] = 31
    local other = {character_id = 31, x = actor.x + case.x, y = actor.y}
    ctx.game.scene.players[2] = other
    report(1000, nil, nil, case.vitals)
    if case.visible then other.x = actor.x + case.visible end
    if case.outside then
        cast(bless)
        condition.withdraw(plan, ctx)
    else
        skip("给一人补祝福不能降低另一队友的防御，偏移：" .. case.x)
    end
end
setup(rage)
report(1000)
skip("不能只看攻击收益而忽略愤怒之火的防御代价")

-- 单独开启用药时，即使有同队成员在旁，也不应为自身红药读取队友报告。
do
    write("supply.tsv", "2\t2120000\t1\t0\n2000001\t100\t0\t150\t0\t0\t0\n")
    setup(rage, root .. "/supply.tsv")
    write("config.conf", "manage_coordination=1\nmanage_buffs=0\nmanage_buff_items=0\nmanage_potions=1\n")
    config.refresh(root)
    local red = {slot = 1, inventory_type = 2, item_id = 2000001, quantity = 3}
    ctx.game.inventory.items = {red}
    local uses, held = 0, nil
    ctx.game.player.use_item = function(id)
        held = id
        if id then uses = uses + 1 end
        return true
    end
    local open = io.open
    io.open = function(path, ...)
        assert(path ~= root .. "/support.conf", "主动补血不需要队友资料")
        return open(path, ...)
    end
    actor.hp = 540
    assert(not step() and uses == 0)
    actor.hp = 539
    assert(step() and held == red.item_id and uses == 1 and protocol.active_time(ctx))
    red.quantity = 2
    assert(step() and not held and plan.report.last.status == "submitted")
    actor.hp = actor.hp + 150
    assert(not step() and uses == 1 and plan.report.last.status == "confirmed")
    io.open = open
end

-- Lv3 选人框为 x±130、y -97..98；边缘本身没有命中保证，取紧邻的内外点。
local poison = "POISON,1,-,-,-"
for _, stat in ipairs({"CURSE", "DARKNESS", "POISON", "SEAL", "WEAKEN", "SLOW"}) do
    setup(dispel)
    peer.x, peer.y = actor.x - 129, actor.y + 97
    report(1000, stat .. ",1,-,-,-")
    cast(dispel)
    outcome(1000, "0", "observed")
end
setup(dispel)
actor.mp = 15
peer.x, peer.y = actor.x + 129, actor.y - 96
report(1000, poison)
cast(dispel)
outcome(1000, poison, "unchanged") -- prop=42，实际仍然中毒。
setup(dispel)
report(1000, poison)
cast(dispel)
write("support.conf", "")
step()
step(4)
assert(plan.report.support.status == "unknown", "失联不等于疾病已解除")

setup(dispel)
report(1000, poison)
cast(dispel)
step()
clock = clock + 1.8
ctx.state.coordination.sample_seq = ctx.state.coordination.sample_seq + 1
report(1000, "0", "another-session")
step()
assert(plan.report.support.status ~= "observed", "同角色重连后的空状态不能回证旧动作")

for _, offset in ipairs({{-131, 0}, {131, 0}, {0, -98}, {0, 99}}) do
    setup(dispel)
    peer.x, peer.y = actor.x + offset[1], actor.y + offset[2]
    report(1000, poison)
    skip("净化不能沿用满级范围")
end
for _, states in ipairs({"0", "-", "STUN,1,-,-,-", "SLOW,0,1,-,60000"}) do
    setup(dispel)
    report(1000, states)
    skip("没有实读可解疾病：" .. states)
end
setup(dispel)
actor.mp = 14
report(1000, poison)
skip("净化 Lv3 耗蓝 15")
setup(dispel)
actor.skills[tostring(dispel)].level = 4
report(1000, poison)
skip("不能借用其他等级资料")

setup(dispel)
report(1000)
actor.buffs = {{stat = "SEAL", disease = true}}
ctx.game.inventory.items = {{slot = 1, inventory_type = 2, item_id = 2050004, quantity = 2}}
local used, uses = nil, 0
ctx.game.player.use_item = function(id)
    used = id
    if id then uses = uses + 1 end
    return true
end
assert(step() and used == 2050004 and #shots == 0 and protocol.active_time(ctx), "本人封印时保留解药兜底")
assert(step() and not used)
assert(not step(2.1) and plan.report.last.status == "unknown")
ctx.game.inventory.items[1].quantity = 1
assert(not step(0.6) and uses == 1 and plan.report.last.status == "unknown", "仅迟到扣药不能确认解除")
actor.buffs = {}
assert(not step(0.6) and plan.report.last.status == "confirmed", "迟到的扣药和消病应解除未确认保护")
actor.buffs = {{stat = "POISON", disease = true}}
assert(step(0.6) and used == 2050004 and uses == 2, "新异常仍然可用解药")
condition.withdraw(plan, ctx)
assert(not used)
print("receiver_support: ok")
