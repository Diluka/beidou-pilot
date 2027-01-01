-- 只累计实际狩猎时间。按分钟滚动，不把上次库存、原生观察或跨会话时间写入历史。
local defaults = require("defaults")
local ammo = require("lib.ammo")
local supplies = require("lib.supply.plan")
local M = {}

local MINUTE, GAP, WINDOW = 60000, 3000, 10
local HEADER, ROW = "<c3I4i2B", "<I4I4I4I4dd"

-- 检出等长损坏，避免数量字段的单字节错误被放大成进货量。
local function checksum(text)
    local sum = 0
    for i = 1, #text do sum = sum + i * text:byte(i) end
    return string.pack("<I4", sum)
end

local function restore(path, character)
    local file = io.open(path, "rb")
    if not file then return end
    local text = file:read(string.packsize(HEADER) + WINDOW * string.packsize(ROW) + 4 + 1)
    file:close()
    if not text or #text < string.packsize(HEADER) + 4 or checksum(text:sub(1, -5)) ~= text:sub(-4) then return end
    local version, id, family, n, pos = string.unpack(HEADER, text)
    if version ~= "HU1" or id ~= character or n < 1 or n > WINDOW or #text ~= pos - 1 + n * string.packsize(ROW) + 4
        or not (family == -1 or family == 0 or family == 207 or family == 233 or family == 2060 or family == 2061) then
        return
    end
    local history = {family = family}
    for i = 1, n do
        local ms, hp, mp, shots, red, blue, next_pos = string.unpack(ROW, text, pos)
        if ms == 0 or ms >= MINUTE + GAP or i < n and ms < MINUTE
            or not (red >= 0 and red < math.huge and blue >= 0 and blue < math.huge) then return end
        history[i] = {ms = ms, hp = hp, mp = mp, ammo = shots, red = red, blue = blue}
        pos = next_pos
    end
    return history
end

function M.new(root)
    return {root = root, histories = {}}
end

local function history_for(state, id)
    local history = state.histories[id]
    if not history then
        local path = state.root .. "/hunt-usage-" .. math.tointeger(id) .. ".dat"
        history = restore(path, id) or {}
        history.path, state.histories[id] = path, history
    end
    return history
end

local function save(history, id)
    local rows = {string.pack(HEADER, "HU1", id, history.family, #history)}
    for _, b in ipairs(history) do
        rows[#rows + 1] = string.pack(ROW, b.ms, b.hp, b.mp, b.ammo, b.red, b.blue)
    end
    -- 只有本角色主控读写，直接覆盖，避免 Wine 的 rename 不能替换旧文件。
    local text = table.concat(rows)
    local file = io.open(history.path, "wb")
    if not file then return false end
    local written = file:write(text, checksum(text))
    if not file:close() or not written then return false end
    history.dirty = nil
    return true
end

function M.flush(state)
    state.previous = nil
    local ok = true
    for id, history in pairs(state.histories) do
        if history.dirty and not save(history, id) then ok = false end
    end
    return ok
end

-- 上限变化（如增益结束）也会使当前值下降，不把这次变化当成受伤或耗蓝。
local function doses(before, value, maximum, threshold)
    if not before or not value or not maximum or maximum <= 0 then return 0 end
    return math.max(0, before - value) * 100 / (maximum * (100 - threshold))
end

function M.observe(state, game, p, catalog, now, hunt_id)
    local prev = state.previous
    state.previous = nil
    if not hunt_id or not p or p.error or not p.weapon_id or not p.map_id then return end
    local c, world = game.character, game.world
    if not world.ready or world.in_game == false or not c.hp or c.hp <= 0 or not c.level
        or game.shop and game.shop.open or game.dialog and game.dialog.dialog_open then return end
    for _, count in pairs(p.counts) do
        if count == false then return end
    end

    local id, weapon = p.character_id, p.weapon_id // 10000
    local family = supplies.ammo_family(p.weapon_id) or -1
    local ms = math.floor(now * 1000 + 0.5)
    state.previous = {id = id, hunt = hunt_id, map = p.map_id, scene = world.scene_generation, ms = ms,
        weapon = weapon, family = family, counts = p.counts, hp = c.hp, mp = c.mp, max_hp = c.max_hp, max_mp = c.max_mp}
    if not prev or prev.id ~= id or prev.hunt ~= hunt_id or prev.map ~= p.map_id or prev.scene ~= world.scene_generation
        or prev.weapon ~= weapon or prev.family ~= family or ms <= prev.ms or ms - prev.ms > GAP then return end

    local history = history_for(state, id)
    if history.family ~= family then
        history = {family = family, path = history.path}
        state.histories[id] = history
    end
    local b = history[#history]
    if not b or b.ms >= MINUTE then
        b = {ms = 0, hp = 0, mp = 0, ammo = 0, red = 0, blue = 0}
        history[#history + 1] = b
        if #history > WINDOW then table.remove(history, 1) end
    end
    b.ms = b.ms + ms - prev.ms
    if prev.max_hp == c.max_hp then b.red = b.red + doses(prev.hp, c.hp, c.max_hp, defaults.pot_hp) end
    if prev.max_mp == c.max_mp then b.blue = b.blue + doses(prev.mp, c.mp, c.max_mp, defaults.pot_mp) end
    for item_id, before in pairs(prev.counts) do
        local used = before - (p.counts[item_id] or 0)
        if used > 0 then
            local item = catalog.by_id[item_id]
            local r = item and not item.mixed and item.recovery
            local arrow = item_id // 1000
            if r then
                local hp = (r.hp or 0) > 0 or (r.hpR or 0) > 0
                local mp = (r.mp or 0) > 0 or (r.mpR or 0) > 0
                -- 双恢复药以喝药前较空的一栏为准，不能把同一瓶记两次。
                if hp and mp and prev.mp and prev.max_hp and prev.max_mp then
                    hp = prev.hp * prev.max_mp <= prev.mp * prev.max_hp
                end
                if hp then b.hp = b.hp + used elseif mp then b.mp = b.mp + used end
            elseif (family == 207 or family == 233) and item_id // 10000 == family and ammo.usable(c.level, item_id)
                or (arrow == family or family == 0 and (arrow == 2060 or arrow == 2061))
                    and (not item or (item.req_level or 0) <= c.level) then
                b.ammo = b.ammo + used
            end
        end
    end
    history.dirty = true
    if b.ms >= MINUTE then return save(history, id) end
end

function M.targets(state, character_id)
    if not character_id then return end
    local history = history_for(state, character_id)
    local ms, hp, mp, shots, red, blue = 0, 0, 0, 0, 0, 0
    for _, b in ipairs(history) do
        ms, hp, mp, shots = ms + b.ms, hp + b.hp, mp + b.mp, shots + b.ammo
        red, blue = red + b.red, blue + b.blue
    end
    if ms < MINUTE then return end
    -- 扣血与喝药常落在不同拍，整段取大，避免重复计算。
    -- 多次相加的分数剂量可能只比整数多出浮点尾差。
    local function target(count) return math.ceil(count * 7200000 / ms - 1e-9) end
    local result = {seconds = ms / 1000, hp = target(math.max(hp, red)), mp = target(math.max(mp, blue))}
    if history.family ~= -1 then result.family, result.ammo = history.family, target(shots) end
    return result
end

return M
