-- 药栏和食品只排需求；被选中时再从当前背包、宠物和授权生成单笔请求。
local pool = require("lib.agent.goal_pool")
local feeding = require("lib.care.feeding")
local medicine = require("lib.care.medicine")
local config = require("lib.config")
local supplies = require("lib.supply.plan")
local M = {}
local goals = {
    pet_hp = {key = "hp", priority = 60},
    pet_mp = {key = "mp", priority = 61},
    feed = {key = "feed", priority = 70},
}

local function blocked(self, game, id)
    if self.feeding or self.job or self.suppress or not self.pet.done or not game.world.ready or game.world.dead
        or not game.character.hp or game.character.hp <= 0 or game.dialog and game.dialog.dialog_open
        or game.shop and game.shop.open then return true end
    if id ~= "feed" then return self.busy end
    local item = game.player.status().slots.item
    return item.input_action or item.protected or item.protection_releasing or not game.world.scene_generation
        or not game.world.map_id
end

local function facts(self, game, target, stock)
    local pet = game.character.pet_care
    return {
        supply = stock,
        owned = target ~= nil and config.enabled(self.root, "pet"),
        active = target and self.unconfirmed_food[target.instance] ~= pet.generation,
        instance = target and tonumber(target.instance),
        fullness = target and target.fullness,
        slots = pet and {hp = pet.hp_item, mp = pet.mp_item},
        configurable = medicine.configurable(self.root, game, target),
    }
end

function M.observe(self, context, now, has_pet)
    local game, state = context.game, self.medicine
    local target, original = feeding.pets(game, self.feeding)
    self.report.fullness = target and target.fullness
    if self.feeding then
        -- 只核销或撤回原意图，不在采样中提交新输入。
        local result = feeding.poll(self, context, config.enabled(self.root, "pet") and target, original, self.stock)
        if result then
            medicine.settle(state, result)
            if now >= state.next_feed then state.next_feed = now + state.interval end
        end
    end
    local obs = facts(self, game, target, self.stock)
    obs.owned, obs.now, obs.restocked = has_pet and obs.owned, now, self.restocked
    medicine.observe(state, obs)
    self.report.medicine, self.restocked = state.checks, nil
    for id, goal in pairs(goals) do
        if state.due[goal.key] then
            pool.offer(self.pool, id, goal.priority, blocked(self, game, id)).owner = "medicine"
        else
            pool.remove(self.pool, id)
        end
    end
end

function M.step(self, context, id)
    local game, state = context.game, self.medicine
    pool.remove(self.pool, id)
    if blocked(self, game, id) then return end
    local stock = supplies.plan(game, self.catalog, true, nil, nil, config.enabled(self.root, "manuals"), self.stock.demand)
    if stock.error then return end
    local target = feeding.pets(game)
    local obs = facts(self, game, target, stock)
    obs.now = context.tick.time
    local action = medicine.step(state, obs, goals[id].key)
    if not action then return end
    if id == "feed" then
        if not feeding.begin(self, context, action, target) then
            state.pending, state.checks.feed = nil, "deferred"
        end
        return
    end
    local slot
    for index, row in pairs(stock.slots) do
        if row.item_id == action.item_id and row.quantity and row.quantity > 0 and (not slot or index < slot) then
            slot = index
        end
    end
    if not slot then
        state.checks[action.slot] = "no_target"
        return
    end
    return {kind = "start_care", request = {kind = id, item_id = action.item_id, slot = slot,
        pet_id = target.item_id, instance = obs.instance, previous = obs.slots[action.slot]}}
end

return M
