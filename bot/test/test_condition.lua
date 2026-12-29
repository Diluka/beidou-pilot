package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local commands, receipts, events, shared = {}, {}, {}, {}
package.loaded["lib.io"] = {
    event = function(_, name, data)
        if name == "agent/condition" then events[#events + 1] = data end
    end,
    publish = function() end,
    poll = function()
        local latest = commands
        commands = {}
        return latest
    end,
    move_result = function() return true end,
}
package.loaded["lib.receipts"] = { offer = function(_, command) receipts[command.id] = command end }
local condition = require("lib.agent.condition")
local protocol = require("lib.agent.protocol")
local manager = require("lib.agent.manager")
local function buff(id, effects, priority, kind)
    return { id = id, kind = kind or "skill", effects = effects, priority = priority or 3 }
end
local function current(values)
    local result = {}
    for stat, value in pairs(values) do
        result[stat] = { stat = stat, value = value, remaining_ms = 1 }
    end
    return result
end
local bless = buff(2301004, { WDEF = 20, MDEF = 20, ACC = 20, AVOID = 20 }, 2)
local armor = buff(2001003, { WDEF = 40 }, 2)
local prayer = buff(2311003, { HOLY_SYMBOL = 8 }, 4)
local weak = buff(1, { WDEF = 5 }, 2, "item")
local same = buff(2, { WDEF = 40 }, 2, "item")
assert(
    not condition.choose({ bless, weak }, current({ WDEF = 40 })),
    "do not overwrite stronger defense even to gain three stats"
)
assert(condition.choose({ weak, armor, same }, {}) == armor)
assert(
    condition.choose({ armor, bless, prayer }, {}) == bless,
    "start with compatible multi-stat skill before a single upgrade"
)
assert(condition.choose({ armor, bless, prayer }, current(bless.effects)) == armor)
assert(not condition.choose({ prayer }, current({ HOLY_SYMBOL = 50 })))
assert(not condition.choose({ buff(1, { COMBO = 1 }) }, current({ COMBO = 0 })))
assert(not condition.choose({ buff(2, { SHARP_EYES = 15 << 8 | 100 }) }, current({ SHARP_EYES = 12 << 8 | 120 })))
assert(not condition.choose({ buff(2, { SHARP_EYES = 11 << 8 | 130 }) }, current({ SHARP_EYES = 12 << 8 | 120 })))
assert(condition.choose({ buff(3, { BOOSTER = -3 }) }, current({ BOOSTER = -2 })))
assert(not condition.choose({ buff(4, { BOOSTER = -1 }) }, current({ BOOSTER = -2 })))
local c = {
    id = 13,
    job = 231,
    level = 72,
    hp = 100,
    max_hp = 100,
    mp = 100,
    max_mp = 100,
    x = 1,
    y = 1,
    on_ground = true,
    action_idle = true,
    skills_complete = true,
    skills = { ["2001002"] = { level = 20 } },
    buffs_status = "ok",
    buffs = {},
}
local releases, revives, shots, uses = 0, 0, 0, 0
local released = true
local slots = { attack = {}, item = {}, transaction = {} }
local inv = { status = "ok", checksums_valid = true, items = {} }
local ctx = {
    state = { bot_root = "tmp/bot-test-build" },
    tick = {
        time = 0,
        script_id = "manager",
        session_status = function() return { status = "running", control_released = released } end,
    },
    shared = {
        publish = function(k, v)
            shared[k] = { value = v }
            return true
        end,
        read = function(k) return shared[k] end,
    },
    plugins = { start = function(id) return id end },
    events = { publish = function() end },
    plugin_root = "bot",
    plugin_package_root = "bot",
    game = {
        character = c,
        inventory = inv,
        world = { ready = true, map_id = 11, scene_generation = 1 },
        player = {
            status = function() return { slots = slots } end,
            skill = function(id)
                if id then
                    assert(id == 2001002)
                    shots = shots + 1
                else
                    releases = releases + 1
                end
                return true
            end,
            use_item = function(id)
                if id then
                    uses = uses + 1
                else
                    releases = releases + 1
                end
                return true
            end,
            revive = function()
                revives = revives + 1
                return true
            end,
        },
    },
}
local plan = condition.new(ctx, nil, c.id)
plan.catalog = { skills = { [2001002] = { [20] = { x = 80, mpCon = 12, time = 600 } } } }
local world = { ready = true, character = c }
local state = { sessions = { { session_id = "combat" } }, profession = {} }
local function step(now)
    ctx.tick.time, world.now = now, now
    return condition.step(plan, ctx, state, world)
end
released = false
assert(step(0) and not protocol.active_time(ctx))
assert(step(0.1) and shots == 0)
released = true
c.buffs = { { stat = "MAGIC_GUARD", value = 90, buff_id = 2001002 } }
assert(not step(0.2) and shots == 0 and protocol.active_time(ctx), "compare again after release")
c.buffs, c.buffs_status = {}, nil
assert(not step(1))
c.buffs_status = "ok"
assert(step(2) and step(2.1) and shots == 1)
c.mp = 88
assert(step(2.2) and releases == 1 and protocol.active_time(ctx))
assert(events[#events].status == "submitted", "mana change is not confirmation")
c.buffs = { { stat = "MAGIC_GUARD", value = 80 } }
assert(step(2.3) and not step(2.4) and events[#events].status == "confirmed")
assert(not step(4) and shots == 1)
c.buffs = {}
assert(step(5) and step(5.1) and shots == 2)
assert(step(5.2) and not step(7.2) and events[#events].status == "unknown")
assert(not step(8) and shots == 2)
local function medicine(id, hp, mp, mixed)
    plan.items[id] = { req_level = 0, recovery = { hp = hp, mp = mp, hpR = 0, mpR = 0 }, mixed = mixed }
    local row = { slot = #inv.items + 1, inventory_type = 2, item_id = id, quantity = 3 }
    inv.items[row.slot] = row
    return row
end
plan.items = {}
local red = medicine(2000001, 80, 0)
local blue = medicine(2000003, 0, 80)
medicine(2020000, 70, 0, true)
medicine(2000002, 100, 0)
c.hp, c.mp = 30, 20
assert(step(9) and plan.pending.id == red.item_id and plan.pending.priority == 1 and protocol.active_time(ctx))
red.quantity = 2
assert(step(9.1) and events[#events].status == "submitted")
c.hp = 100
assert(not step(9.2) and events[#events].status == "confirmed")
assert(step(10) and plan.pending.id == blue.item_id and plan.pending.priority == 2)
assert(step(10.1) and not step(12.1) and events[#events].status == "unknown")
assert(not step(13) and uses == 2, "unconfirmed potion must not be retried")
c.mp, c.hp = 100, 50
inv.checksums_valid = false
assert(not step(15) and uses == 2)
inv.checksums_valid = true
-- 负面状态必须是实际疾病；普通同名位、眩晕不能消耗万能药。只能在药品减一且疾病消失后确认。
c.hp = 100
local cure = medicine(2050004, 0, 0)
c.buffs = { { stat = "SLOW", disease = false }, { stat = "STUN", disease = true } }
assert(not step(16) and uses == 2)
c.buffs = { { stat = "SEAL", disease = true }, { stat = "POISON", disease = true } }
assert(step(17) and plan.pending.id == 2050004 and uses == 3)
cure.quantity = 2
c.buffs = { { stat = "POISON", disease = true } }
assert(step(17.1) and plan.pending)
c.buffs = {}
assert(not step(17.2) and events[#events].status == "confirmed")
local low = medicine(2002002, 0, 0)
local high = medicine(2002003, 0, 0)
medicine(2022179, 0, 0, true)
slots.item.input_action = "use_item"
assert(not step(18) and uses == 3)
slots.item.input_action = nil
assert(step(19) and plan.pending.id == 2002003 and uses == 4)
high.quantity = 2
assert(step(19.1))
c.buffs = { { stat = "MATK", value = 10, buff_id = -2002003 } }
assert(step(19.2) and not step(19.3) and events[#events].status == "confirmed")
assert(not step(20) and low.quantity == 3 and uses == 4)
c.buffs = {}
assert(step(21) and plan.pending.id == 2002003)
high.quantity = 1
assert(step(21.1) and not step(23.2) and events[#events].status == "unknown")
assert(not step(24) and uses == 5, "cannot switch to weaker source after uncertain consumption")
c.buffs = { { stat = "MATK", value = 10, buff_id = -2002003 } }
assert(not step(25) and not plan.unknown[2002003])
inv.items = {}
-- 奖励药只在同恢复量时打破平局。紧急缺口更大时仍先选能救命的药。
do
    for _, role in ipairs({ "hp", "mp" }) do
        plan = condition.new(ctx, nil, c.id)
        plan.items, inv.items = {}, {}
        c.max_hp, c.hp, c.max_mp, c.mp = 400, 400, 400, 400
        c[role] = 100
        local reward = role == "hp" and 2000016 or 2000018
        medicine(2000002, 300, 0)
        medicine(2000006, 0, 300)
        medicine(2000016, 300, 0)
        medicine(2000018, 0, 300)
        medicine(2000005, 800, 800)
        assert(step(1) and plan.pending.id == reward and plan.pending.resource == role)
        condition.withdraw(plan, ctx)
        plan = condition.new(ctx, { catalog = { by_id = plan.items } }, c.id)
        c["max_" .. role] = 900
        assert(step(2) and plan.pending.id == 2000005)
        condition.withdraw(plan, ctx)
    end
    inv.items = {}
    c.max_hp, c.hp, c.max_mp, c.mp = 100, 100, 100, 100
end
-- 魔法盾与回蓝药同为 2001002。拒绝只限制原动作，另一种动作的成功也不能抹掉它的等待期。
do
    local id = 2001002
    local function setup(mp)
        plan = condition.new(ctx, nil, c.id)
        plan.catalog = { skills = { [id] = { [20] = { x = 80, mpCon = 12, time = 600 } } } }
        plan.items, inv.items, c.buffs = {}, {}, {}
        c.hp, c.mp = 100, mp
        return medicine(id, 0, 80)
    end
    local potion = setup(100)
    assert(step(1) and step(1.05) and plan.pending.kind == "skill")
    slots.attack = {
        feedback_session_id = "manager",
        dispatched = true,
        effect = "rejected",
        reason = "native_skill_rejected",
    }
    assert(not step(1.1) and events[#events].status == "rejected")
    slots.attack = {}
    c.mp = 20
    assert(step(1.15) and plan.pending.resource == "mp", "魔法盾被拒不应延迟同号蓝药")
    c.mp, potion.quantity = 100, 2
    assert(not step(1.2) and events[#events].status == "confirmed")
    assert(not step(3) and not plan.exclusive, "蓝药确认不能提前解锁魔法盾")
    assert(step(4.2) and step(4.25) and plan.pending.kind == "skill")
    condition.withdraw(plan, ctx)

    setup(20)
    local use_item = ctx.game.player.use_item
    ctx.game.player.use_item = function() return false, "input_busy" end
    assert(not step(5) and events[#events].status == "rejected")
    ctx.game.player.use_item = use_item
    assert(step(5.3) and step(5.35) and plan.pending.kind == "skill", "蓝药被拒不应阻止同号魔法盾")
    c.buffs = { { stat = "MAGIC_GUARD", value = 80 } }
    assert(step(5.4) and not step(5.45) and events[#events].status == "confirmed")
    assert(not step(7), "魔法盾确认不能提前解锁蓝药")
    assert(step(8.1) and plan.pending.resource == "mp")
    condition.withdraw(plan, ctx)
    inv.items, c.buffs, c.mp = {}, {}, 100
end
-- 重启时游戏仍在冷却，单次未确认不能令移速类永久锁死；冷却和持续期都要过完。
do
    local old_skill = ctx.game.player.skill
    local casts = 0
    ctx.game.player.skill = function(id)
        if id then
            assert(id == 1002)
            casts = casts + 1
        end
        return true
    end
    c.skills = { ["1002"] = { level = 3 } }
    plan = condition.new(ctx, nil, c.id)
    plan.catalog = { skills = { [1002] = { [3] = { mpCon = 10, time = 12, cooltime = 60, speed = 20 } } } }
    assert(step(0) and step(0.1) and casts == 1)
    assert(step(0.2) and not step(2.2) and plan.unknown[1002])
    assert(not step(59) and casts == 1)
    assert(step(61) and step(61.1) and casts == 2)
    c.buffs = { { stat = "SPEED", value = 20 } }
    assert(step(61.2) and not step(61.3) and not plan.unknown[1002])
    c.buffs = {}
    assert(not step(80) and casts == 2)
    ctx.game.player.skill = old_skill
    c.skills = { ["2001002"] = { level = 20 } }
end
-- 同一双恢复药不能以另一个资源为理由重放，包括回蓝途中突然低血。
plan.items = {}
local both = medicine(2000005, 100, 100)
for _, first in ipairs({ "hp", "mp" }) do
    c.hp, c.mp, c.skills_complete = first == "hp" and 8 or 100, 5, false
    plan = condition.new(ctx, nil, c.id)
    plan.items = { [2000005] = { req_level = 0, recovery = { hp = 0, mp = 0, hpR = 100, mpR = 100 } } }
    local before = uses
    assert(step(26) and plan.pending.resource == first)
    c.hp = 8
    slots.item = { feedback_session_id = "manager", dispatched = true }
    step(26.1)
    step(28.2)
    step(29)
    assert(not plan.pending and uses == before + 1 and plan.unknown[first].id == both.item_id)
end
-- 魔法盾准入后未收到增益，不允许其确认超时阻挡救命药。
c.hp, c.mp, c.skills_complete, c.buffs = 100, 100, true, {}
plan = condition.new(ctx, nil, c.id)
plan.catalog = { skills = { [2001002] = { [20] = { x = 80, mpCon = 12, time = 600 } } } }
plan.items = {}
inv.items = {}
red = medicine(2000001, 100, 0)
assert(step(30) and step(30.1) and plan.pending.kind == "skill")
c.hp = 8
assert(step(30.2) and plan.pending.id == red.item_id and plan.unknown[2001002] and not plan.exclusive)
red.quantity, c.hp = 2, 100
assert(not step(30.3) and not plan.pending)
state.maintenance = require("lib.agent.maintenance").new(ctx)
state.maintenance.feeding = {
    dispatched = true,
    instance = "123",
    generation = 1,
    started = 31,
    seq = 1,
    item_id = 2120000,
    before = 10,
    slot_before = 10,
}
c.hp = 10
assert(step(31) and not state.maintenance.feeding and state.maintenance.unconfirmed_food["123"] == 1)
assert(step(31.2) and plan.pending.id == red.item_id)
red.quantity, c.hp = 1, 100
assert(not step(31.3) and not plan.pending)
inv.items = {}
-- 真实主控：死亡时撤旧单，手动请求并入自动复活。未恢复前的停止必须丢掉返程。
local conf = assert(io.open(ctx.state.bot_root .. "/config.conf", "w"))
conf:write("target_job=232\nresident_rewards_enabled=0\n")
conf:close()
local function tick(t)
    ctx.tick.time = t
    assert(manager.step(ctx, state))
end
local function hunt()
    state = manager.new()
    state.active_request = {
        kind = "hunt",
        request_id = "old",
        map_id = 11,
        scene_generation = 1,
        character_id = 13,
        hp_floor = 0.3,
        skill_id = 2001005,
    }
    state.hunt = { phase = "fight", request_id = "old" }
    c.hp = 100
end
local function die(t)
    c.hp = 0
    tick(t)
    assert(not state.active_request and state.hunt.reason == "character_dead" and state.return_hunt)
    tick(t + 0.1)
    slots.transaction = { feedback_session_id = "manager", reason = "revive_request_dispatched" }
    tick(t + 0.2)
end
hunt()
tick(20)
commands = { { kind = "revive", id = "manual", _ok = true, character_id = "13", session_id = "manager" } }
die(21)
assert(not receipts.manual and revives == 1)
c.hp = 90
ctx.game.world.scene_generation = 2
tick(22)
tick(22.1)
assert(receipts.manual._ok and state.active_request.kind == "hunt" and state.active_request.scene_generation == 2)
assert(state.active_request.skill_id == 2001005 and state.active_request.request_id ~= "old")
die(23)
commands = { { kind = "stop", id = "stop", _ok = true } }
tick(24)
c.hp = 100
tick(25)
tick(26)
assert(not state.active_request and not state.return_hunt and revives == 2)
hunt()
die(27)
tick(38)
tick(40)
assert(revives == 3 and state.condition.failed == "revive_not_confirmed" and not state.return_hunt)
c.hp = 100
tick(41)
tick(42)
assert(not state.active_request and not state.condition.failed)
hunt()
die(43)
c.hp = 20
tick(44)
tick(45)
assert(not state.active_request and not state.return_hunt, "respect original hunt safety floor")
hunt()
die(46)
c.hp = 80
ctx.game.world.map_id = 99
tick(47)
local maintenance = require("lib.agent.maintenance")
local original = maintenance.step
state.maintenance = maintenance.new(ctx)
state.maintenance.pet.done = true
maintenance.step = function(worker) assert(worker.job.kind == "revive_return" and worker.job.target == 11) end
tick(48)
assert(not state.active_request and state.maintenance.job.previous.kind == "hunt")
ctx.game.world.map_id = 11
ctx.game.world.scene_generation = 4
maintenance.step = function(worker)
    local previous = worker.job.previous
    worker.job = nil
    return { kind = "finish", previous = previous, ok = true }
end
tick(49)
assert(state.active_request.kind == "hunt" and state.active_request.scene_generation == 4)
maintenance.step = original
-- 先按安全线结束的请求，即使下一拍死亡也不能恢复。调度先判断死亡则仍允许重建。
for _, reason in ipairs({ "hp_floor", "character_dead" }) do
    hunt()
    shared["agent.goal.status"] = { value = { request_id = "old", state = "failed", reason = reason } }
    c.hp = 0
    tick(52)
    tick(52.1)
    assert((state.return_hunt ~= nil) == (reason == "character_dead"))
    c.hp = 90
    tick(53)
    tick(54)
    assert((state.active_request ~= nil) == (reason == "character_dead"))
end
shared["agent.goal.status"] = nil
hunt()
tick(55)
state.condition.unknown.hp = { id = 2000001 }
state.condition.items = plan.items
inv.items = { red }
die(56)
c.hp = 50
tick(57)
tick(57.1)
assert(
    state.condition.pending.id == red.item_id and not state.active_request,
    "new life must allow HP recovery before resume"
)
red.quantity, c.hp = 0, 100
tick(57.2)
assert(state.active_request.kind == "hunt")
-- 同一会话关掉药品不影响技能，关掉增益药不影响救命；已经提交的消耗仍需结算。
do
    local config = require("lib.config")
    local function settings(values)
        local read = config.read
        config.read = function() return values end
        config.refresh(ctx.state.bot_root)
        config.read = read
    end
    local before, cast = uses, shots
    state = { sessions = {}, profession = {} }
    plan = condition.new(ctx, nil, c.id)
    plan.catalog = { skills = { [2001002] = { [20] = { x = 80, mpCon = 12, time = 600 } } } }
    plan.items, inv.items, c.buffs, c.skills_complete = {}, {}, {}, true
    red = medicine(2000001, 100, 0)
    medicine(2002003, 0, 0)
    c.hp, c.mp = 100, 100
    settings({ manage_potions = "0", manage_buff_items = "0" })
    assert(step(60) and plan.exclusive and uses == before)
    settings({ manage_buffs = "0", manage_buff_items = "0" })
    assert(not step(60.1) and not plan.exclusive and shots == cast and uses == before)
    settings({ manage_potions = "0", manage_buff_items = "0" })
    assert(step(61) and step(61.1) and shots == cast + 1 and uses == before)
    settings({ manage_buffs = "0", manage_potions = "0", manage_buff_items = "0" })
    c.buffs = { { stat = "MAGIC_GUARD", value = 80 } }
    assert(step(61.2) and not step(61.3) and events[#events].status == "confirmed")
    settings({ manage_buff_items = "0" })
    assert(not step(62) and uses == before)
    c.hp = 10
    assert(step(63) and plan.pending.id == red.item_id and uses == before + 1)
    settings({ manage_buffs = "0", manage_potions = "0", manage_buff_items = "0" })
    red.quantity, c.hp = 2, 50
    assert(not step(63.1) and events[#events].status == "confirmed")
    assert(not step(64) and uses == before + 1)
    settings({ manage_buffs = "0", manage_potions = "0", manage_buff_items = "1" })
    plan.catalog = nil
    assert(step(64.1) and plan.pending.id == 2002003 and uses == before + 2)
    inv.items[2].quantity = 2
    c.buffs = { { stat = "MATK", value = 10 } }
    assert(step(64.2) and not step(64.3) and events[#events].status == "confirmed")
    -- 原生拒绝和撤销复活权限同拍时，不能再次提交；已派发时仍等待复活事实。
    local count = revives
    settings({ manage_revive = "0" })
    c.hp, world.now = 0, 65
    for _, dispatched in ipairs({ false, true }) do
        plan.death = { kind = "revive", character_id = c.id, submitted = true, started_at = 64 }
        slots.transaction = {
            feedback_session_id = "manager",
            effect = "rejected",
            reason = dispatched and "revive_request_dispatched" or "input_busy",
        }
        local ok, reason = condition.recover(plan, ctx, {}, world)
        if dispatched then
            assert(ok == nil and plan.death.dispatched)
            c.hp, world.map_id = 100, 11
            assert(condition.recover(plan, ctx, {}, world))
        else
            assert(ok == false and reason == "revive_disabled")
        end
    end
    assert(revives == count)
    -- 仅狩猎遇到死亡：撤销旧目标，复活和返程均不启动。
    settings({
        manage_sp = "0",
        manage_advance = "0",
        manage_revive = "0",
        manage_return_trip = "0",
        manage_rewards = "0",
    })
    hunt()
    c.hp = 0
    tick(70)
    tick(71)
    assert(state.condition.dead and state.hunt.reason == "character_dead" and not state.active_request)
    assert(not state.return_hunt and not state.condition.death and revives == count)
end
print("condition: ok")
