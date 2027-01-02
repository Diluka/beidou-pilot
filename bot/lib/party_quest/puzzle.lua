local combinations = require("lib.party_quest.combinations")
local dialog = require("lib.party_quest.dialog")
local M = {}

-- 真人可以在换位途中检查。判错时看实际位置，不要求站稳或与计划分工一致。
local function result(s, q, board, speaker, wrong)
    if q.clear then return end
    local groups = board.groups
    for _, msg in ipairs(q.messages) do
        local signal = msg.signal
        if signal.kind == "wrong" and signal.map == q.map then
            combinations.mark(s.tried, groups[signal.group])
            if s.unreported == signal.group then s.unreported = nil end
        end
    end
    if q.wrong > s.wrong then
        -- 每端当场记账并换位。正常只由一人报错，其余人到下次检查才补充没人报过的组合。
        if s.unreported then
            q.say(wrong:format(s.wrong, groups[s.unreported].text))
            s.unreported = nil
        end
        s.wrong, s.wait, s.ready, s.prompt = q.wrong, nil, nil, nil
        local mask = combinations.occupied(board, q.members, q.players)
        if mask and not combinations.tried(s.tried, groups[mask]) then
            combinations.mark(s.tried, groups[mask])
            if speaker then
                q.say(wrong:format(q.wrong, groups[mask].text))
            else
                s.unreported = mask
            end
        end
    end
    if s.group and combinations.tried(s.tried, groups[s.group]) then
        s.group, s.hint, s.changed = nil, nil, true
    end
end

-- 队长若不参与占位，仍需确认他在机关外，但可以边走向 NPC 边检查。
local function settled(s, q, board, t)
    if not q.all then
        s.ready = nil
        return false
    end
    for _, id in ipairs(q.members) do
        local player = q.players[id]
        if combinations.at(board.areas, player) ~= s.targets[id] then
            s.ready = nil
            return false
        end
        if s.targets[id] ~= 0 and (s.x[id] ~= player.x or s.y[id] ~= player.y) then
            s.x[id], s.y[id], s.ready = player.x, player.y, nil
        end
    end
    s.ready = s.ready or t
    return t - s.ready >= 1
end

-- 只驱动本人。副本提供地图移动与领题/检查事务；现场特效与队聊在事务处理中也要持续核对。
function M.step(ctx, s, q, board, actions)
    local c, t = ctx.game.character, ctx.tick.time
    if not s.move then
        s.move, s.tried, s.x, s.y = {}, {}, {}, {}
        s.wrong = q.wrong
    end
    local manual = not q.bot_leader and not q.is_leader
    local speaker = manual and c.id == q.crew[1]
    local leader = q.players[q.leader]
    local spot = leader and combinations.at(board.areas, leader) or 0
    local participates = #q.members == board.required
    result(s, q, board, speaker or q.is_leader, actions.wrong)
    local anchor = manual and participates and combinations.anchor(board, s, spot) or 0
    if s.dialog then
        if dialog.blocked(q) then return end
        q.phase = s.dialog
        return actions.dialog(s, q, t)
    end
    if q.clear then
        q.phase = "gate"
        -- 已有安全站位就原地排队。离开原站位、在跳跃或已经按门时，交由移动状态继续处理。
        if
            q.wait_gate
            and s.move.goal ~= "gate"
            and not s.move.flight
            and c.on_ground
            and combinations.at(board.areas, c) ~= 0
        then
            ctx.game.player.stop("owned")
            if not s.queued then
                ctx.game.log(("组队等出发 图%d 位置%g,%g"):format(q.map, c.x, c.y))
                s.queued = true
            end
            return
        end
        if dialog.blocked(q) then return end
        local _, reason = actions.move(ctx, s.move, "gate", q.wait_gate)
        if reason then return "failed", reason end
        return
    end
    if s.wait then
        q.phase = "result"
        if t - s.wait > 5 then return "failed", "puzzle_result_missing" end
        return
    end
    if not s.group or (anchor ~= 0 and anchor ~= s.anchor) then
        local plan = combinations.choose(board, s.tried, anchor)
        if not plan then return "failed", "puzzle_combinations_exhausted" end
        s.group, s.anchor = plan.mask, anchor
        s.targets = combinations.assign(plan, q.crew, q.leader, anchor)
        s.ready, s.prompt = nil, nil
    end
    local ready = settled(s, q, board, t)
    local draw = q.is_leader and not s.drawn
    local goal = draw and 0 or s.targets[c.id]
    q.phase = "position_" .. goal
    if q.external then
        if combinations.at(board.areas, c) ~= goal or q.is_leader and (draw or ready) then dialog.blocked(q) end
        return
    end
    local reached, reason = actions.move(ctx, s.move, goal == 0 and "npc" or goal)
    if reason then return "failed", reason end
    local npc = actions.npc_name
    if speaker and q.all and not s.hint and spot ~= s.targets[q.leader] then
        if participates then
            local where = board.names[s.targets[q.leader]]
            q.say(
                s.changed and "队长，请换到" .. where .. "，我们配合你。"
                    or "队长，先找" .. npc .. "领题，再请到" .. where .. "。"
            )
            s.hint = true
        elseif reached then
            q.say("队长，请站到机关外，在" .. npc .. "旁边检查。")
            s.hint = true
        end
    end
    if not reached then return end
    if draw and q.all then
        s.dialog = "draw"
    elseif ready then
        q.phase = "ready"
        if q.is_leader then
            s.dialog, s.checked = "check", q.wrong
        elseif speaker and not s.prompt and t - s.ready >= 10 then
            q.say(
                s.changed and "大家站稳了，请队长双击" .. npc .. "检查。"
                    or "大家站稳了，队长领题后请再双击" .. npc .. "检查。"
            )
            s.prompt = true
        end
    end
    if s.dialog then return actions.dialog(s, q, t) end
end

return M
