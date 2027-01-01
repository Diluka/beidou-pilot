package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local actions = dofile("bot/test/fixtures/weapon.lua")
local field = require("lib.lpq.field")
local loot = require("lib.loot")
local combat = require("lib.combat.hunt_effects")

local pos = { x = 0, y = -100 }
local drops = {
    { object_id = 1, item_id = 4001156, x = 0, y = -100, landed = true },
    { object_id = 2, item_id = 4001022, x = 1, y = -100, landed = false },
    { object_id = 3, item_id = 4001022, x = 5, y = -330, landed = true },
    { object_id = 5, item_id = 4001022, x = 30, y = -100, landed = true },
    { object_id = 4, item_id = 4001022, x = -30, y = -100, landed = true },
}
-- 七关召唤物即使就在脚下也不选，等距按对象号稳定选择，分片只比较本片的票。
assert(loot.nearest(pos, drops, 4001022) == drops[5])
assert(loot.nearest(pos, drops, 4001022, function(drop) return drop.y < -200 end) == drops[3])
assert(not loot.nearest(pos, drops, 4001022, function(drop) return drop.x == 1 end))
-- 走向绳轴时不因邻票更近拆掉在途动作；票已消失或改由他人负责时才重新选。
local rope = { x = -26, y = 130 }
assert(loot.nearest(rope, drops, 4001022, nil, 5) == drops[4])
assert(loot.nearest(rope, drops, 4001022, nil, 8) == drops[5])
assert(loot.nearest(rope, drops, 4001022, function(d) return d.x < 0 end, 5) == drops[5])
assert(loot.stand(307, 265) == 265 and loot.stand(-307, 265) == -265)
assert(loot.stand(138, 265) == 138 and loot.stand(307) == 307)
-- 九关召唤物恰好是前几关的通行证；凭证落地后才可选。
assert(not loot.nearest(pos, drops, 4001023))
local proof = { object_id = 6, item_id = 4001023, x = 100, y = -100 }
drops[#drops + 1] = proof
assert(not loot.nearest(pos, drops, 4001023))
proof.landed = true
assert(loot.nearest(pos, drops, 4001023) == proof)

-- 二关主图、陷阱房和五关短台：容差两端都能站稳且无需走过箱子转身。
for _, row in ipairs({ { -265, -205, -214 }, { 121, 213, 132 }, { 118, 178, 149 }, { 116, 176, 148 } }) do
    local left, right, x = table.unpack(row)
    local stand = field.box_x({ left = left, right = right }, x)
    assert(stand - 7 > left and stand + 7 < right)
    assert(math.abs(stand - x) > 7 and math.abs(stand - x) + 7 <= 36)
end

-- 指定对象不能绕过普通狩猎对实装、弹种和弹药等级的校验。
local function basic(job, weapon, profile, ammo)
    local inv = { status = "ok", checksums_valid = true, equipped = {}, items = {} }
    if weapon then inv.equipped[1] = { slot = -11, item_id = weapon } end
    if ammo then inv.items[1] = { item_id = ammo, quantity = 1 } end
    local c = { job = job, level = 35, skills_complete = true, skills = {}, attack_profile = profile }
    local world = { character = c, inventory_info = inv }
    local a, why = combat.loadout({ effect_catalog = {} }, world, {}, c)
    local b, err = combat.loadout({ effect_catalog = {} }, world, { object_ids = 7 }, c)
    assert((not a) == not b and why == err)
    return b and b.single.action == "attack"
end
local claw = { weapon_id = 1472032, family = "swordOL", action_set = 7, actions = actions.swordOL }
local bow = { weapon_id = 1452022, family = "bow", action_set = 3, actions = actions.bow }
assert(not basic(110, 1302020))
assert(not basic(110, nil))
assert(not basic(410, 1472032, claw))
assert(not basic(410, 1472032, claw, 2070016))
assert(basic(410, 1472032, claw, 2070000))
assert(not basic(310, 1452022, bow, 2061000))
assert(basic(310, 1452022, bow, 2060000))
print("时空裂缝：分片拾票、保留召唤物、短台破箱站位和普攻条件通过")
