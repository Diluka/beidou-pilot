-- 同一输入比较原地、移动、保持；耗时只用于对照，不是原版技能实测值。
local predict = require("lib.combat.prediction").predict
local inspect = require("lib.combat.capabilities").inspect
local actor = { id = 1, kind = "self", x = 519, y = 274, hp = 1028, max_hp = 1028, mp = 4817,
    magic_origin_is_caster = true, job = 231, skills_complete = true, skills = {}, action_idle = true,
    on_ground = true, on_rope = false, buffs_status = "ok", buffs = {}, states = {} }
local game = { character = actor, player = setmetatable({}, { __index = function() error("unexpected input") end }) }
local function capability(id, level, resource)
    actor.skills[tostring(id)] = { level = level, resource = resource }
    local result = inspect(game, id, { skills = { [id] = { [level] = resource } } })
    assert(result.dispatchable, result.dispatch_reason)
    return result
end
local heal = capability(2301002, 30, { mpCon = 24, mobCount = 6 })
local cast = { kind = "cast", capability = heal, action_ms = 700, interrupt_ms = 30 }
local function member(id, hp, x)
    return { id = id, kind = "party", x = x, y = 274, hp = hp, max_hp = 471, present = true, revive_pose = false }
end
local function monster(id, x, undead)
    return { object_id = id, kind = "monster", undead = undead,
        attack_rect = { left = x, top = 250, right = x + 20, bottom = 275 } }
end
local ally, far = member(2, 266, 289), member(3, 150, 176)
local ghost, snake, distant = monster(1, 650, true), monster(2, 560, false), monster(3, 750, true)
local scene = { actor = actor, party_complete = true, party = { ally, far }, monsters_complete = true,
    mobs = { ghost, snake, distant } }
local here = predict(scene, cast)
local heal_rows, damage = here.effects[1], here.effects[2]
assert(heal_rows.selected == 2 and heal_rows.targets[1].max_gain == 0 and heal_rows.targets[2].max_gain == 205)
assert(heal_rows.targets[2].unknown == "healing_formula" and heal_rows.targets[3].status == "outside")
assert(damage.limit == 4 and damage.eligible == 1 and damage.max_targets == 1)
assert(damage.targets[1].unknown == "undead_damage_formula" and damage.targets[2].status == "outside")
assert(damage.targets[3].status == "outside" and here.cost.mp == 24 and here.cost.action_ms == 700)
local move = { kind = "move_cast", position = { x = 400, y = 274 }, reachable = true, capability = heal,
    travel_ms = 830, action_ms = 700, interrupt_ms = 30 }
local there = predict(scene, move)
assert(there.recheck and there.effects[1].selected == 3 and there.effects[1].targets[3].max_gain == 321)
assert(there.effects[2].eligible == 0 and there.cost.travel_ms == 830 and there.cost.interrupt_ms == 30)
assert(there.cost.mp == 24 and there.cost.action_ms == 700)
move.reachable = false
assert(predict(scene, move).reason == "route_unverified")
local keep = predict(scene, { kind = "keep", remaining_ms = 310 })
assert(#keep.effects == 0 and keep.cost.mp == 0 and keep.cost.interrupt_ms == 0 and keep.cost.action_ms == 310)
assert(predict(scene, { kind = "keep", capability = heal }).effects[2].eligible == 1)
for _ = 1, 20 do assert(predict(scene, cast).effects[2].limit == 4) end
assert(actor.mp == 4817 and actor.hp == 1028 and actor.x == 519 and ally.hp == 266 and ghost.attack_rect.left == 650)
assert(heal.action.effects[2].target_filter == "undead" and heal.action.effects[2].geometry.kind == "scaled_rectangle")

scene.mobs = {}
assert(predict(scene, cast).effects[1].targets[2].max_gain == 205)
scene.mobs, scene.party = {}, {}
for i = 1, 7 do scene.mobs[i] = monster(i, 510, true) end
for people = 1, 6 do
    local result = predict(scene, cast)
    local healing, attack = result.effects[1], result.effects[2]
    assert(healing.selected == people and healing.targets[people].max_gain == 0)
    assert(attack.eligible == 7)
    if people == 6 then
        assert(not attack.limit and not attack.max_targets and attack.uncertain == "selector_at_capacity")
    else
        assert(attack.max_targets == 6 - people and attack.capped and attack.uncertain == "selection_order")
    end
    scene.party[people] = member(people + 1, 471, 520)
end

scene.mobs, scene.party = { ghost }, { ally }
actor.magic_origin_is_caster = false
local origin = predict(scene, cast)
assert(origin.effects[1].selected == 2 and origin.effects[2].uncertain == "magic_origin_unknown")
actor.magic_origin_is_caster = true
ally.revive_pose = nil
local uncertain = predict(scene, cast).effects
assert(uncertain[1].selected == 1 and uncertain[1].reserved == 2)
assert(uncertain[2].uncertain == "recipient_count_unknown" and uncertain[2].reserved_limit == 4)
assert(not uncertain[2].limit and not uncertain[2].max_targets)
ally.revive_pose = true
assert(predict(scene, cast).effects[2].limit == 5)
ally.revive_pose, ally.x = false, 819
assert(predict(scene, cast).effects[1].uncertain == "point_edge")
ally.x, scene.party_complete = 289, false
local incomplete = predict(scene, cast).effects[2]
assert(not incomplete.limit and not incomplete.reserved_limit)
scene.party_complete = true
for _, case in ipairs({ { monster(1, 699, true), "scaled_edge" }, { monster(1, 520, nil), "undead_unknown" },
    { { object_id = 1, kind = "monster", undead = true }, "target_rect_unknown" } }) do
    scene.mobs = { case[1] }
    local hit = predict(scene, cast).effects[2]
    assert(hit.eligible == 0 and hit.uncertain == case[2] and not hit.max_targets)
end
scene.monsters_complete = false
assert(predict(scene, cast).effects[2].uncertain == "monsters_incomplete")
actor.mp = 10
local blocked = inspect(game, 2301002, { skills = { [2301002] = { [30] = { mpCon = 24 } } } })
local rejected = predict(scene, { kind = "cast", capability = blocked })
assert(rejected.reason == "mp_insufficient" and #rejected.effects == 0 and rejected.cost.mp == 24)
actor.mp = 4817
local bless = capability(2301004, 20, { mpCon = 24, time = 200, acc = 20, eva = 20, mdd = 20, pdd = 20 })
ally.states = { ["buff:ACC"] = { value = 25, remaining_ms = 55000 }, ["buff:WDEF"] = { value = 15 } }
local predicted = predict(scene, { kind = "cast", capability = bless })
assert(predicted.cost.mp == 24 and #predicted.effects == 4)
for _, e in ipairs(predicted.effects) do
    local r = e.targets[2]
    if e.stat == "ACC" then assert(r.max_gain == 0 and r.remaining_ms == 55000)
    elseif e.stat == "WDEF" then assert(r.max_gain == 5)
    else assert(r.max_gain == 20) end
end
move.reachable, move.capability = true, bless
ally.states["buff:ACC"].remaining_ms = 100
local expired = predict(scene, move).effects[1].targets[2]
assert(expired.max_gain == 20 and expired.unknown == "coverage_at_arrival")
local sample = require("lib.observation.effects").observe({ game = { world = {
    ready = true, instance_id = "local", map_id = 1, scene_generation = 1 }, character = actor,
    scene = { monsters_complete = true, monsters = { { object_id = 1234, template_id = 3230101,
        attack_rect = ghost.attack_rect, active = true } } } }, tick = { index = 1, time = 1, script_id = "local" }
}, { undead = { [3230101] = true } })
scene.mobs, scene.monsters_complete = sample.mobs, sample.monsters_complete
local actual = predict(scene, cast).effects[2]
assert(actual.eligible == 1 and actual.targets[1].object_id == 1234 and actual.max_targets == 1)
local below = monster(3, 699, true)
below.attack_rect.top, below.attack_rect.bottom = 2000, 2040
scene.mobs = { ghost, monster(2, 2000, nil), below }
assert(predict(scene, cast).effects[2].max_targets == 1)
actor.job, actor.mp, actor.buffs = 232, 1, { { stat = "INFINITY", value = 1, remaining_ms = 100 } }
move.capability = capability(2301002, 30, { mpCon = 24 })
local delayed = predict(scene, move)
assert(move.capability.mp == 0 and not delayed.cost.mp and delayed.cost.unknown == "mp_discount_at_arrival")

-- 生命、材料和弹药为行动成本，不随多条作用或多个目标重复累计。材料消耗采用合成输入。
actor.job, actor.mp, actor.buffs = 111, 200, {}
game.inventory = { status = "ok", checksums_valid = true, equipped = { { slot = -11, item_id = 1402004 } },
    items = { { item_id = 4006001, quantity = 4 } } }
local booster = capability(1101004, 1, { mpCon = 29, hpCon = 29, time = 10, x = -2, itemCon = 4006001, itemConNo = 1 })
local upkeep = predict(scene, { kind = "cast", capability = booster })
assert(upkeep.cost.hp == 29 and upkeep.cost.mp == 29 and upkeep.cost.quantity == 1 and upkeep.cost.item == 4006001)
assert(game.inventory.items[1].quantity == 4 and actor.hp == 1028 and actor.mp == 200)
