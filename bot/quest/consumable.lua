-- @tick.gear 4
-- /work/bot/quest/consumable.conf: item_id, character_id, map_id, scene_generation (decimal integers).
-- A session submits once only. Results describe dispatch, never game effect.
local config = require("lib.config")
local management = require("lib.quest.management")

local function main(context)
    local state, player = context.state, context.game.player
    if state.consumable_result then return state.consumable_result[1], state.consumable_result[2] end
    local function finish(status, reason)
        player.use_item(nil)
        state.consumable_result = {status, reason}
        return status, reason
    end
    if state.consumable_submitted then
        local status = player.status()
        local item = status.slots and status.slots.item
        local reason = "dispatch_unknown"
        if item and item.input_action == "use_item" and item.input_item_id == state.consumable_item
            and item.session_id == context.tick.script_id and item.feedback_session_id == context.tick.script_id
            and item.dispatched == true then
            reason = "dispatched"
        end
        return finish(reason == "dispatched" and "done" or "failed", reason)
    end
    -- 已提交时只核对回执并清槽，不能把切换开关误报成未派发。
    local root = config.root(context)
    if not config.enabled(root, "quest") then return finish("failed", "management_disabled") end
    local file = io.open(root .. "/quest/consumable.conf", "r")
    if not file then return finish("failed", "invalid_config") end
    local values, valid = {}, true
    for line in file:lines() do
        if not line:match("^%s*$") and not line:match("^%s*#") then
            local key, value = line:match("^%s*([%w_]+)%s*=%s*([^%s=]+)%s*$")
            if not key or (key ~= "item_id" and key ~= "character_id" and key ~= "map_id" and key ~= "scene_generation" and key ~= "instance_id") or values[key] then
                valid = false
            elseif key == "instance_id" then values[key] = value
            elseif value:match("^%d+$") then values[key] = tonumber(value)
            else valid = false end
        end
    end
    file:close()
    for _, key in ipairs({"item_id", "character_id", "map_id"}) do
        if not values[key] or values[key] < 1 or values[key] > 2147483647 then valid = false end
    end
    if not values.instance_id or not values.scene_generation or values.scene_generation < 0 or values.scene_generation > 2147483647 then valid = false end
    if not valid then return finish("failed", "invalid_config") end
    if not management.item_enabled(root, values.item_id) then return finish("failed", "management_disabled") end
    local scene, world = context.scene, context.game.world
    if not scene or not world or world.ready ~= true or scene.character_id ~= values.character_id
        or scene.map_id ~= values.map_id or world.map_id ~= values.map_id
        or scene.instance_id ~= values.instance_id or world.instance_id ~= values.instance_id
        or scene.scene_generation ~= values.scene_generation or world.scene_generation ~= values.scene_generation
        or context.tick.scene_generation ~= values.scene_generation then
        return finish("failed", "identity_mismatch")
    end
    local inventory = context.game.inventory
    if type(inventory) ~= "table" or inventory.status ~= "ok" or inventory.checksums_valid ~= true
        or type(inventory.items) ~= "table" or type(inventory.unavailable) ~= "table" or #inventory.unavailable > 0
        or type(inventory.capacities) ~= "table" then return finish("failed", "inventory_unknown") end
    local capacity = inventory.capacities["2"] or inventory.capacities[2]
    if type(capacity) ~= "number" or capacity < 1 or capacity % 1 ~= 0 then return finish("failed", "inventory_unknown") end
    local total, slots = 0, {}
    for _, item in ipairs(inventory.items) do
        if type(item.inventory_type) ~= "number" or item.inventory_type % 1 ~= 0 or item.inventory_type < 1 or item.inventory_type > 5 then
            return finish("failed", "inventory_unknown")
        end
        if item.inventory_type == 2 then
            if type(item.slot) ~= "number" or item.slot < 1 or item.slot > capacity or item.slot % 1 ~= 0 or slots[item.slot]
                or type(item.item_id) ~= "number" or item.item_id % 1 ~= 0
                or type(item.quantity) ~= "number" or item.quantity < 1 or item.quantity % 1 ~= 0 then
                return finish("failed", "inventory_unknown")
            end
            slots[item.slot] = true
            if item.item_id == values.item_id then total = total + item.quantity end
        end
    end
    if total ~= 1 then return finish("failed", "inventory_quantity_not_one") end
    state.consumable_item = values.item_id
    state.consumable_submitted = true
    local accepted = player.use_item(values.item_id)
    if not accepted then return finish("failed", "draft_rejected") end
    return nil
end
