-- 每笔丢物用一个 {item_id, count}，逐拍传回同一个表。只管本人一叠物品，不管队友拾取。
local M = {}

local function finish(op, status, reason)
    op.result, op.reason = status, reason
    return status, reason
end

function M.step(ctx, op)
    if op.result then return op.result, op.reason end
    local g, tick = ctx.game, ctx.tick
    local c, p, inv = g.character, g.player, g.inventory
    if op.started then
        if op.owner ~= tick.script_id or op.actor ~= c.id or op.scene ~= g.world.scene_generation then
            return finish(op, "failed", "drop_context_changed")
        end
        if not op.sent then
            local tx = p.status().slots.transaction
            local mine = tx.feedback_session_id == op.owner
            local current = mine and tx.input_action == "drop_item" and tx.session_id == op.owner
            if mine and (current or not tx.input_action) and tx.effect == "rejected" and tx.dispatched == false then
                p.stop("owned")
                if tx.reason == "drop_gate_interrupted" or tx.reason == "drop_native_gate_closed"
                    or tx.reason == "drop_input_busy" then
                    -- 只有原版明确没派发，才允许下一拍按新库存重新选择。
                    op.started = nil
                    return "pending", tx.reason
                end
                return finish(op, "failed", tx.reason)
            end
            if not current then
                -- 本会话的原意图已撤下或被替换，不能无限等一个已丢失的回执，更不能重发。
                if mine and tx.reason == "native_input_cleared" or tick.time - op.started > 6 then
                    return finish(op, "failed", "drop_receipt_lost")
                end
                return "pending", "drop_wait_dispatch"
            end
            if not tx.dispatched then return "pending", "drop_wait_dispatch" end
            -- 原版已调用，撤下本次输入。之后只核对扣减，不因回执清空或迟到而重发。
            op.sent = true
            p.stop("owned")
        end
    else
        if type(op.item_id) ~= "number" or not math.tointeger(op.item_id) or op.item_id <= 0
            or type(op.count) ~= "number" or not math.tointeger(op.count) or op.count < 1 or op.count > 32767 then
            return finish(op, "failed", "drop_request_invalid")
        end
        if not c.on_ground or not c.action_idle or not c.drop_gate_open or tick.control_release_pending then
            return "pending", "drop_busy"
        end
    end

    if inv.status ~= "ok" or not inv.checksums_valid or #inv.unavailable ~= 0 then
        return "pending", "drop_inventory_unavailable"
    end
    local total, remaining, source = 0, 0, nil
    for _, item in ipairs(inv.items) do
        if op.started and item.inventory_type == op.tab and item.slot == op.slot then
            if item.item_id ~= op.item_id then return finish(op, "failed", "drop_slot_changed") end
            remaining = item.quantity
        end
        if item.item_id == op.item_id then
            total = total + item.quantity
            if item.drop_ref and (not source or item.quantity > source.quantity) then source = item end
        end
    end
    if op.started then
        if total == op.before and remaining == op.remaining + op.count then return "pending", "drop_wait_inventory" end
        if remaining ~= op.remaining or total ~= op.before - op.count then
            return finish(op, "failed", "drop_count_changed")
        end
        return finish(op, "success")
    end

    if op.expected_total and total ~= op.expected_total then return finish(op, "failed", "drop_source_changed") end
    if not source or source.slot <= 0 or source.quantity < op.count then
        return finish(op, "failed", "drop_source_unavailable")
    end
    local ok, reason = p.drop_item(source.drop_ref, math.tointeger(op.count))
    if not ok then
        if reason == "input_busy" then return "pending", reason end
        return finish(op, "failed", reason)
    end
    op.owner, op.actor, op.scene = tick.script_id, c.id, g.world.scene_generation
    op.started, op.tab, op.slot = tick.time, source.inventory_type, source.slot
    op.before, op.remaining = total, source.quantity - op.count
    return "pending", "drop_wait_dispatch"
end

return M
