local choose = require("lib.agent.arbitration").choose
local predict = require("lib.combat.prediction").predict
local inspect = require("lib.combat.capabilities").inspect

-- 同一现场：继续攻击、换位后治愈、原地支援、自保。输入仅作边界断言，不执行动作。
local frame = { actor_id = 1, active = true, now = 2, current = { attack = true } }
local function proposal(id, slots, effects)
    return { id = id, slots = slots, frame = frame, safe = true, feasible = true, permitted = true,
        prediction = { effects = effects, cost = { travel_ms = 0, action_ms = 700, interrupt_ms = 0, mp = 12, hp = 0 } } }
end
local function hit(id) return {status = "inside", object_id = id} end
local function gain(id) return {id = id, kind = id == 1 and "self" or "party", status = "inside", max_gain = 12} end
local damage = {kind = "damage", targets = {hit(1), hit(2), hit(3)}, max_targets = 2, capped = true}
local healing = {kind = "restore_hp", targets = {gain(1), gain(2), gain(2)}}
local attack = proposal("attack", {"skill"}, {damage})
local move = proposal("travel", {"move", "skill"}, {healing, damage})
move.prediction.recheck, move.prediction.cost.travel_ms = true, 700
local support = proposal("aid", {"skill"}, {healing, healing})
local potion = proposal("potion", {"item"}, {{kind = "restore_hp", targets = {gain(1)}}})
potion.prediction.cost.action_ms = 120
local all = {support, move, potion, attack}
local plan = choose(frame, all)
assert(plan.selected[1] == move and #plan.selected == 1 and plan.rows.potion.reason == "already_covered")
assert(plan.rows.travel.total == 4 and plan.rows.travel.extra == 1 and plan.rows.attack.basis == "coverage")
move.safe = false
frame.preference = {id = "travel", observed = 1, deadline = 3}
plan = choose(frame, all)
assert(plan.rows.travel.reason == "unsafe" and plan.selected[1] == attack and plan.selected[2] == potion)
assert(plan.rows.aid.basis == "continuity" and plan.rows.attack.reason == "continue")
frame.emergency, move.safe = true, true
plan = choose(frame, all)
assert(plan.selected[1] == potion and plan.rows.potion.reason == "self_preservation" and plan.rows.travel.total == 3)
frame.committed = {move = "jump"}
plan = choose(frame, all)
assert(plan.rows.travel.reason == "committed:move" and plan.selected[2] == attack)
assert(plan.rows.aid.total == 1 and plan.rows.aid.extra == 1)
frame.committed, frame.emergency = nil, false
move.permitted = false
assert(choose(frame, all).rows.travel.reason == "not_permitted")
move.permitted, move.feasible = true, nil
assert(choose(frame, all).rows.travel.reason == "infeasible")
move.feasible, move.deadline = true, 2
assert(choose(frame, all).rows.travel.reason == "expired")
move.deadline, move.frame = nil, {}
assert(choose(frame, all).rows.travel.reason == "stale_frame")
move.frame, frame.active = frame, false
assert(#choose(frame, all).selected == 0)
frame.active = true

local other = proposal("second", {"skill"}, {damage})
frame.preference = {id = "second", observed = 1, deadline = 3}
assert(choose(frame, {other, attack}).selected[1] == attack)
frame.current = nil
assert(choose(frame, {attack, other}).rows.attack.basis == "preference")
frame.now = 3
assert(choose(frame, {other, attack}).selected[1] == attack)
frame.preference = nil
other.prediction.cost.mp = 9
assert(choose(frame, {other, attack}).rows.attack.basis == "mp")
other.prediction.cost.interrupt_ms = 30
assert(choose(frame, {attack, other}).rows.second.basis == "sooner")
other.slots = {"move"}
frame.current = {second = true}
assert(choose(frame, {other, move}).rows.travel.reason == "redirect_pending")
frame.emergency = true
support.prediction.cost.interrupt_ms, move.prediction.cost.interrupt_ms = nil, nil
assert(choose(frame, {move, support}).selected[1] == support)
plan = choose(frame, {move, other, potion})
assert(plan.selected[1] == potion and plan.selected[2] == other and plan.rows.travel.reason == "redirect_pending")
frame.emergency = false
move.redirect_ready = true
assert(choose(frame, {move, other}).selected[1] == move)
move.redirect_ready, other.safe = false, false
assert(choose(frame, {other, move}).selected[1] == move)

-- 走真实 A3/A4 输出；不补不存在的血量、怪物上限或使用条件。
local row = {mpCon = 24, mobCount = 6}
local actor = {id = 1, kind = "self", x = 3, y = 5, job = 231, hp = 600, max_hp = 600, mp = 90,
    magic_origin_is_caster = true, action_idle = true, on_ground = true, on_rope = false, buffs_status = "ok",
    buffs = {}, skills_complete = true, skills = {["2301002"] = {level = 30, resource = row}}}
local cap = inspect({character = actor}, 2301002, {skills = {[2301002] = {[30] = row}}})
local scene = {actor = actor, party_complete = true, party = {}, monsters_complete = true,
    mobs = {{kind = "monster", object_id = 10, undead = true, attack_rect = {left = 10, right = 30, top = 0, bottom = 10}}}}
local cast = {kind = "cast", capability = cap}
support.prediction = predict(scene, cast)
assert(choose(frame, {support}).rows.aid.own == 1)
scene.party_complete = false
support.prediction = predict(scene, cast)
assert(choose(frame, {support}).rows.aid.reason == "party_incomplete")
actor.hp = 500
support.prediction = predict(scene, cast)
assert(choose(frame, {support}).rows.aid.own == 1)
local certain = proposal("other", {"move"}, {{kind = "damage", targets = {hit(10)}, max_targets = 1}})
frame.current = {aid = true}
plan = choose(frame, {support, certain})
assert(plan.selected[1] == support and plan.selected[2] == certain)
local wide = proposal("wide", {"move"}, {{kind = "damage", targets = {hit(3), hit(2), hit(1)}, max_targets = 3}})
frame.current = {attack = true}
attack.prediction.effects = {damage, healing}
plan = choose(frame, {wide, attack})
assert(plan.selected[1] == attack and plan.rows.wide.total == 1 and plan.selected[2] == wide)
local defense = {kind = "attribute", stat = "WDEF", targets = {gain(2)}}
local accuracy = {kind = "attribute", stat = "ACC", targets = {gain(2)}}
local first = proposal("buff", {"skill"}, {defense})
local second = proposal("food", {"item"}, {accuracy, defense})
plan = choose(frame, {first, second})
assert(plan.rows.buff.extra == 1 and plan.rows.food.extra == 1 and #plan.selected == 2)
support.prediction = predict(scene, {kind = "move_cast", capability = cap, reachable = false})
assert(choose(frame, {support}).rows.aid.reason == "route_unverified")
print("arbitration: ok")
