-- 原版对照见 V17_SKILL_RANGE_RESEARCH 的群体治愈和祝福章节。动作时长是注入值，不是真机测量。
local effects = require("lib.skill_effects")
local function skill(id, level, resource)
    return effects.describe({ action = "skill", skill_id = id, level = level, resource = resource, action_ms = 731 })
end

local heal = skill(2301002, 30, { mpCon = 24, mobCount = 6 })
local bless = skill(2301004, 20, { mpCon = 24, time = 200, pdd = 20, mdd = 20, acc = 20, eva = 20 })
local attack = effects.describe({ action = "attack", weapon = 1402004 })
local teleport = skill(2101002, 15)

for _, action in ipairs({ heal, bless }) do
    assert(action.cost.base_mp == 24 and action.cost.action_ms == 731)
    for _, effect in ipairs(action.effects) do
        assert(effect.cost == nil and effect.action_ms == nil and effect.source == action.skill_id)
    end
end

local restore, damage = table.unpack(heal.effects)
assert(#heal.effects == 2 and restore.kind == "restore_hp" and damage.kind == "damage")
assert(restore.target_shape == "character_point" and restore.include_self and restore.target == "self_and_party")
assert(damage.target_shape == "monster_rect" and damage.target_filter == "undead")
-- 曾在 230px 回血，343px 未回血；同距离的点已超出亡灵攻击框的半宽。
assert(restore.geometry.max_x > 230 and restore.geometry.max_x < 343)
assert(damage.geometry.factor * damage.geometry.raw.max_x < 230)
assert(restore.strength.missing and damage.strength.missing and restore.geometry ~= damage.geometry.raw)
assert(skill(2301002, 15).effects[1].geometry.max_y == 150 and skill(2301002, 16).effects[1].geometry.max_y == 200)
assert(effects.monster_limit(heal, 1) == 5 and effects.monster_limit(heal, 3) == 3)
assert(effects.monster_limit(heal, nil) == nil and effects.monster_limit(heal, 0) == nil)
assert(select(2, effects.monster_limit(heal, 6)) == "selector_at_capacity")

local expected = { WDEF = true, MDEF = true, ACC = true, AVOID = true }
for _, effect in ipairs(bless.effects) do
    assert(effect.kind == "attribute" and expected[effect.stat] and effect.conflict == effect.stat)
    expected[effect.stat] = nil
    assert(effect.strength.value == 20 and effect.duration.value == 200 and effect.count_role == "same_recipients")
    assert(effect.geometry.max_x > 229 and effect.geometry.max_x < 346)
end
assert(next(expected) == nil)
assert(skill(2301004, 10).effects[1].geometry.max_x == 250 and skill(2301004, 11).effects[1].geometry.max_x == 300)
local fire = skill(1301007, 30, { x = 60, y = 60, time = 300, mpCon = 60 })
assert(#fire.effects == 2 and fire.effects[1].geometry == nil and fire.effects[1].strength.value == 60)
assert(fire.effects[1].stat == "HYPERBODYHP" and fire.effects[2].stat == "HYPERBODYMP")
local dispel = skill(2311001, 3, { mpCon = 15 })
assert(dispel.effects[1].kind == "cleanse" and dispel.effects[1].strength.missing and not dispel.effects[1].geometry)
assert(attack.status == "partial" and attack.cost.base_mp == 0 and attack.cost.action_ms == nil)
assert(attack.effects[1].geometry.kind == "action_rectangle" and attack.effects[1].strength.missing)
assert(teleport.effects[1].kind == "displacement" and teleport.effects[1].geometry.distance == 140)
assert(teleport.effects[1].target == "self" and teleport.cost.base_mp == nil)
assert(skill(2301001, 20).effects[1].geometry.distance == nil)
assert(skill(2301001, 20, { range = 150 }).effects[1].geometry.distance == 150)
local claw = skill(2001005, 20)
assert(claw.status == "known" and claw.effects[1].geometry.far_x == 300 and claw.effects[1].strength.missing == "mad")
local double = skill(2001005, 20, { mad = 40, attackCount = 2, mpCon = 20 })
assert(double.effects[1].hit_count == 2 and double.effects[1].strength.value == 40 and double.cost.base_mp == 20)
for _, invalid in ipairs({ skill(3000002, 8), skill(2301002, 0), skill(2301004, 0), skill(2301004, 21),
    skill(4211006, 1), skill(99999999, 1) }) do
    assert(#invalid.effects == 0 and invalid.cost == nil and invalid.reason)
end
