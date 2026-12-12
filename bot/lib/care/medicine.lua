-- 按秒调度日常照料。新宠、补给完成只触发两栏复核，不提前喂食。
-- 库存与采购共用 supply 计划；只取实际在包的 hp_item/mp_item，不用计划购买的物品代替。
local catalog = require("lib.care.catalog")
local M = {}
local SLOTS = {"hp", "mp"}

function M.new(interval)
    return {interval = interval or 10, next_at = 0, seq = 0, checks = {}}
end

local function issue(state, action)
    state.seq = state.seq + 1
    action.seq = state.seq
    state.pending = action
    return action
end

-- 只有带相同 seq 的终局回执才结束等待；超时也应由执行方回报，不能按发送成功处理。
function M.step(state, obs)
    if obs.pet_ready or obs.restocked then state.recheck = true end
    local food = obs.supply and obs.supply.roles and obs.supply.roles.food
    local count = food and food.item_id == catalog.food_id and food.have
    local pending = state.pending
    if pending then
        local result = obs.result
        if not result or result.seq ~= pending.seq then return end
        state.pending = nil
        if pending.kind == "feed" then
            local consumed = result.ok == true and count == pending.before - 1
            state.checks.feed = consumed and "confirmed" or "unconfirmed"
            if obs.now >= state.next_at then state.next_at = obs.now + state.interval end
        else
            local correct = result.ok == true and obs.slots and obs.slots[pending.slot] == pending.item_id
            state.checks[pending.slot] = correct and "confirmed" or "unconfirmed"
        end
    end

    if obs.now >= state.next_at and not state.slot_index then
        state.next_at = obs.now + state.interval
        state.slot_index, state.feed_due = 1, true
    end
    if state.recheck then
        state.slot_index, state.recheck = 1, false
    end
    if state.slot_index then
        while state.slot_index <= #SLOTS do
            local slot = SLOTS[state.slot_index]
            state.slot_index = state.slot_index + 1
            local target = obs.supply and obs.supply[slot .. "_item"]
            local actual = obs.slots and obs.slots[slot]
            local allowed = obs.configurable == true or (type(obs.configurable) == "table" and obs.configurable[slot])
            if obs.owned ~= true or allowed ~= true then
                state.checks[slot] = "skipped"
            elseif not target then
                state.checks[slot] = "no_target"
            elseif type(actual) ~= "number" or actual < 0 or actual % 1 ~= 0 then
                -- 0 才表示确认空栏；不可读不改写。
                state.checks[slot] = "unknown"
            elseif actual == target then
                state.checks[slot] = "correct"
            elseif pending and pending.slot == slot and pending.item_id == target then
                -- 补给通知与回执可能同轮到达；旧目标未确认时不能借复核立即重发。
                state.checks[slot] = "unconfirmed"
            else
                state.checks[slot] = "pending"
                return issue(state, {kind = "set_potion", slot = slot, item_id = target})
            end
        end
        state.slot_index = nil
    end

    if state.feed_due then
        state.feed_due = false
        -- 宠物食品作用于出战宠物中饱满度最低的一只。只观测消耗，不自行扣减库存或采购。
        local fullness = obs.fullness
        if obs.owned == true and obs.active == true and type(fullness) == "number" and fullness >= 0
            and fullness < 70 and type(count) == "number" and count > 0 then
            state.checks.feed = "pending"
            return issue(state, {kind = "feed", item_id = catalog.food_id, quantity = 1, before = count})
        end
        state.checks.feed = "skipped"
    end
end

return M
