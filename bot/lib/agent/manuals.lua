-- 闲时或补给途中按需换药。扩格始终需要独立的扩格和点券授权。
local config = require("lib.config")
local idle = require("lib.agent.idle_refuge")
local rewards = require("lib.agent.rewards")
local supplies = require("lib.supply.plan")
local trade = require("lib.supply.trade")
local feeding = require("lib.care.feeding")
local medicine = require("lib.care.medicine")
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

-- 每本同时给两种药，按较大的缺口算本数；单批至多十本，余量由商店补。
local function batch(root, game, p, supply)
    local ids, counts = supplies.reward_potions, p.counts
    if not counts[2430033] or counts[2430033] <= 0 or counts[ids.hp] == false or counts[ids.mp] == false then return end
    local configurable = medicine.configurable(root, game, feeding.pets(game))
    local needed, pet_needed = 0, false
    for name, id in pairs(ids) do
        local role = p.roles[name]
        if configurable and configurable[name] and (counts[id] or 0) == 0 then
            needed, pet_needed = 10, true
        elseif supply and p.demand and p.manual_roles[name] and role then
            needed = math.max(needed, math.min(10, (role.missing + 9) // 10))
        elseif p.manual_roles[name] and (role and not role.safe or p.unknown[name] == "medicine_unavailable") then
            needed = math.max(needed, (100 - (counts[id] or 0)) // 10)
        end
    end
    local n = math.min(counts[2430033], needed)
    if n < 1 then return end

    -- 1.12 默认每堆 100；小批内召回石和百宝券最多各需一格。未知数量不算余量。
    local inv = game.inventory
    local etc, cash = inv.capacities["4"], inv.capacities["5"]
    if not etc or not cash then return end
    local stones, tickets, cures, hp, mp = 0, 0, 0, 0, 0
    for _, row in ipairs(inv.items) do
        if row.inventory_type == 4 then etc = etc - 1 end
        if row.inventory_type == 5 then cash = cash - 1 end
        local room = math.max(0, 100 - (row.quantity or 100))
        if row.item_id == 4006001 then stones = stones + room
        elseif row.item_id == 5451000 then tickets = tickets + room
        elseif row.item_id == 2050004 then cures = cures + room
        elseif row.item_id == ids.hp then hp = hp + room
        elseif row.item_id == ids.mp then mp = mp + room end
    end
    if etc <= 0 then n = math.min(n, stones // 2) end
    if cash <= 0 then n = math.min(n, tickets) end
    if n < 1 then return end
    -- 每种药本批至多新用一格，不预借扣书释放的格子，也不能与商店同名药合堆。
    local reserve = supply and p.demand and trade.slots_needed(p, 0)
    for count = n, 1, -1 do
        local slots = (hp < count * 10 and 1 or 0) + (mp < count * 10 and 1 or 0) + (cures < count and 1 or 0)
        -- 不能为开书占掉本来能买齐的一小时物资（尤其是弹药）的最后空位。
        if slots <= p.free_slots and (not reserve or reserve > p.free_slots
            or slots + trade.slots_needed(p, count) <= p.free_slots) then return count, pet_needed end
    end
end

-- 野外只判断到店后能否扩格，绝不在这里开窗。实际消费还须确认商店有货且清包后仍装不下。
function M.can_expand(worker, ctx, p, staging)
    local job = worker.job
    return p.demand and p.free_slots == 0 and not job.manual_only and (not job.expand_attempted or staging)
        and not job.out_of_budget and (p.mesos or 0) > (job.return_fare or 0)
        and M.allowed(worker.root, "expand") and ctx.game.inventory.capacities["2"] <= 88
        and trade.slots_needed(p) > 0 and ready(worker, "expand")
end

function M.plan(worker, ctx, p, supply, staging)
    local job = worker.job
    local redeem = M.allowed(worker.root, "redeem") and (not job or not job.manual_attempted or staging == "redeem")
    local expand = M.allowed(worker.root, "expand") and (not supply or job and job.full_shop)
    if not (redeem or expand) or not p or p.error or not idle.confirm_ground(ctx)
        or rewards.window_open(ctx.game) then return end
    local ui = ctx.game.ui
    if not ui or ui.status ~= "ok" or not ui.windows then return end
    for _, win in ipairs(ui.windows) do
        local kind = win.vtables and win.vtables[1]
        if win.inventory or win.skills or kind == "0xb389e8" or kind == "0xb38a70" then return end
    end
    if redeem then
        local count, pet_needed = batch(worker.root, ctx.game, p, supply)
        if count and ready(worker, "redeem") then
            return {kind = "redeem", count = math.tointeger(count)}, pet_needed
        end
    end
    if not expand or p.free_slots > 3 then return end
    local capacity = math.tointeger(ctx.game.inventory.capacities["2"])
    if supply and M.can_expand(worker, ctx, p, staging == "expand")
        or not supply and capacity <= 88 and ready(worker, "expand") then
        return {kind = "expand", capacity = capacity}
    end
end

-- 先记未决再唤醒。主控重启、回执丢失或跨日都不能被当作一笔新交易。
function M.stage(worker, ctx, op)
    local p = supplies.plan(ctx.game, worker.catalog, false, nil, nil, M.allowed(worker.root, "redeem"), worker.stock.demand)
    local current = M.plan(worker, ctx, p, worker.job.kind == "supply", op.kind)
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
    return failure or result.reason or result.status, not failure
end

return M
