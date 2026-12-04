local pressure = require("legacy.lib.supply_pressure")
local M = {}
local OWNER, TOPIC = "resident-supply", "bot.supply_status"
local roles = {"red", "blue", "arrow"}
local identity = {hunt_map = true, safe_map = true, plan_revision = true}
local fields = {version = true, character_id = true, max_hp = true, max_mp = true,
    hunt_map = true, safe_map = true, plan_revision = true, weapon_category = true,
    red_item = true, red_target = true, blue_item = true, blue_target = true, arrow_item = true, arrow_target = true}

local function read_config(path, allowed, strict)
    local file = io.open(path, "r")
    if not file then return nil end
    local values, invalid = {}, false
    for line in file:lines() do
        if not line:match("^%s*$") and not line:match("^%s*#") then
            local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
            if key and allowed[key] then
                if values[key] ~= nil or not value:match("^%d+$") then invalid = true
                elseif key == "plan_revision" then values[key] = value
                else values[key] = math.tointeger(value); invalid = invalid or values[key] == nil end
            elseif strict then invalid = true end
        end
    end
    file:close()
    return values, invalid
end

function M.observe(root, character, inventory)
    local binding, binding_invalid = read_config(root .. "/plan.conf", identity, false)
    if binding_invalid then return {status = "error", reason = "invalid_map_binding"} end
    if not binding or not binding.hunt_map or not binding.safe_map then
        return {status = "not_configured", reason = "not_configured"}
    end
    binding.plan_revision = binding.plan_revision or "0"
    local plan, invalid = read_config(root .. "/supply.conf", fields, true)
    if not plan or plan.version == nil then return {status = "not_configured", reason = "supply_plan_required"} end
    if invalid or plan.version ~= 2 then return {status = "error", reason = "invalid_supply_plan"} end
    return pressure.check(plan, binding, character, inventory)
end

function M.publish(ctx, world, character, result)
    local fact = {status = result.status, reason = result.reason, character_id = character.id,
        map_id = world.map_id, scene_generation = world.scene_generation}
    for _, item in ipairs(result.items or {}) do
        local key = item.kind .. "_"
        fact[key .. "item"], fact[key .. "quantity"], fact[key .. "target"] = item.item_id, item.quantity, item.target
    end
    for kind, reason in pairs(result.unknown or {}) do fact[kind .. "_unknown"] = reason end
    ctx.shared.publish(TOPIC, fact, 1500, "scene")
    return fact
end

function M.current(ctx, world)
    if not ctx.shared then return {status = "not_configured", reason = "not_configured"} end
    local entry = ctx.shared.read(TOPIC)
    local fact = entry and entry.session_id == OWNER and entry.value
    local character = world.character
    if not fact or not character or fact.character_id ~= character.id or fact.map_id ~= world.map_id
        or fact.scene_generation ~= world.scene_generation then
        return {status = "error", reason = "supply_observation_unavailable"}
    end
    local result = {status = fact.status, reason = fact.reason, unknown = {}}
    for _, role in ipairs(roles) do
        local key = role .. "_"
        result.unknown[role] = fact[key .. "unknown"]
        local target = fact[key .. "target"]
        if target then
            result.items = result.items or {}
            result.items[#result.items + 1] = {kind = role, item_id = fact[key .. "item"],
                quantity = fact[key .. "quantity"], target = target, threshold = (target + 19) // 20}
        end
    end
    return result
end

return M
