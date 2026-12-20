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

write("skills.tsv", "2\t4\t0\n2301002\t30\tmpCon=24\n"
    .. "2301004\t20\tmpCon=24\ttime=200\tpdd=20\tmdd=20\tacc=20\teva=20\n"
    .. "1101006\t1\tmpCon=12\ttime=46\tpad=3\tpdd=-3\n"
    .. "2311001\t3\tmpCon=15\tprop=42\n")
local clock, ctx, state, plan, actor, peer, released, shots, releases
os.time = function() return 1800000000 + math.floor(clock) end

local function setup(id)
    clock, released, shots, releases = 10, true, {}, 0
    write("config.conf", "manage_coordination=1\nmanage_buffs=1\nmanage_potions=1\n")
    config.refresh(root)
    actor = {id = 29, level = 80, job = 231, hp = 900, max_hp = 900, mp = 500, max_mp = 500,
        x = 750, y = -200, on_ground = true, on_rope = false, action_idle = true, magic_origin_is_caster = true,
        skills_complete = true, skills = {}, buffs_status = "ok", buffs = {},
        party = {status = "joined", id = 80, generation = 1, member_ids = {29, 30}}}
    peer = {character_id = 30, x = actor.x + 50, y = actor.y}
    local shared = {}
    ctx = {
        state = {bot_root = root, coordination = {sample_seq = 8}, support_activity = "hunt"},
        condition_catalog = root .. "/skills.tsv",
        tick = {time = clock, index = 0, script_id = "me", control_release_pending = false,
            session_status = function() return {status = "running", control_released = released} end},
        game = {character = actor, world = {ready = true, instance_id = "local", map_id = 101, scene_generation = 4},
            scene = {players_complete = true, players = {peer}, monsters_complete = true, monsters = {}},
            inventory = {status = "ok", checksums_valid = true, items = {}, equipped = {{slot = -11, item_id = 1372016}}},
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

local function report(hp, states, session, other_vitals)
    local seq = ctx.state.coordination.sample_seq
    local ms = os.time() * 1000
    local text = ("v1 me 29 101 4 80 1 %d %d\npeer 30 %s 9 3 %d %d %d %d %d hunt %d 1000 5 50 %s\n")
        :format(seq, ms + 2400, session or "teammate", seq + 25, ms - 100, ms + 2400, peer.x, peer.y, hp, states or "0")
    local other = ctx.game.scene.players[2]
    if other then
        text = text .. ("peer 31 other 7 2 88 %d %d %d %d hunt %s WDEF,0,40,2001003,60000\n")
            :format(ms - 100, ms + 2400, other.x, other.y, other_vitals or "500 500 5 50")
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
local function outcome(hp, states, expected)
    actor.mp = actor.mp - actor.skills[tostring(shots[1])].resource.mpCon
    step()
    assert(releases == 1 and protocol.active_time(ctx))
    assert(plan.report.last.status ~= "confirmed")
    assert(not plan.report.support or plan.report.support.status ~= "observed")
    clock = clock + 1.8
    ctx.state.coordination.sample_seq = ctx.state.coordination.sample_seq + 1
    report(hp, states)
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

setup(heal)
report(1000)
skip("无怪、双方满血")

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
local function blessed()
    setup(bless)
    for _, stat in ipairs({"WDEF", "MDEF", "ACC", "AVOID"}) do
        actor.buffs[#actor.buffs + 1] = {stat = stat, value = 20, buff_id = bless, remaining_ms = 60000}
    end
end

blessed()
report(1000)
cast(bless)
outcome(1000, covered, "observed")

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
actor.job = 111
ctx.game.inventory.equipped[1].item_id = 1302000
report(1000)
skip("不能只看攻击收益而忽略愤怒之火的防御代价")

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
