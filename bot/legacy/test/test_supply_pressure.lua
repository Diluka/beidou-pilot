local pressure = require("legacy.lib.supply_pressure")
local binding = {safe_map = 2, hunt_map = 3, plan_revision = "1796129000123456789"}
local character = {id = 7, max_hp = 300, max_mp = 700}
local plan = {character_id = 7, max_hp = 300, max_mp = 700, safe_map = 2, hunt_map = 3,
    plan_revision = binding.plan_revision, weapon_category = 145,
    red_item = 2000001, red_target = 1000, blue_item = 2000002, blue_target = 400,
    arrow_item = 2060000, arrow_target = 1000}
local stock = {
    {inventory_type = 2, item_id = plan.red_item, quantity = 50},
    {inventory_type = 2, item_id = plan.blue_item, quantity = 20},
    {inventory_type = 2, item_id = plan.arrow_item, quantity = 50},
}
local bow = {slot = -11, item_id = 1452002}
local inventory = {status = "ok", checksums_valid = true, items = stock, equipped = {bow}, capacities = {["2"] = 24}}
local function check() return pressure.check(plan, binding, character, inventory) end
assert(check().status == "full", "each exact 5% boundary is not low")
for index, role in ipairs({"red", "blue", "arrow"}) do
    local item = stock[index]
    item.quantity = item.quantity - 1
    local result = check()
    assert(result.status == "low" and #result.items == 1 and result.items[1].kind == role)
    assert(result.items[1].target == plan[role .. "_target"] and result.items[1].quantity == item.quantity)
    item.quantity = item.quantity + 1
end
plan.blue_item, plan.blue_target = plan.red_item, 1000
assert(check().status == "full", "a shared item never aggregates the per-role target")
plan.blue_target = 1001
assert(check().items[1].kind == "blue", "compare quantity times 20 to the unrounded target")
plan.blue_target = 1000
stock[1].quantity = nil
assert(check().reason == "inventory_unavailable", "unobserved stack is not empty")
stock[1].quantity = 50
stock[3] = nil
assert(check().items[1].quantity == 0, "a missing item in a complete consume list is empty")
inventory.checksums_valid = false
assert(check().status == "error" and not check().items, "invalid inventory is not an empty bag")
inventory.checksums_valid = true
inventory.unavailable = {"Inventory array changed during observation: 2"}
assert(check().status == "error" and not check().items, "checksum validity alone cannot establish absent stock")
inventory.unavailable = {}
inventory.capacities["2"] = nil
assert(check().status == "error" and not check().items, "missing consume bag is not an empty consume bag")
inventory.capacities["2"] = 24
bow.item_id = 1452003
assert(check().items[1].kind == "arrow", "same-category upgrade keeps the ammo plan")
bow.item_id = 1462003
assert(check().reason == "ammo_plan_stale", "a bow plan cannot request arrows for a crossbow")
plan.weapon_category, plan.arrow_item = 146, 2061000
assert(check().items[1].item_id == 2061000, "a crossbow can request bolts independently")
plan.weapon_category, bow.item_id = 147, 1472000
assert(check().reason == "ammo_unsupported")
plan.weapon_category, bow.item_id = 149, 1492000
assert(check().reason == "ammo_unsupported")
plan.weapon_category, bow.item_id = 130, 1302000
assert(check().status == "full", "a known non-ammo weapon skips the ammo role")
inventory.equipped = {}
plan.weapon_category = 0
assert(check().status == "full", "complete empty weapon slot skips the ammo role")
inventory.equipped = nil
assert(check().reason == "weapon_unavailable")
stock[1].quantity = 49
local partial = check()
assert(partial.status == "low" and partial.unknown.arrow == "weapon_unavailable", "an unknown weapon does not hide known low stock")
binding.plan_revision = "1796129000123456790"
assert(check().reason == "plan_stale", "nanosecond plan revisions compare exactly")
print("per-role supply pressure: ok")
