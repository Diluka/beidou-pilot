-- 主控只在确有升级且位置安全时短暂借用输入。商店交易和常驻检查走同一次换装确认。
local config = require("lib.config")
local equipment = require("lib.equipment")
local handoff = require("lib.agent.handoff")
local io_module = require("lib.io")
local protocol = require("lib.agent.protocol")
local refuge = require("lib.agent.idle_refuge")
local M = {}

function M.new(root)
    local settings = config.read_values(root) or {}
    local maps = {}
    for raw in ((settings.resident_equipment_safe_maps or "") .. ","):gmatch("([^,]*),") do
        local id = tonumber(raw:match("^%s*(%d+)%s*$") or "")
        if not id or id <= 0 then maps = {}; break end
        maps[id] = true
    end
    return {state = equipment.new(root), allowed = maps, next_check = 0}
end

local function safe(self, ctx, world)
    local c, data = world.character, ctx.scene and ctx.scene.terrain
    if not world.ready or not c or not c.hp or c.hp <= 0 or not c.x or not c.y or c.attacking
        or not (c.on_ground or c.on_rope) or not world.monsters_complete or not world.mobs
        or not data or data.status ~= "available" or not data.monster_spawns
        or (ctx.game.dialog and ctx.game.dialog.dialog_open) or (ctx.game.shop and ctx.game.shop.open) then return false end
    if #data.monster_spawns == 0 and #world.mobs == 0 then return c.on_ground end
    return self.allowed[world.map_id] and refuge.safe_here(ctx, world)
end

local function release(self, ctx)
    if self.anchor then
        ctx.shared.publish(protocol.EQUIPMENT_TOPIC, false, protocol.STATE_TTL_MS, "role")
        self.anchor = nil
    end
end

function M.step(worker, ctx, world, sessions, busy)
    local self, report, job = worker.gear, worker.report, worker.job
    local now, c = ctx.tick.time, world.character
    if job and (job.equipped or job.equip_skipped or job.equip_error) then return false end
    local expected = job and not job.target and job.purchased_ref or nil
    local enabled = config.enabled(worker.root, "equip")
    local unavailable = not enabled or busy or worker.suppress or worker.feeding or worker.child
        or worker.receipt or worker.live or worker.trade_error or worker.scroll or worker.query
        or (job and (job.kind ~= "supply" or job.returning or job.purchased_ref and not expected
            or job.target and job.target ~= world.map_id))
    if not self.state.pending and not self.state.unknown then
        if unavailable then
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
        if not expected and not self.anchor and now < self.next_check then return false end
        self.next_check = now + 1
        local plan, reason = equipment.inspect(self.state, ctx.game)
        report.protected_equipment = plan and plan.protected
        if not expected and not (plan and plan.candidate) then
            release(self, ctx)
            report.equipment = reason or "watching"
            return false
        end
        if expected then
            self.deadline = self.deadline or now + 5
            if now >= self.deadline then
                release(self, ctx)
                job.equip_error = "purchase_unconfirmed"
                return false
            end
        end
        if not safe(self, ctx, world) then
            release(self, ctx)
            report.equipment = "waiting_safe"
            return expected ~= nil
        end
        local point = self.anchor
        if not point then
            self.anchor = {x = c.x, y = c.y, hp = c.hp, scene = world.scene_generation, start = now}
            report.equipment = "waiting_release"
        elseif point.scene ~= world.scene_generation or c.hp < point.hp or now - point.start > 2 then
            release(self, ctx)
            return expected ~= nil
        end
        if not ctx.shared.publish(protocol.EQUIPMENT_TOPIC, true, protocol.STATE_TTL_MS, "role") then
            release(self, ctx)
            return expected ~= nil
        end
        if not point or not handoff.release(ctx, sessions) or not c.action_idle then return true end
        if c.x ~= point.x or c.y ~= point.y then point.x, point.y = c.x, c.y; return true end
    elseif self.anchor then
        ctx.shared.publish(protocol.EQUIPMENT_TOPIC, true, protocol.STATE_TTL_MS, "role")
    end
    local status, reason = equipment.step(self.state, ctx, expected)
    if report.equipment ~= status or report.equipment_reason ~= reason then
        io_module.event(ctx, "agent/equipment", {status = status, reason = reason, purchased = expected ~= nil})
    end
    report.equipment, report.equipment_reason = status, reason
    if status == "pending" then return true end
    release(self, ctx)
    self.deadline = nil
    if status == "confirmed" then
        if expected then job.equipped = true end
        worker.next_check, self.next_check = 0, 0
        return true
    end
    if expected then job.equip_error = reason or "purchase_unconfirmed" end
    return false
end

return M
