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
state.maintenance = { pet = { done = true }, report = {} }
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
print("condition: ok")
