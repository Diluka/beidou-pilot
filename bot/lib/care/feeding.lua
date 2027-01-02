-- 物品槽只接收食品 ID。原宠物与原食品槽用于核验，不传给动作层。
local io_module = require("lib.io")
local M = {}

-- 喂完后最低值可能已换宠；同时找出原实例，不能拿新的最低值当回执。
function M.pets(game, pending)
    local facts = game.character.pet_care
    if not facts or facts.character_id ~= game.character.id or facts.inventory_complete ~= true
        or not facts.generation or facts.generation <= 0 or not facts.pets then return end
    local cash, seen = {}, {}
    for _, item in ipairs(game.inventory.items) do
        if item.inventory_type == 5 and item.item_id // 10000 == 500 then
            if not item.slot or item.slot <= 0 or cash[item.slot] then return end
            cash[item.slot] = item.item_id
        end
    end
    local count, lowest, tied, original = 0
    for _, row in ipairs(facts.pets) do
        if not cash[row.slot] or cash[row.slot] ~= row.item_id or type(row.active) ~= "boolean"
            or type(row.instance) ~= "string" or not row.instance:match("^[1-9]%d*$") or seen[row.instance] then return end
        cash[row.slot], seen[row.instance] = nil, true
        if row.active then
            if not row.fullness or row.fullness < 0 or row.fullness > 100 then return end
            count = count + 1
            if not lowest or row.fullness < lowest.fullness then
                lowest, tied = row, false
            elseif row.fullness == lowest.fullness then
                tied = true
            end
            if pending and row.instance == pending.instance and row.slot == pending.pet_slot
                and row.item_id == pending.pet_id and facts.generation == pending.generation then original = row end
        end
    end
    if not next(cash) and count == facts.active_count then return not tied and lowest or nil, original end
end

function M.begin(self, context, action, target)
    local game = context.game
    local player = game.player
    local slot = player.status().slots.item
    if slot.input_action or slot.protected or slot.protection_releasing then return end
    -- 与原版物品入口一致，取遍历中第一组有余量的同号食品。
    for _, item in ipairs(game.inventory.items) do
        if item.inventory_type == 2 and item.item_id == action.item_id and item.quantity > 0 then
            if not player.use_item(action.item_id) then return end
            self.feeding = {seq = action.seq, started = context.tick.time, character_id = game.character.id,
                generation = game.character.pet_care.generation,
                instance = target.instance, pet_slot = target.slot, pet_id = target.item_id, fullness = target.fullness,
                item_id = action.item_id, slot = item.slot, slot_before = item.quantity, before = action.before}
            return true
        end
    end
end

local rejected = {inventory_unavailable = true, item_not_in_inventory = true, active_pet_unavailable = true,
    native_context_unavailable = true, item_use_blocked = true, item_context_changed = true,
    transaction_input_busy = true, state_unavailable_or_dead = true,
    ["unsupported: pet_food_entry_changed"] = true}

function M.poll(self, context, target, original, stock)
    local tx, game, now = self.feeding, context.game, context.tick.time
    local player = game.player
    local same_character = game.character and game.character.id == tx.character_id
    local after, quantity, fullness
    if stock and not stock.error then
        local row = stock.slots[tx.slot]
        after = stock.roles and stock.roles.food and stock.roles.food.have
        if not row then quantity = 0 elseif row.item_id == tx.item_id then quantity = row.quantity end
    end
    if original then fullness = original.fullness end
    local observed = same_character and (stock ~= nil or original ~= nil)
    local age, unsent, reason = now - tx.started, false
    if not tx.dispatched then
        local slot, session = player.status().slots.item, context.tick.script_id
        local own = slot.feedback_session_id == session
        local failed = own and (slot.effect == "rejected" or rejected[slot.reason])
        if slot.session_id == session and slot.input_action == "use_item" and slot.input_item_id == tx.item_id then
            tx.dispatched = own and slot.dispatched == true
            if not tx.dispatched and not failed and age < 1 and observed and target == original
                and fullness == tx.fullness and quantity == tx.slot_before and after == tx.before
                and not (game.dialog and game.dialog.dialog_open) and not (game.shop and game.shop.open) then return end
            unsent = own and slot.dispatched == false
            player.use_item(nil)
        elseif not slot.input_action and failed and slot.dispatched == false then
            -- 原生准入拒绝会清空意图，但反馈仍属于提交会话。未派发时不锁死后续喂食。
            unsent = true
        end
        if unsent then reason = slot.reason end
    end
    -- 饱满度上升或食品数量减少，任一发生即可确认本次喂食。
    local consumed = (after ~= nil and after < tx.before) or (quantity ~= nil and quantity < tx.slot_before)
    local fed = consumed or (fullness ~= nil and fullness > tx.fullness)
    if not fed and observed and age < 4 then return end
    self.feeding = nil
    -- 仅明确未发才允许下轮再试。归属丢失或效果不全时，同一代次的原宠不再投喂。
    if not fed and not unsent then self.unconfirmed_food[tx.instance] = tx.generation end
    io_module.event(context, "agent/feed", {status = fed and "fed" or unsent and "not_dispatched" or "unconfirmed",
        automatic = true, dispatched = tx.dispatched, reason = reason,
        item_id = tx.item_id, instance = tx.instance, slot = tx.slot, slot_before = tx.slot_before, slot_after = quantity,
        before = tx.before, after = after, fullness_before = tx.fullness, fullness_after = fullness})
    return {seq = tx.seq, ok = fed == true}
end

return M
