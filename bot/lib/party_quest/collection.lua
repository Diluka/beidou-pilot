-- 集卡关：完成个人目标、回到交接点、按名册交票、队长提交、看见通关后离开。
-- 每关只提供收集和交互规则。收到特效时仍要先核实已经派发的提交，不能重复交谈。
local encounter = require("lib.combat.encounter")
local dialog = require("lib.party_quest.dialog")
local M = {}

function M.step(ctx, q, rules)
    if ctx.state.air_sample then require("lib.combat.air_sample").observe(ctx) end
    if q.submitting and (not q.submitted or not q.clear) then
        if q.submitted or q.closed or not dialog.blocked(q) then return rules.submit(ctx, q) end
        return
    end
    if q.clear and (not q.main or q.map == q.main) then return rules.leave(ctx, q) end
    local me = ctx.game.character.id
    if q.gathered[me] == nil then
        if dialog.blocked(q) then return end
        local resumed, err = encounter.resume(ctx, q)
        if err then return "failed", err end
        if resumed then return end
        local status, why = rules.gather(ctx, q)
        if status ~= "gathered" then return status, why end
    end
    if q.pass_done or q.received[me] then
        q.phase = "wait_clear"
        return
    end
    if dialog.blocked(q) then return end
    local result, why = rules.transfer(ctx, q.transfer, q)
    if not result or result == "failed" then return result, why end
    ctx.game.player.stop("owned")
    if result == "submitted_ready" then
        q.submitting = true
    elseif result == "dropped" or result == "empty" then
        q.pass_done, q.transfer.turn, q.phase = true, nil, "wait_clear"
        if result == "dropped" then q.say(rules.dropped:format(q.gathered[me])) end
    elseif result == "delivered" then
        q.received[me] = true
        if q.gathered[me] > 0 then q.say(rules.delivered) end
    end
end

return M
