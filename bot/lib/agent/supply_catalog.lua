-- 只在装载时读取。首行：协议版本、食品 ID、物品行数、商店行数。
local commerce = require("lib.agent.commerce_catalog")
local M = {}

local function parse(text)
    if not text or text:sub(-1) ~= "\n" then return end
    local lines = text:gmatch("([^\n]*)\n")
    local function row()
        local line = lines()
        if not line then return end
        local fields = {}
        for token in (line .. "\t"):gmatch("([^\t]*)\t") do
            if not token:match("^%d+$") then return end
            local value = tonumber(token)
            if not value or value > 2147483647 then return end
            fields[#fields + 1] = value
        end
        return fields
    end

    local header = row()
    if not header or #header ~= 4 or header[2] ~= 2120000 or header[3] == 0 then return end
    -- 版本 2 只有原版物品，仍能按当前背包核对两栏和喂食，但不能据此导航选店。
    local extended = header[1] == 3
    if not (extended or header[1] == 1 and header[4] > 0 or header[1] == 2 and header[4] == 0) then return end
    local result = { food_id = header[2], items = {}, shops = {} }
    local known, locations = {}, {}
    for i = 1, header[3] do
        local fields = row()
        if not fields or #fields < 7 then return end
        local id, stack, level, hp, mp, hpR, mpR = table.unpack(fields)
        if known[id] or stack == 0 then return end
        local group = id // 10000
        local ammo = group == 207 or group == 233
        local mixed = group >= 200 and group <= 202 and fields[8] == 1
        if #fields ~= ((ammo or mixed) and 8 or 7) then return end
        local item = { item_id = id, req_level = level }
        if group >= 200 and group <= 202 then
            if hp + mp + hpR + mpR == 0 then return end
            item.recovery = { hp = hp, mp = mp, hpR = hpR, mpR = mpR }
            item.mixed = mixed
        elseif hp + mp + hpR + mpR ~= 0 or (group ~= 206 and group ~= 207 and group ~= 233
            and id ~= 2030000 and id ~= result.food_id) then
            return
        end
        if ammo then
            if fields[8] > 1 then return end
            item.recharge_priced = fields[8] == 1
            item.base_stack_max = stack
            item.basic = id == 2070000 or id == 2330000
        else
            item.stack_max = stack
        end
        known[id] = true
        result.items[i] = item
    end
    for i = 1, header[4] do
        local fields = row()
        if not fields or #fields < 5 then return end
        local last = 4 + fields[4]
        if extended and last >= #fields or not extended and last ~= #fields then return end
        local map, npc, shop = fields[1], fields[2], fields[3]
        local location = map .. ":" .. npc
        if npc == 0 or shop == 0 or locations[location] then return end
        locations[location] = true
        local ids, recharge = {}, false
        for j = 5, last do
            if not known[fields[j]] or (j > 5 and fields[j] <= fields[j - 1]) then return end
            ids[j - 4] = fields[j]
            if fields[j] == 2070000 or fields[j] == 2330000 then recharge = true end
        end
        local accepts, equipment = {}, {}
        if extended then
            local mask = fields[last + 1]
            -- 低三位是装备、消耗、其他。充值和设置栏分别占用 8 和 16。
            if mask > 31 then return end
            if mask & 8 ~= 0 then recharge = true end
            if mask & 16 ~= 0 then accepts[3] = true end
            for _, kind in ipairs({1, 2, 4}) do
                if mask & kind ~= 0 then accepts[kind] = true end
            end
            for j = last + 2, #fields do
                if fields[j] // 1000000 ~= 1 or (j > last + 2 and fields[j] <= fields[j - 1]) then return end
                equipment[#equipment + 1] = fields[j]
            end
            if last == 4 and mask == 0 and #equipment == 0 then return end
        end
        result.shops[i] = {map_id=map, npc_id=npc, shop_id=shop, items=ids, recharge=recharge,
            accepts=accepts, equipment=equipment}
    end
    if extended then
        result.commerce = commerce.read(lines)
        if not result.commerce then return end
        return result
    end
    if not lines() then return result end
end

function M.read(path)
    if type(path) ~= "string" or path == "" then return nil, "supply_catalog_unavailable" end
    local file = io.open(path, "rb")
    if not file then return nil, "supply_catalog_unavailable" end
    local text = file:read("*a")
    file:close()
    local catalog = parse(text)
    if not catalog then return nil, "supply_catalog_invalid" end
    return catalog
end

return M
