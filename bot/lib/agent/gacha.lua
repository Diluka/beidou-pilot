-- Web 明确委派的一批高级券。每次交接只点一个地点，下一张由续启的主控重新判断。
local log = require("lib.io")
local receipt = require("lib.profession.growth_receipt")
local windows = require("lib.agent.rewards")
local M = {}

local function inventory(game)
    local inv = game.inventory
    if not inv or inv.status ~= "ok" or not inv.checksums_valid or not inv.unavailable or #inv.unavailable > 0
        or not inv.items or not inv.capacities then return end
    local free, tickets = {}, 0
    for kind = 1, 4 do
        free[kind] = math.tointeger(inv.capacities[tostring(kind)])
        if not free[kind] then return end
    end
    for _, row in ipairs(inv.items) do
        if free[row.inventory_type] then free[row.inventory_type] = free[row.inventory_type] - 1 end
        if row.item_id == 5451000 then
            if row.inventory_type ~= 5 or not row.quantity or row.quantity < 1 then return end
            tickets = tickets + row.quantity
        end
    end
    return math.tointeger(tickets), math.min(table.unpack(free)) > 0
end

function M.finish(self, ctx, status, workflow)
    local job = self.job
    local result = {request_id = job.id, status = status, pool = job.pool, requested = job.count,
        drawn = job.drawn, remaining = job.remaining, prizes = job.prizes, unidentified = job.unidentified,
        workflow = workflow}
    self.report.gacha = result
    if not log.command_result(ctx, job.id, log.encode(result)) then self.report.gacha.status = "result_write_failed" end
    log.event(ctx, "agent/gacha", result)
end

function M.plan(self, ctx)
    local job = self.job
    if os.time() * 1000 >= job.expires_ms then return "gacha_expired" end
    local tickets, room = inventory(ctx.game)
    if not tickets then return "inventory_unavailable" end
    if job.remaining and tickets ~= job.remaining then return "gacha_inventory_changed" end
    job.remaining = tickets
    if tickets == 0 then return "insufficient_tickets" end
    if not room then return "inventory_full" end
    if windows.window_open(ctx.game) then return "window_blocked" end
    self.report.gacha = {request_id = job.id, pool = job.pool, requested = job.count, drawn = job.drawn,
        remaining = tickets, status = "drawing"}
    job.tickets_before = tickets
end

-- 仅接受监督器在调用单券事务前就已拒绝的原始交接。不根据重新登录或余券未变推断失败。
function M.recover(self, ctx)
    local path = self.root .. "/agent-gacha.receipt.lua"
    local pending = receipt.load(path)
    local rejected = ctx.gacha_rejected
    if not pending or not rejected or ctx.handoff_from ~= pending.session or pending.request ~= rejected.id
        or pending.character ~= ctx.game.character.id or pending.drawn ~= rejected.drawn or pending.pool ~= rejected.pool
        or pending.tickets ~= rejected.tickets_before or inventory(ctx.game) ~= pending.tickets then return end
    local ok, reason = receipt.clear(path)
    log.event(ctx, "agent/gacha_rejected", {request_id = rejected.id, drawn = rejected.drawn,
        status = ok and "not_dispatched" or reason})
end

function M.stage(self, ctx)
    local reason = M.plan(self, ctx)
    if reason then return reason end
    local job = self.job
    local ok = receipt.record(self.root .. "/agent-gacha.receipt.lua", {session = ctx.tick.script_id,
        character = ctx.game.character.id, request = job.id, drawn = job.drawn, pool = job.pool, tickets = job.tickets_before})
    if not ok then return "gacha_unconfirmed" end
end

-- 在接收下一条指令前结算已派发的单张。失败、停止或被取代都不重放上一次点选。
function M.settle(self, ctx, response)
    local job, result = self.job, response.result
    local path = self.root .. "/agent-gacha.receipt.lua"
    local pending = receipt.load(path)
    if not pending or pending.session ~= response.previous_session or pending.character ~= response.character_id
        or pending.character ~= ctx.game.character.id or pending.request ~= job.id or pending.drawn ~= job.drawn
        or pending.tickets ~= job.tickets_before or pending.pool ~= job.pool or response.operation.pool ~= job.pool
        or result.map_id ~= ctx.game.world.map_id or result.scene_generation ~= ctx.game.world.scene_generation then
        return "gacha_unconfirmed"
    end
    local tickets = inventory(ctx.game)
    if result.status == "rejected" and not result.ok and tickets == pending.tickets then
        if not receipt.clear(path) then return "gacha_unconfirmed", result.workflow end
        return result.reason or "gacha_rejected", result.workflow
    end
    if not result.ok or result.status ~= "drawn"
        or result.tickets_before ~= pending.tickets or result.remaining ~= pending.tickets - 1
        or tickets ~= result.remaining then return "gacha_unconfirmed", result.workflow end
    if not receipt.clear(path) then return "gacha_unconfirmed" end
    job.drawn, job.remaining = job.drawn + 1, tickets
    -- 交接只允许标量和小表；百次的物品号串也不超过 800 字节。
    if result.item_id then
        job.prizes = (job.prizes or "") .. ("%d;"):format(result.item_id)
    else
        job.unidentified = (job.unidentified or 0) + 1
    end
    log.event(ctx, "agent/gacha_draw", {request_id = job.id, drawn = job.drawn, pool = job.pool,
        remaining = tickets, item_id = result.item_id})
    if job.drawn == job.count then return "completed" end
    if tickets == 0 then return "insufficient_tickets" end
end

return M
