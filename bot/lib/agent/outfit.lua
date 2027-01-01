-- 主控只在确有升级且位置安全时短暂借用输入。商店交易和常驻检查走同一次换装确认。
local config = require("lib.config")
local activity = require("lib.agent.activity")
local equipment = require("lib.equipment")
local handoff = require("lib.agent.handoff")
local hunt_order = require("lib.agent.hunt_order")
local io_module = require("lib.io")
local pool = require("lib.agent.goal_pool")
local protocol = require("lib.agent.protocol")
local refuge = require("lib.agent.idle_refuge")
local displacement = require("lib.movement.displacement")
local M = {}

function M.new(root)
    return {state = equipment.new(root), next_check = 0}
end

local function release(self, ctx)
    if self.anchor then
        ctx.shared.publish(protocol.EQUIPMENT_TOPIC, false, protocol.STATE_TTL_MS, "role")
        self.anchor = nil
    end
end

-- 只暂记物品号和目标部位。原槽、对象引用和属性都可能在等待时变化，不能据此提交。
function M.observe(worker, ctx)
    local self, report, now = worker.gear, worker.report, ctx.tick.time
    if self.state.pending or self.state.unknown then return end
    if not config.enabled(worker.root, "equip") then
        pool.remove(worker.pool, "equip")
        release(self, ctx)
        report.equipment_candidate, report.equipment_slot, report.equipment_need = nil, nil, nil
        report.equipment, report.equipment_reason = "disabled", nil
        self.next_check = 0
        return
    end
    local same_scene = self.scene == ctx.game.world.scene_generation
    if now < self.next_check and not self.anchor and same_scene then return end
    self.next_check, self.scene = now + 1, ctx.game.world.scene_generation
    local plan, reason = equipment.inspect(self.state, ctx.game, worker.job and worker.job.purchased_ref)
    local item = plan and plan.candidate
    report.protected_equipment, report.equipment_need = plan and plan.protected, plan and plan.starter_weapon
    -- 登录与日常更新共用盘点；首次有效快照才算完成自检，商店续启不算新登录。
    if ctx.agent_login and not self.login_checked and plan then
        self.login_checked = true
        io_module.event(ctx, "agent/equipment", {status = "login_checked", item_id = item and item.item_id,
            need = plan.starter_weapon})
    end
    if not item then
        pool.remove(worker.pool, "equip")
        release(self, ctx)
        report.equipment_candidate, report.equipment_slot = nil, nil
        report.equipment, report.equipment_reason = reason or "watching", nil
        return
    end
    if not same_scene or report.equipment_candidate ~= item.item_id or report.equipment_slot ~= item.destination_slot then
        io_module.event(ctx, "agent/equipment", {status = "candidate", item_id = item.item_id,
            destination_slot = item.destination_slot})
        if not self.anchor then report.equipment, report.equipment_reason = "waiting_safe", "waiting_activity" end
    end
    report.equipment_candidate, report.equipment_slot = item.item_id, item.destination_slot
    self.recheck_position = true
    if not worker.job then pool.offer(worker.pool, "equip", pool.BACKGROUND, "waiting_activity") end
end

function M.step(worker, ctx, world, sessions, busy)
    local self, report, job = worker.gear, worker.report, worker.job
    local now, c = ctx.tick.time, world.character
    local expected = job and not job.target and job.purchased_ref or nil
    local enabled = config.enabled(worker.root, "equip")
    local unavailable = not enabled or busy or worker.suppress or worker.feeding or worker.child
        or worker.receipt or worker.live or worker.trade_error or worker.scroll or worker.query
        or (job and (job.kind ~= "supply" or job.returning or job.purchased_ref and not expected
            or job.target and job.target ~= world.map_id))
    if not self.state.pending and not self.state.unknown then
        if job then
            pool.remove(worker.pool, "equip") -- 到店整备和购装归本趟补给，不和自己排队。
            if job.equipped or job.equip_skipped or job.equip_error then return false end
        end
        if unavailable then
            if enabled and not job and report.equipment_candidate then
                pool.offer(worker.pool, "equip", pool.BACKGROUND, "waiting_activity")
            end
            release(self, ctx)
            if not enabled then
                self.deadline = nil
                report.equipment, report.equipment_reason = "disabled", nil
                -- 购入实例和钱包已核对。留在背包，不把跳过穿戴报告成已换装。
                if expected then job.equip_skipped = true end
            end
            if expected and worker.trade_error then job.equip_error = "purchase_unconfirmed" end
            return false
        end
        if not expected and not report.equipment_candidate then return false end
        if expected then
            self.deadline = self.deadline or now + 5
            if now >= self.deadline then
                release(self, ctx)
                -- 未派发，实物留给下一次常驻盘点，不阻塞已成交的补给行程。
                self.deadline, job.equip_skipped = nil, true
                return false
            end
        end
        local current = not job and activity.snapshot(ctx, world)
        local travel = current and current.kind == "hunt" and current.phase == "travel"
        local reason
        if current and current.kind ~= "idle" and not travel and not (current.phase == "wait"
            and (current.kind == "hunt" or current.kind == "follow")) then
            reason = "waiting_activity"
        elseif not c or not c.action_idle or c.attacking or not c.on_ground or c.on_rope
            or not ctx.game.character.drop_gate_open or (ctx.game.dialog and ctx.game.dialog.dialog_open)
            or (ctx.game.shop and ctx.game.shop.open) then
            -- 与退券共用原版背包预检。关闭或未知时不占事务槽，不暂停其他执行体。
            reason = "inventory_busy"
        elseif not job and not handoff.release(ctx, sessions) then
            reason = "waiting_activity"
        elseif travel then
            -- 只借地面路段自然交接的一拍。原版动作空闲不代表方向已放开，也不代表可以打断起跳。
            local state = ctx.state.agent_manager
            local motion, order = hunt_order.continuation(ctx, state, world)
            local coord = state.coord
            local movement = ctx.shared.read(protocol.state_topic("movement"))
            local edge = movement and movement.value.edge
            if motion ~= "travel" or order.scope_seq ~= (coord and coord.live and coord.scope_seq)
                or edge ~= "walk" and edge ~= "step" then
                reason = "waiting_activity"
            elseif refuge.map_risk(ctx) == nil then
                reason = "observation_unavailable"
            elseif not displacement.clear(world, c.x, c.x, c.y) then
                reason = "nearby_threat" -- 赶路时只是本拍让行，不据此要求回城整备。
            end
        elseif report.equipment_reason == "unsafe_position" and not self.recheck_position and not job then
            return false -- 下次盘点再检查野外地形。
        else
            -- 仅在已确认有风险的地图复核脚下平台。缺少观察不能触发外出整备。
            self.recheck_position = nil
            local risk = refuge.map_risk(ctx)
            if risk == nil then reason = "observation_unavailable"
            elseif risk and not refuge.safe_here(ctx, world) then reason = "unsafe_position" end
        end
        if not job then
            local goal = pool.offer(worker.pool, "equip", pool.BACKGROUND, reason)
            if not reason and pool.first(worker.pool) ~= goal then reason = "waiting_priority" end
        end
        if reason then
            release(self, ctx)
            -- 本拍补给已盘点。首次确认没有安全落点后，下拍让补给复核职业入门武器需求。
            if not job and reason == "unsafe_position" and report.equipment_reason ~= reason then worker.next_check = 0 end
            report.equipment, report.equipment_reason = "waiting_safe", reason
            if reason == "inventory_busy" and job and job.before_shop_until then return now < job.before_shop_until end
            return expected ~= nil
        end
        local point = self.anchor
        if not point then
            self.anchor = {x = c.x, y = c.y, hp = c.hp, scene = world.scene_generation, start = now}
            report.equipment, report.equipment_reason = "waiting_release", nil
        elseif point.scene ~= world.scene_generation or c.hp < point.hp or now - point.start > 2 then
            release(self, ctx)
            return expected ~= nil
        end
        if not ctx.shared.publish(protocol.EQUIPMENT_TOPIC, true, protocol.STATE_TTL_MS, "role") then
            release(self, ctx)
            return expected ~= nil
        end
        if not travel then
            if not point or not handoff.release(ctx, sessions) then return true end
            if c.x ~= point.x or c.y ~= point.y then point.x, point.y = c.x, c.y; return true end
        end
    elseif self.anchor then
        ctx.shared.publish(protocol.EQUIPMENT_TOPIC, true, protocol.STATE_TTL_MS, "role")
    end
    pool.remove(worker.pool, "equip")
    local status, reason = equipment.step(self.state, ctx, expected)
    if report.equipment ~= status or report.equipment_reason ~= reason then
        io_module.event(ctx, "agent/equipment", {status = status, reason = reason, purchased = expected ~= nil})
    end
    report.equipment, report.equipment_reason = status, reason
    report.equipment_candidate, report.equipment_slot = nil, nil
    if status == "pending" then return true end
    release(self, ctx)
    self.deadline = nil
    if status == "confirmed" then
        if expected then job.equipped = true end
        worker.next_check, self.next_check = 0, 0
        return true
    end
    if expected then
        if status == "unknown" then job.equip_error = reason or "equip_result_unknown"
        else job.equip_skipped = true end
    end
    return false
end

return M
