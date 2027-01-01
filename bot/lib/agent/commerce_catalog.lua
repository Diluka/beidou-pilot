-- 版本 3 补给目录的角色部分。只还原物品事实和交易保护，不授予托管权限。
local M = {}
local flags = {"quest", "questItem", "cash", "tradeBlock", "notSale", "only", "onlyEquip", "expireOnLogout",
    "timeLimited", "accountSharable", "setItemID", "superiorEqp", "mcType", "pquest"}
local requirements = {"level", "job", "strength", "dexterity", "intelligence", "luck", "pop"}
local stats = {"strength", "dexterity", "intelligence", "luck", "max_hp", "max_mp", "weapon_attack", "magic_attack",
    "weapon_defense", "magic_defense", "accuracy", "avoidability", "hands", "speed", "jump"}
local effects = { hp=true, mp=true, hpR=true, mpR=true, moveTo=true, stat=true, buff=true, special=true, other=true }

local function split(line)
    if not line then return end
    local fields = {}
    for value in (line .. "\t"):gmatch("([^\t]*)\t") do fields[#fields + 1] = value end
    return fields
end

local function integer(token, minimum, maximum)
    if not token:match("^%-?%d+$") then return end
    local n = tonumber(token)
    if math.type(n) == "integer" and n >= minimum and n <= maximum then return n end
end

local function equipment(f)
    -- 固定字段顺序取自 _equipment_projection；FILETIME 不转浮点。
    local expiration = 6 + #requirements + #stats
    if (#f ~= expiration and #f ~= expiration + 2) or not f[expiration]:match("^%d+$") then return end
    local slot = integer(f[3], -51, -1)
    local remaining = integer(f[4], 0, 2147483647)
    local speed = integer(f[5], 0, 2147483647)
    if not slot or not remaining or not speed or (slot ~= -11 and speed ~= 0) then return end
    local item = {facts_complete=true, ordinary=true, body_slots={slot}, destination_slot=slot,
        remaining_upgrade_slots=remaining, upgrade_count=0, expiration=f[expiration], requirements_known=true, requirements={}}
    -- 旧目录或缺失动作的武器仍可用于背包盘点，但不能据此推断适合职业路线。
    if #f > expiration then
        local action, family = integer(f[expiration + 1], 1, 0xffffffff), f[expiration + 2]
        if slot ~= -11 or not action or #family > 8 or not family:match("^[A-Za-z]+$") then return end
        item.action_set, item.after_image = action, family
    end
    if slot == -11 then
        item.weapon_category = tonumber(f[1]) // 10000
        item.attack_speed = speed
    end
    for i, key in ipairs(requirements) do
        local n = integer(f[5 + i], -2147483648, 2147483647)
        if not n then return end
        item.requirements[key] = n
    end
    for i, key in ipairs(stats) do
        local n = integer(f[5 + #requirements + i], -2147483648, 2147483647)
        if not n then return end
        item[key] = n
    end
    return item
end

local function add(items, f)
    if not f or #f < 2 then return end
    local mask = integer(f[2], 0, (1 << #flags) - 1)
    if not mask then return end
    local info = {known = true}
    for i, key in ipairs(flags) do
        if mask & (1 << (i - 1)) ~= 0 then info[key] = 1 end
    end
    local kind = f[1]
    if kind == "ammo" then
        if #f ~= 5 then return end
        local id = integer(f[3], 2070000, 2339999)
        if not id or items[id] or id // 10000 ~= 207 and id // 10000 ~= 233 then return end
        info.ammo, info.base_price, info.unit_ticks = true, integer(f[4], 0, 2147483647), integer(f[5], 0, 2147483647 * 32)
        if not info.base_price or not info.unit_ticks then return end
        items[id] = {item_id = id, info = info}
        return true
    end
    if kind == "etc" or kind == "plain" or kind == "arrow" then
        -- 同标志的道具共用只读 info。只登记实际读到的 ID，间隙不补齐。
        if kind ~= "etc" then info[kind] = true end
        for i = 3, #f do
            local id = integer(f[i], 2030000, 4999999)
            if not id or items[id] then return end
            local group = id // 10000
            if info.arrow then
                if id // 1000 ~= 2060 and id // 1000 ~= 2061 then return end
            elseif info.plain then
                if group ~= 203 and group ~= 204 and group ~= 210 and group ~= 301 then return end
            elseif id < 4000000 then return end
            items[id] = {item_id = id, info = info}
        end
        return #f > 2
    end
    local id = integer(f[1], 1000000, 2029999)
    if not id or items[id] then return end
    local entry = {item_id = id, info = info}
    if id < 2000000 and #f > 2 then
        entry.equipment = equipment(f)
        if not entry.equipment then return end
    elseif #f > 2 then
        local spec = {}
        for i = 3, #f do
            local key, value = f[i]:match("^(%a+)=(%-?%d+)$")
            if not effects[key] or spec[key] then return end
            local n = integer(value, -2147483648, 2147483647)
            if not n then return end
            if key == "stat" or key == "buff" or key == "special" or key == "other" then
                if n ~= 1 then return end
                spec[key] = true
            else
                spec[key] = n
            end
        end
        entry.spec = spec
    end
    items[id] = entry
    return true
end

function M.read(lines)
    local header = split(lines())
    if not header or #header < 7 or not header[1]:match("^[a-z_]+$") then return end
    local c = {reserved = {}, items = {}, item_ids = {}}
    if header[1] == "starter_weapon" then
        c.starter_weapon = true
    elseif header[1] ~= "ok" then
        c.blocked = header[1]
    end
    -- 目录来源只有无保护记录的默认额度，或被 v1 迁移记录收窄的旧额度。
    if header[2] == "10000" and header[3] == "1000000" then
        c.max_count, c.max_proceeds = 10000, 1000000
    else
        c.max_count = integer(header[2], 1, 2000)
        c.max_proceeds = integer(header[3], 1, 100000)
    end
    c.equipment_max_cost = integer(header[4], 0, math.maxinteger)
    c.equipment_mesos_reserve = integer(header[5], 0, math.maxinteger)
    local reserved, count = integer(header[6], 0, 2147483647), integer(header[7], 0, 2147483647)
    if not c.max_count or not c.max_proceeds or not c.equipment_max_cost or not c.equipment_mesos_reserve
        or not reserved or not count then return end
    for i = 8, #header do
        local id = integer(header[i], 1000000, 4999999)
        if not id or c.item_ids[id] then return end
        c.item_ids[id] = true
    end
    for _ = 1, reserved do
        local fingerprint = lines()
        if not fingerprint or #fingerprint ~= 32 or not fingerprint:match("^[0-9a-f]+$") then return end
        c.reserved[fingerprint] = true
    end
    for _ = 1, count do
        if not add(c.items, split(lines())) then return end
    end
    if not lines() then return c end
end

return M
