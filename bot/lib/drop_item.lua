-- 每笔丢物用一个 {item_id, count}，逐拍传回同一个表。只管本人一叠物品，不管队友拾取。
local M = {}

local function finish(op, status, reason)
    op.result, op.reason = status, reason
    return status, reason
end

local function ground_drop(ctx, op)
    local scene = ctx.game.scene
    if not op.drops_complete or not scene or type(scene.drops) ~= "table" then return false end
    if op.map_id ~= ctx.game.world.map_id then return false end
    for _, drop in ipairs(scene.drops) do
        if drop.item_id == op.item_id and drop.object_id and not op.drop_ids[drop.object_id] then return true end
    end
    return false
end

function M.step(ctx, op)
    if op.result then return op.result, op.reason end
    local g, tick = ctx.game, ctx.tick
    local c, p, inv = g.character, g.player, g.inventory
    if op.started then
        if op.owner ~= tick.script_id or op.actor ~= c.id then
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
                -- 回执可能随换图被清空；仍按背包减少或地面新掉落核对，不重发。
                op.sent, op.lost = true, true
            elseif not tx.dispatched then
                return "pending", "drop_wait_dispatch"
            else
                -- 原版已调用，撤下本次输入。之后只核对扣减，不因回执清空或迟到而重发。
                op.sent = true
                p.stop("owned")
            end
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
        -- 背包中该物品总量减少，或原地出现新的同号掉落，任一即可确认。
        if total < op.before then return finish(op, "success") end
        if ground_drop(ctx, op) then return finish(op, "success") end
        if op.lost and tick.time - op.started > 6 then return finish(op, "failed", "drop_receipt_lost") end
        return "pending", "drop_wait_inventory"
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
    local drop_ids, drops_complete = {}, false
    local scene = g.scene
    if scene and type(scene.drops) == "table" then
        drops_complete = scene.drops_complete == true
        for _, drop in ipairs(scene.drops) do
            if drop.object_id then drop_ids[drop.object_id] = true end
        end
    end
    op.owner, op.actor, op.map_id = tick.script_id, c.id, g.world.map_id
    op.started, op.tab, op.slot = tick.time, source.inventory_type, source.slot
    op.before, op.remaining = total, source.quantity - op.count
    op.drop_ids, op.drops_complete = drop_ids, drops_complete
    return "pending", "drop_wait_dispatch"
end

return M
