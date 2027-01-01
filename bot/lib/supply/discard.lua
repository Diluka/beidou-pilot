-- 普通商店不收的职业增益药。只在补给期间、原版背包可用的安全落点处理。
local jobs = require("lib.profession.skill_templates").adventurer_jobs
local condition = require("lib.agent.condition_items")
local ground = require("lib.agent.idle_refuge")
local drop = require("lib.drop_item")
local trade = require("lib.trade")
local log = require("lib.io")
local M = {}

local function candidate(self, game, p)
    local policy, profession = self.catalog.commerce, game.character.job
    if not policy or policy.blocked or self.trade_error or self.trade_fence or not p.mesos
        or not jobs[profession] or not trade.allowed(self.root, "drop_item") then return end
    -- 恶魔药剂仅加物攻；神秘煮锅的主效果是魔攻，现有状态管理也不将它当物防药。
    -- 有独立功能用途的增强药、不明确的职业保持原样。
    local id = profession // 100 == 2 and 2022282 or 2022283
    if condition.reserved(id) or not p.counts[id] or next(policy.item_ids) and not policy.item_ids[id] then return end
    local item = policy.items[id]
    if not item or not item.info.known or item.info.notSale ~= 1 or not item.spec or not item.spec.stat then return end
    for key in pairs(item.info) do
        if key ~= "known" and key ~= "notSale" then return end
    end
    for key in pairs(item.spec) do
        if key ~= "stat" then return end
    end
    -- lib.drop_item 选本拍有引用的最大一叠。绝不以另一格的数量去拆这叠。
    local source
    for _, row in ipairs(game.inventory.items) do
        if row.item_id == id then
            if row.inventory_type ~= 2 or not row.quantity or row.quantity < 1 then return end
            if row.drop_ref and (not source or row.quantity > source.quantity) then source = row end
        end
    end
    if source and source.quantity <= policy.max_count then return source end
end

function M.plan(self, game, p)
    local row = candidate(self, game, p)
    p.discard = row and row.item_id
    if not row then return end
    local key = ("drop:%d:%d"):format(row.slot, row.item_id)
    p.consume_cleanup = p.consume_cleanup and p.consume_cleanup .. "," .. key or key
    if p.free_slots <= 3 then p.pressure = p.pressure and p.pressure .. "," .. key or key end
    if p.free_slots == 0 then p.full_cleanup = true end
end

local function settle(self, ctx, rejected)
    local fence, job = self.trade_fence, self.job
    fence.settling = true
    local op = fence.operation
    if rejected then
        job.discard_rejected = true
    else
        job.discarded = (job.discarded or 0) + op.count
    end
    self.next_check = 0
    local reason = trade.clear(self)
    log.event(ctx, "agent/trade", {kind = op.kind, item_id = op.item_id, slot = op.slot, count = op.count,
        status = reason or (rejected and "rejected" or "discarded"), reason = rejected})
    return true, reason
end

function M.step(self, ctx)
    local job, p, game = self.job, self.stock, ctx.game
    if not p.discard or job.discard_rejected or self.shop_identity or not ground.confirm_ground(ctx) then return end
    local c, scene, dialog = game.character, game.scene, game.dialog
    local v = c.physics and c.physics.velocity
    -- 原版没有 CUITalk 时 dialog_open 可为空，须核对三个具体窗口信号。
    if not scene.players_complete or not scene.players or #scene.players > 0 or not v or v.x ~= 0 or v.y ~= 0
        or not c.action_idle or not c.drop_gate_open or ctx.tick.control_release_pending
        or not game.shop or game.shop.open ~= false or not dialog or dialog.dialog_open or dialog.script_dialog_open
        or dialog.focused_talk_dialog_open ~= false or dialog.registered_talk_dialog_open ~= false then return end
    local row = candidate(self, game, p)
    if not row or row.item_id ~= p.discard
        or (job.sold or 0) + (job.discarded or 0) + row.quantity > self.catalog.commerce.max_count then return end
    local op = {kind = "drop_item", item_id = row.item_id, slot = row.slot, count = row.quantity,
        expected_total = p.counts[row.item_id]}
    local reason = trade.stage(self, ctx, op, op.expected_total)
    if reason then return true, reason end
    local _, why = drop.step(ctx, op)
    if not op.started then return settle(self, ctx, why or "drop_not_submitted") end
    return true
end

function M.poll(self, ctx)
    local fence, p = self.trade_fence, self.stock
    local op = fence.operation
    if fence.settling or not op.started or not ctx.game.world.ready or ctx.game.world.map_id ~= fence.map_id
        or ctx.game.world.scene_generation ~= fence.scene_generation or ctx.game.character.id ~= fence.character
        or ctx.tick.script_id ~= fence.session then
        return true, "drop_unconfirmed"
    end
    if not p.error and p.counts[op.item_id] ~= false then
        local tx = ctx.game.player.status().slots.transaction
        local denied = not op.sent and tx.feedback_session_id == op.owner and tx.effect == "rejected"
            and tx.dispatched == false and (not tx.input_action or tx.input_action == "drop_item" and tx.session_id == op.owner)
        local status, why = drop.step(ctx, op)
        if denied then return settle(self, ctx, why or "drop_rejected") end
        if status == "failed" then return true, why end
        if status == "success" and not p.slots[op.slot] and (p.counts[op.item_id] or 0) == fence.quantity - op.count then
            return settle(self, ctx)
        end
    end
    -- 未见派发或原槽仍在时只等，不重新调用丢物入口。超时保留原交易收据。
    if ctx.tick.time - fence.started > 6 then return true, "drop_unconfirmed" end
    return false
end

return M
