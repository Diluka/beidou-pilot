-- 按秒调度日常照料。新宠、补给完成只触发两栏复核，不提前喂食。
-- 库存与采购共用 supply 计划；只取实际在包的 hp_item/mp_item，不用计划购买的物品代替。
local catalog = require("lib.care.catalog")
local pet = require("lib.care.pet")
local M = {}

-- 开书和装药看同一只出战宠物、当前挂件和药栏，登录快照不能替代。
function M.configurable(root, game, target)
    local facts = game.character.pet_care
    if not target or facts.active_count ~= 1 or not pet.allowed(root, "pet_hp")
        or not facts.hp_item or facts.hp_item < 0 or not facts.mp_item or facts.mp_item < 0 then return end
    local worn = facts.equipment
    return worn and {hp = worn["24"] == 1812002, mp = worn["25"] == 1812003}
end

function M.new(interval)
    return {interval = interval or 10, next_at = 0, next_feed = 0, seq = 0, checks = {}, due = {}, unconfirmed = {}}
end

-- 喂食由 feeding.poll 核对原槽、总量和同一只宠物的饱满度。
function M.settle(state, result)
    if not result or result.seq ~= state.pending then return end
    state.pending = nil
    state.checks.feed = result.ok == true and "confirmed" or "unconfirmed"
end

function M.unconfirmed(state, request)
    state.unconfirmed[request.kind:sub(5)] = {instance = request.instance, item_id = request.item_id}
end

local function check(state, obs, key)
    if key == "feed" then
        local food = obs.supply.roles.food
        local count = food and food.item_id == catalog.food_id and food.have
        local fullness = obs.fullness
        if obs.owned == true and obs.active == true and type(fullness) == "number" and fullness >= 0
            and fullness < 70 and type(count) == "number" and count > 0 then return "due", count end
        return "skipped"
    end
    if obs.owned ~= true or not obs.configurable or not obs.configurable[key] then return "skipped" end
    local actual = obs.slots[key]
    if type(actual) ~= "number" or actual < 0 or actual % 1 ~= 0 then return "unknown" end
    local prior = state.unconfirmed[key]
    if prior and prior.instance == obs.instance then
        if actual ~= prior.item_id then return "unconfirmed" end
        state.unconfirmed[key] = nil
    end
    local target = obs.supply[key .. "_item"]
    if not target then return "no_target" end
    if actual == target then return "correct" end
    return "due", target
end

-- 只保留本轮仍需处理的栏名；补货、新宠或另一栏核销都不提前开启下一轮喂食。
function M.observe(state, obs)
    local due = state.due
    if obs.restocked then due.hp, due.mp = true, true end
    if state.pending then return end
    if obs.now >= state.next_at then
        state.next_at = obs.now + state.interval
        due.hp, due.mp = true, true
    end
    if obs.now >= state.next_feed then
        state.next_feed = obs.now + state.interval
        due.feed = true
    end
    for key in pairs(due) do
        state.checks[key] = check(state, obs, key)
        if state.checks[key] ~= "due" then due[key] = nil end
    end
end

function M.step(state, obs, key)
    if state.pending or not state.due[key] then return end
    state.due[key] = nil
    local status, value = check(state, obs, key)
    state.checks[key] = status
    if status ~= "due" then return end
    state.checks[key] = "pending"
    if key ~= "feed" then return {kind = "set_potion", slot = key, item_id = value} end
    -- 若排队耗去大半个周期，不能紧接着按旧检查时间再喂一份。
    state.next_feed = obs.now + state.interval
    state.seq = state.seq + 1
    state.pending = state.seq
    return {kind = "feed", item_id = catalog.food_id, quantity = 1, before = value, seq = state.seq}
end

return M
