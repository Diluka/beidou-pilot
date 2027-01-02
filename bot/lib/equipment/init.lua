-- 放键与安全位置由主控负责；本模块在提交前重新盘点，独占一笔换装直到核对或超时。
local receipt = require("lib.profession.growth_receipt")
local config = require("lib.config")
local rules = require("lib.equipment.rules")
local M = { need = rules.need, starter_weapon = rules.starter_weapon }

-- 证明随主控重新交接而保留。只追加换下、售出两种记录，不依赖 Wine 覆盖重命名。
-- 记录序号区分先后两次实际换装；已售的内容仍占位，不能把其余副本当作普通清包候选。
local function load_proofs(state)
    local file, _, code = io.open(state.ledger, "rb")
    if not file then
        if code ~= 2 then state.error = "equipment_proofs_unavailable" end
        return
    end
    while true do
        local line, err = file:read("L")
        if not line then
            if err then state.error = "equipment_proofs_unavailable" end
            break
        end
        local serial, actor, fp, slot, dom = line:match("^(%d+) (%d+) ([0-9a-f]+) (%-%d+) ([0-9a-f]+)\n$")
        if serial and tonumber(serial) == state.sequence + 1 and #fp == 32 and #dom == 32 then
            state.sequence = state.sequence + 1
            state.proofs[fp] = {
                id = serial .. "-" .. fp, actor = tonumber(actor), slot = tonumber(slot), dominator = dom,
            }
        else
            local id, subject = line:match("^sold (%d+%-([0-9a-f]+))\n$")
            local proof = state.proofs[subject]
            if not proof or proof.id ~= id or proof.sold then
                state.error = "equipment_proofs_invalid"
                break
            end
            proof.sold = true
        end
    end
    file:close()
end

local function append(state, line)
    local file = io.open(state.ledger, "ab")
    if file then
        local written = file:write(line, "\n")
        if file:close() and written then return true end
    end
    state.error = "equipment_proofs_write_failed"
    return false, state.error
end

function M.new(root)
    local state = { root = root, path = root .. "/equipment.receipt.lua", ledger = root .. "/equipment-proofs.log",
        proofs = {}, sequence = 0 }
    load_proofs(state)
    if state.error then return state end
    local tx, reason = receipt.load(state.path)
    if tx then
        local key, slot, fp, actor, scene = rules.identity(tx.object_ref)
        if not key or slot <= 0 or slot ~= tx.slot or fp ~= tx.fingerprint or actor ~= tx.character_id
            or scene ~= tx.scene_generation or type(tx.destination_slot) ~= "number" or tx.destination_slot >= 0
            or tx.subject and (type(tx.subject) ~= "string" or #tx.subject ~= 32 or tx.subject:find("[^0-9a-f]")
                or tx.sequence ~= state.sequence + 1 and tx.sequence ~= state.sequence) then
            state.error = "equipment_receipt_invalid"
            return state
        end
        -- 新会话不能续用原会话的时钟或输入反馈。只核对实际结果，不再提交。
        tx.started = nil
    end
    state.pending, state.error = tx, reason
    return state
end

function M.inspect(state, game, expected_ref)
    if state.error then return nil, state.error end
    if state.pending then return nil, "equip_confirmation_pending" end
    if state.unknown then return nil, "equip_result_unknown" end
    return rules.plan(state, game, expected_ref)
end

function M.sold(state, id)
    if state.error then return false, state.error end
    local proof = type(id) == "string" and state.proofs[id:match("%-(%x+)$")]
    if not proof or proof.id ~= id or proof.sold then return false, "equipment_proof_unavailable" end
    local ok, reason = append(state, "sold " .. id)
    if ok then proof.sold = true end
    return ok, reason
end

local function publish(state, tx, game)
    local fp = tx.subject
    if not fp then return true end
    -- 写完证明但尚未清除换装收据时重启，复用同一份证明。
    local id = tx.sequence .. "-" .. fp
    if tx.sequence == state.sequence then
        local previous = state.proofs[fp]
        return previous and previous.id == id and previous.dominator == tx.fingerprint
            and previous.slot == tx.destination_slot and previous.actor == tx.character_id, "equipment_proof_mismatch"
    end
    -- 背包只用来生成旧件的出售证明。暂时无法核实就保留旧件，不影响换装结果。
    local snapshot = rules.snapshot(game)
    if not snapshot then return true end
    for _, old in pairs(snapshot.bag) do
        if old and old.fingerprint == fp and old.upgrade_count == 0 then
            local line = ("%d %d %s %d %s"):format(
                tx.sequence, tx.character_id, fp, tx.destination_slot, tx.fingerprint)
            local ok, reason = append(state, line)
            if not ok then return false, reason end
            state.sequence = tx.sequence
            state.proofs[fp] = {
                id = id, actor = tx.character_id, slot = tx.destination_slot, dominator = tx.fingerprint,
            }
            break
        end
    end
    return true
end

local function settle(state, result, reason)
    local cleared, err = receipt.clear(state.path)
    state.pending, state.unknown = nil, nil
    if not cleared then
        state.error = err
        return "unknown", err
    end
    return result, reason
end

local function worn(game, object_ref, destination)
    local target = rules.identity(object_ref)
    if not target then return false end
    for _, item in ipairs(game.inventory.equipped or {}) do
        if (not destination or item.slot == destination) and item.equipment
            and rules.identity(item.equipment.object_ref) == target then return true end
    end
    return false
end

local function poll(state, ctx, tx)
    local game = ctx.game
    local confirmed = worn(game, tx.object_ref, tx.destination_slot)
    local rejected
    if state.pending and tx.started then
        local slot = game.player.status().slots.transaction
        if slot.feedback_session_id == ctx.tick.script_id and slot.effect == "rejected"
            and slot.dispatched == false then
            rejected = slot.reason or "equip_rejected"
        end
        if not confirmed and not rejected and ctx.tick.time - tx.started < 2
            and game.world and game.world.scene_generation == tx.scene_generation
            and game.character and game.character.id == tx.character_id then
            return "pending", "equip_confirmation_pending"
        end
        game.player.stop("owned")
    end
    if confirmed then
        local ok, reason = publish(state, tx, game)
        if ok then return settle(state, "confirmed", "equipment_confirmed") end
        state.error = reason
    elseif rejected then
        return settle(state, "rejected", rejected)
    end
    state.pending, state.unknown = nil, tx
    return "unknown", state.error or "equip_result_unknown"
end

function M.step(state, ctx, expected_ref)
    if state.error then return "unknown", state.error end
    if state.pending or state.unknown then return poll(state, ctx, state.pending or state.unknown) end
    if not config.enabled(state.root, "equip") then return "disabled" end
    local game = ctx.game
    if expected_ref and worn(game, expected_ref) then return "confirmed", "equipment_confirmed" end
    local plan, reason = rules.plan(state, game, expected_ref)
    local item = plan and plan.candidate
    if not item then
        if expected_ref then return "rejected", reason or "purchased_equipment_changed" end
        return "idle", reason or "no_strict_upgrade"
    end
    local c = game.character
    if not c.hp or c.hp <= 0 or c.attacking or not c.action_idle or (game.dialog and game.dialog.dialog_open)
        or (game.shop and game.shop.open) then return "idle", "action_busy" end
    local current = plan.equipped[item.destination_slot]
    local tx = { character_id = plan.character_id, scene_generation = plan.scene_generation, item_id = item.item_id,
        slot = item.slot, object_ref = item.object_ref, fingerprint = item.fingerprint,
        destination_slot = item.destination_slot }
    -- 换用职业武器不表示旧武器已淘汰，不能为跨类换装出具出售证明。
    if current and current.category == item.category and current.upgrade_count == 0 then
        tx.subject, tx.sequence = current.fingerprint, state.sequence + 1
    end
    local saved, err = receipt.record(state.path, tx)
    if not saved then return "rejected", err end
    local accepted, why = game.player.equip(item.object_ref, item.destination_slot)
    if not accepted then return settle(state, "rejected", why or "equip_rejected") end
    tx.started = ctx.tick.time
    state.pending = tx
    return "pending", "equip_requested"
end

return M
