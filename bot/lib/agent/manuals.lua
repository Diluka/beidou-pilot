-- 闲时或补给途中按需换药。扩格始终需要独立的扩格和点券授权。
local config = require("lib.config")
local idle = require("lib.agent.idle_refuge")
local rewards = require("lib.agent.rewards")
local supplies = require("lib.supply.plan")
local restock = require("lib.supply.restock")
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
    -- 冷却限制下一轮；本轮上一批已核销且仍是最新一笔，才允许立即续兑。
    return not last or os.time() >= last.next_at or kind == "redeem" and worker.job
        and worker.job.redeemed_session and worker.job.redeemed_session == last.session
end

local function stacks(quantity, room)
    return math.max(0, (quantity - room + 99) // 100)
end

-- 每本同时给红蓝各十瓶。只为有效缺口开书，不按单次上限固定兑换。
local function batch(root, game, p, supply)
    local ids, counts = supplies.reward_potions, p.counts
    if not counts[2430033] or counts[2430033] <= 0 or counts[ids.hp] == false or counts[ids.mp] == false then return end
    local configurable = medicine.configurable(root, game, feeding.pets(game))
    local needed, pet_needed = 0, false
    for name, id in pairs(ids) do
        local role = p.roles[name]
        if configurable and configurable[name] and (counts[id] or 0) == 0 then
            pet_needed = true
        end
        if supply and p.manual_roles[name] and role then
            needed = math.max(needed, p.manual_missing or role.missing)
        elseif p.manual_roles[name] and (role and not role.safe or p.unknown[name] == "medicine_unavailable") then
            needed = math.max(needed, 100 - (counts[id] or 0))
        end
    end
    if pet_needed then needed = math.max(needed, 100) end
    local n = math.min(counts[2430033], 100, (needed + 9) // 10)
    if n < 1 then return end

    -- 1.12 五种奖励每堆 100。先抵同号余堆，未知数量不算余量。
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
    n = math.min(n, (stones + etc * 100) // 2, tickets + cash * 100)
    if n < 1 then return end
    -- 整堆边界会使占格跳变。从最大有用批量倒查，优先保住能装下的两小时，
    -- 空间不够则先保一小时；不预借扣书才能释放的槽。
    local tier, reserve
    if supply and p.demand then
        if (p.mesos or 0) > (p.return_fare or 0) and restock.slots_needed(p) <= p.free_slots then
            tier = "target"
        elseif restock.slots_needed(p, "hour") <= p.free_slots then
            tier = "hour"
        else
            tier = "low"
        end
        reserve = math.max(p.free_slots, restock.slots_needed(p, tier))
    end
    for count = n, 1, -1 do
        local slots = stacks(count * 10, hp) + stacks(count * 10, mp) + stacks(count, cures)
        if slots <= p.free_slots and (not reserve or slots + restock.slots_needed(p, tier, count) <= reserve) then
            return count, pet_needed
        end
    end
end

-- 野外只判断到店后能否扩格，绝不在这里开窗。实际消费还须确认商店有货且清包后仍装不下。
function M.can_expand(worker, ctx, p, staging)
    local job = worker.job
    return p.demand and not job.manual_only and (not job.expand_attempted or staging)
        and not job.out_of_budget and (p.mesos or 0) > (job.return_fare or 0)
        and M.allowed(worker.root, "expand") and ctx.game.inventory.capacities["2"] <= 88
        and restock.slots_needed(p) > p.free_slots and ready(worker, "expand")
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
        local count, pet_needed = batch(worker.root, ctx.game, p, supply and not (job and job.manual_only))
        if count and ready(worker, "redeem") then
            return {kind = "redeem", count = math.tointeger(count)}, pet_needed
        end
    end
    if not expand then return end
    local capacity = math.tointeger(ctx.game.inventory.capacities["2"])
    if supply and M.can_expand(worker, ctx, p, staging == "expand")
        or not supply and p.free_slots <= 3 and capacity <= 88 and ready(worker, "expand") then
        return {kind = "expand", capacity = capacity}
    end
end

-- 先记未决再唤醒。主控重启、回执丢失或跨日都不能被当作一笔新交易。
function M.stage(worker, ctx, op)
    local p = supplies.plan(ctx.game, worker.catalog, false, nil, nil, M.allowed(worker.root, "redeem"), worker.stock.demand)
    p.return_fare = worker.job.return_fare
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
        or result.ok and op.kind == "redeem" and result.count ~= op.count
        or result.ok and op.kind == "expand" and result.capacity_after ~= op.capacity + 8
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
