-- Evaluate the host planner's selected roles; this observer never selects items or writes inputs.
local M = {}

local function integer(value)
    return type(value) == "number" and math.tointeger(value) or nil
end

function M.check(plan, binding, character, inventory)
    if not plan or not binding then return {status = "error", reason = "plan_unavailable"} end
    if not character or not integer(character.id) or character.id <= 0
        or not integer(character.max_hp) or not integer(character.max_mp) then
        return {status = "error", reason = "character_unavailable"}
    end
    if plan.character_id ~= character.id or plan.max_hp ~= character.max_hp or plan.max_mp ~= character.max_mp
        or plan.hunt_map ~= binding.hunt_map or plan.safe_map ~= binding.safe_map
        or plan.plan_revision ~= binding.plan_revision then
        return {status = "error", reason = "plan_stale"}
    end
    if not inventory or inventory.status ~= "ok" or inventory.checksums_valid ~= true or type(inventory.items) ~= "table"
        or type(inventory.capacities) ~= "table" or not integer(inventory.capacities["2"])
        or inventory.unavailable and #inventory.unavailable > 0 then
        return {status = "error", reason = "inventory_unavailable"}
    end

    local equipped = type(inventory.equipped) == "table" and inventory.equipped or nil
    local weapon = equipped and 0 or nil
    for _, item in ipairs(equipped or {}) do
        if item.slot == -11 then
            local id = integer(item.item_id)
            if weapon ~= 0 or not id or id < 1000000 or id >= 2000000 then weapon = nil; break end
            weapon = id // 10000
        end
    end
    local ammo = (weapon == 145 or weapon == 146) and "ordinary"
        or (weapon == 147 or weapon == 149) and "unsupported" or nil
    local weapon_reason = not weapon and "weapon_unavailable"
        or weapon ~= plan.weapon_category and "ammo_plan_stale"
        or ammo == "unsupported" and "ammo_unsupported" or nil
    local roles = (not weapon_reason and ammo == "ordinary") and {"red", "blue", "arrow"} or {"red", "blue"}
    local unknown, lows = {}, {}
    if weapon_reason then unknown.arrow = weapon_reason end
    for _, role in ipairs(roles) do
        local id, target = integer(plan[role .. "_item"]), integer(plan[role .. "_target"])
        if not id or id < 2000000 or id >= 3000000 or not target or target < 1 or target > 0x7fffffff then
            unknown[role] = "target_unavailable"
        else
            local quantity = 0
            for _, item in ipairs(inventory.items) do
                if item.item_id == id then
                    local count = integer(item.quantity)
                    if item.inventory_type ~= 2 or not count or count < 0 or count > 0x7fffffff then
                        unknown[role] = "inventory_unavailable"
                        break
                    end
                    quantity = quantity + count
                end
            end
            if not unknown[role] and quantity * 20 < target then
                lows[#lows + 1] = {kind = role, item_id = id, quantity = quantity, target = target,
                    threshold = (target + 19) // 20}
            end
        end
    end
    if #lows > 0 then return {status = "low", reason = "low", items = lows, unknown = unknown} end
    local reason = unknown.red or unknown.blue or unknown.arrow
    if reason then return {status = "error", reason = reason, unknown = unknown} end
    return {status = "full", reason = "full"}
end

return M
