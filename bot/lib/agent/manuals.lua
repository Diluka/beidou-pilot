-- 闲时补给：指导书换药和付费扩格分别授权，绝不为腾空书槽而开书。
local config = require("lib.config")
local idle = require("lib.agent.idle_refuge")
local rewards = require("lib.agent.rewards")
local supplies = require("lib.supply.plan")
local receipt = require("lib.profession.growth_receipt")
local M = {}

function M.allowed(root, kind)
    if kind == "expand" then return config.enabled(root, "expand") and config.enabled(root, "cash") end
    return kind == "redeem" and config.enabled(root, "manuals")
end

local function ready(worker, kind)
    local path = worker.root .. "/agent-" .. kind
    local pending, err = receipt.load(path .. ".receipt.lua")
    if pending or err then
        worker.report[kind] = err or "unconfirmed"
        return false
    end
    local last, invalid = receipt.load(path .. ".last.lua")
    if invalid or last and math.type(last.next_at) ~= "integer" then
        worker.report[kind] = invalid or "invalid_cooldown"
        return false
    end
    return not last or os.time() >= last.next_at
end

-- 上限沿用补给计划的单瓶半量门槛。一次至多一组；另一种药积压时一起缩量。
local function batch(game, p)
    local ids, counts = supplies.reward_potions, p.counts
    if not counts[2430033] or counts[2430033] <= 0 or counts[ids.hp] == false or counts[ids.mp] == false then return end
    local needed = false
    for name in pairs(ids) do
        local maximum, role = game.character["max_" .. name], p.roles[name]
        if maximum and maximum > 0 and maximum <= 600
            and (role and not role.safe or p.unknown[name] == "medicine_unavailable") then
            needed = true
        end
    end
    if not needed then return end
    local hp, mp = counts[ids.hp] or 0, counts[ids.mp] or 0
    local n = math.min(counts[2430033], (100 - math.max(hp, mp)) // 10)
    if n < 1 then return end

    -- 1.12 默认每堆 100；小批内召回石和百宝券最多各需一格。未知数量不算余量。
    local inv = game.inventory
    local etc, cash = inv.capacities["4"], inv.capacities["5"]
    if not etc or not cash then return end
    local stones, tickets, cures = 0, 0, 0
    for _, row in ipairs(inv.items) do
        if row.inventory_type == 4 then etc = etc - 1 end
        if row.inventory_type == 5 then cash = cash - 1 end
        local room = math.max(0, 100 - (row.quantity or 100))
        if row.item_id == 4006001 then stones = stones + room
        elseif row.item_id == 5451000 then tickets = tickets + room
        elseif row.item_id == 2050004 then cures = cures + room end
    end
    if etc <= 0 then n = math.min(n, stones // 2) end
    if cash <= 0 then n = math.min(n, tickets) end
    if n < 1 then return end
    -- 不能预借扣书释放的格子；红蓝各有库存时本批必能塞进它们原有的堆。
    local spare = p.free_slots - 4 - (hp > 0 and 0 or 1) - (mp > 0 and 0 or 1)
    if spare < 0 or spare == 0 and cures < 1 then return nil, true end
    return spare == 0 and math.min(n, cures) or n
end

function M.plan(worker, ctx, p)
    local redeem, expand = M.allowed(worker.root, "redeem"), M.allowed(worker.root, "expand")
    if not (redeem or expand) or not p or p.error or not idle.confirm_ground(ctx)
        or rewards.window_open(ctx.game) then return end
    local ui = ctx.game.ui
    if not ui or ui.status ~= "ok" or not ui.windows then return end
    for _, win in ipairs(ui.windows) do
        local kind = win.vtables and win.vtables[1]
        if win.inventory or win.skills or kind == "0xb389e8" or kind == "0xb38a70" then return end
    end
    local shortage = p.free_slots <= 3
    if redeem and not shortage then
        local count, limited = batch(ctx.game, p)
        if (count or limited) and ready(worker, "redeem") then
            if count then return {kind = "redeem", count = math.tointeger(count)} end
            shortage = limited
        end
    end
    local capacity = math.tointeger(ctx.game.inventory.capacities["2"])
    if shortage and expand and capacity <= 88 and ready(worker, "expand") then
        return {kind = "expand", capacity = capacity}
    end
end

-- 先记未决再唤醒。主控重启、回执丢失或跨日都不能被当作一笔新交易。
function M.stage(worker, ctx, op)
    local current = M.plan(worker, ctx, supplies.plan(ctx.game, worker.catalog, false))
    if not current or current.kind ~= op.kind or current.count ~= op.count or current.capacity ~= op.capacity then
        return "stock_changed"
    end
    local path = worker.root .. "/agent-" .. op.kind
    local last, err = receipt.load(path .. ".last.lua")
    if err then return err end
    if last then
        local _, reason = receipt.clear(path .. ".last.lua")
        if reason then return reason end
    end
    local _, reason = receipt.record(path .. ".receipt.lua", {session = ctx.tick.script_id,
        character_id = ctx.game.character.id, count = op.count, capacity = op.capacity, created_at = os.time()})
    return reason
end

function M.settle(worker, ctx, response)
    local op, result = response.operation, response.result
    local path = worker.root .. "/agent-" .. op.kind
    local pending, err = receipt.load(path .. ".receipt.lua")
    if err then return err end
    if not pending or pending.session ~= response.previous_session or pending.character_id ~= response.character_id
        or pending.count ~= op.count or pending.capacity ~= op.capacity
        or response.character_id ~= ctx.game.character.id
        or result.map_id ~= ctx.game.world.map_id or result.scene_generation ~= ctx.game.world.scene_generation
        or not result.ok and result.status ~= "rejected" then return "unconfirmed" end
    local now = os.time()
    local next_at = now + 300
    if op.kind == "expand" and result.ok then next_at = ((now + 28800) // 86400 + 1) * 86400 - 28800 end
    -- 冷却先写、未决后清，中途停止不会放开下一次消费。
    local _, reason = receipt.record(path .. ".last.lua", {next_at = next_at, session = pending.session})
    if reason then return reason end
    local _, failure = receipt.clear(path .. ".receipt.lua")
    return failure or result.reason or result.status
end

return M
