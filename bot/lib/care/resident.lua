-- 常驻照料只认本角色、原槽与出战实例。药栏是登录同步快照，不能当作刚改栏的回执。
local medicine = require("lib.care.medicine")
local io_module = require("lib.io")
local M = {}

local function active_pet(game, facts)
    if not facts or facts.character_id ~= game.character.id or not facts.inventory_complete
        or not facts.active_count or facts.active_count < 1 or not facts.pets then return end
    local slots, active, lowest = {}, 0, nil
    for _, item in ipairs(game.inventory.items) do
        if item.inventory_type == 5 then slots[item.slot] = item.item_id end
    end
    for _, row in ipairs(facts.pets) do
        if slots[row.slot] ~= row.item_id or row.active == nil then return end
        if row.active then
            if not row.instance or not row.fullness or row.fullness < 0 or row.fullness > 100 then return end
            active = active + 1
            if not lowest or row.fullness < lowest.fullness then lowest = row end
        end
    end
    if active == facts.active_count then return lowest end
end

function M.check(self, context, now, owned)
    local game, report = context.game, self.report
    local facts = game.character.pet_care
    if facts and facts.character_id ~= game.character.id then facts = nil end
    local target = owned and active_pet(game, facts)
    report.active_pets = facts and facts.active_count
    report.fullness = target and target.fullness
    report.login_hp_item, report.login_mp_item = facts and facts.login_hp_item, facts and facts.login_mp_item
    local obs = {now = now, owned = owned, supply = self.stock, restocked = self.restocked}
    local feeding = self.feeding
    if feeding then
        local after
        if target and facts.generation == feeding.generation then
            for _, row in ipairs(facts.pets) do
                if row.active and row.instance == feeding.instance and row.slot == feeding.slot then after = row.fullness end
            end
        end
        local confirmed = after and after > feeding.fullness and report.food == feeding.before - 1
        if not confirmed and now - feeding.started < 4 then return end
        obs.result = {seq = feeding.seq, ok = confirmed == true}
        self.feeding = nil
        -- 已受理但结果未知时，不因旧的低饱满度再次投喂；必须看到新一次原槽更新。
        if not confirmed then self.unconfirmed_food = feeding end
        io_module.event(context, "agent/feed", {status = confirmed and "confirmed" or "unconfirmed",
            before = feeding.before, after = report.food, fullness_before = feeding.fullness, fullness_after = after})
    elseif target and not self.job and self.pet.done and not self.suppress and not game.world.dead
        and game.character.hp and game.character.hp > 0 and not (game.dialog and game.dialog.dialog_open)
        and not (game.shop and game.shop.open) then
        local unknown = self.unconfirmed_food
        if unknown and (unknown.instance ~= target.instance or unknown.generation ~= facts.generation
            or unknown.fullness ~= target.fullness) then self.unconfirmed_food = nil end
        if not self.unconfirmed_food then obs.active, obs.fullness = true, target.fullness end
    end
    local action = medicine.step(self.medicine, obs)
    if action and action.kind == "feed" then
        local slot = game.player.status().slots.item
        if not slot.input_action and not slot.protection_releasing and game.player.use_item(action.item_id, "once") then
            self.feeding = {seq = action.seq, started = now, before = action.before, instance = target.instance,
                generation = facts.generation, slot = target.slot, fullness = target.fullness, release = true}
        else
            obs.result = {seq = action.seq, ok = false}
            medicine.step(self.medicine, obs)
        end
    end
    report.medicine, self.restocked = self.medicine.checks, nil
end

return M
