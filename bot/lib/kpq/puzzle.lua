local positions = require("lib.kpq.positions")
local combinations = require("lib.kpq.combinations")
local protocol = require("lib.kpq.protocol")
local M = {}

local function choose(route, tried, anchor)
    local first
    for _, group in ipairs(route) do
        if not tried[group] then
            first = first or group
            if anchor == 0 or group // 100 == anchor or group // 10 % 10 == anchor or group % 10 == anchor then
                return group
            end
        end
    end
    return first
end

local function assign(s, q, group, anchor)
    local a, b, d = group // 100, group // 10 % 10, group % 10
    if a == anchor then
        a, d = d, a
    elseif b == anchor then
        b, d = d, b
    end
    s.group, s.anchor = group, anchor
    s.targets = { [q.leader] = 0, [q.crew[1]] = a, [q.crew[2]] = b }
    s.targets[q.crew[3] or q.leader] = d
    s.ready, s.prompt = nil, nil
end

-- 组合编号还表示分工。判错只认实际占据的三个位置，换人、途中检查都按同一张表记账。
local function occupied_group(q, map)
    local occupied, count = {}, 0
    for _, id in ipairs(q.members) do
        local player = q.players[id]
        if not player then return end
        local spot = positions.at(map, player)
        if spot ~= 0 then
            occupied[spot], count = true, count + 1
        end
    end
    if count ~= 3 then return end
    for _, group in ipairs(combinations.routes[map]) do
        if occupied[group // 100] and occupied[group // 10 % 10] and occupied[group % 10] then return group end
    end
end

local function result(s, q, map, speaker)
    if q.clear then return end
    for _, msg in ipairs(q.messages) do
        local signal = msg.signal
        if signal.kind == "wrong" and signal.map == map then
            s.tried[signal.group] = true
            if s.unreported == signal.group then s.unreported = nil end
        end
    end
    if q.wrong > s.wrong then
        -- 每端当场记账并换位。正常只由一人报错，其余人到下次检查才补充没人报过的组合。
        if s.unreported then
            q.say(protocol.wrong:format(s.wrong, combinations.describe(map, s.unreported)))
            s.unreported = nil
        end
        s.wrong, s.wait, s.ready, s.prompt = q.wrong, nil, nil, nil
        local group = occupied_group(q, map)
        if group and not s.tried[group] then
            s.tried[group] = true
            if speaker then
                q.say(protocol.wrong:format(q.wrong, combinations.describe(map, group)))
            else
                s.unreported = group
            end
        end
    end
    if s.tried[s.group] then s.group, s.hint, s.changed = nil, nil, true end
end

-- 不能只看三名队员：四人局队长若也在判定区内，服务端同样会报错。
local function settled(s, q, map, t)
    if not q.all then
        s.ready = nil
        return false
    end
    for _, id in ipairs(q.members) do
        local player = q.players[id]
        if positions.at(map, player) ~= s.targets[id] then
            s.ready = nil
            return false
        end
        -- 四人局的队长只须在机关外，可以边走向克鲁特边检查。
        if s.targets[id] ~= 0 and (s.x[id] ~= player.x or s.y[id] ~= player.y) then
            s.x[id], s.y[id], s.ready = player.x, player.y, nil
        end
    end
    s.ready = s.ready or t
    return t - s.ready >= 1
end

-- 对话只由机器人队长发起。结果特效可能先于正文到达，仍须等原版关页。
local function dialog(s, q, t)
    if not s.page then
        local text, reason = q.talk(9020001)
        if reason then return "failed", reason end
        if not text then return end
        if s.dialog == "draw" and text:find("欢迎来到", 1, true) then
            s.page = "draw"
        elseif s.dialog == "check" and text:find("看起来你还没有", 1, true) then
            s.page = "wrong"
        elseif s.dialog == "check" and text:find("传送门已经打开", 1, true) then
            s.page = "clear"
        else
            s.page = "unknown"
        end
        return
    end
    local closed, reason = q.reply("next")
    if reason then return "failed", reason end
    if not closed then return end
    if s.page == "unknown" then return "failed", "puzzle_unexpected_page" end
    if s.page == "draw" then
        s.drawn = true
    elseif not q.clear and (s.page == "clear" or q.wrong == s.checked) then
        -- 对话关闭不等于已收到全队共享的判题事件，不能立即重试。
        s.wait = t
    end
    s.dialog, s.page = nil, nil
end

function M.step(ctx, s, q)
    local c, map, t = ctx.game.character, ctx.game.world.map_id, ctx.tick.time
    if not s.move then
        s.move, s.tried, s.x, s.y = {}, {}, {}, {}
        s.wrong = q.wrong
    end
    local manual = not q.bot_leader and not q.is_leader
    local speaker = manual and c.id == q.crew[1]
    local leader = q.players[q.leader]
    local spot = leader and positions.at(map, leader) or 0
    local anchor = manual and #q.crew == 2 and spot or 0
    result(s, q, map, speaker or q.is_leader)
    if s.dialog then
        q.phase = s.dialog
        return dialog(s, q, t)
    end
    if q.clear then
        q.phase = "gate"
        -- 已有安全站位就在那里排队，轮到自己再接近门；不要所有人先挤在门上等候。
        -- 脱离原站位、尚在跳跃或已经按门时，仍由移动状态处理，不能打断后重发。
        if q.wait_gate and s.move.goal ~= 9 and not s.move.flight and c.on_ground and positions.at(map, c) ~= 0 then
            ctx.game.player.stop("owned")
            if not s.queued then
                ctx.game.log(("废都等出发 图%d 位置%g,%g"):format(map, c.x, c.y))
                s.queued = true
            end
            return
        end
        local _, reason = positions.step(ctx, s.move, 9, q.wait_gate)
        if reason then return "failed", reason end
        return
    end
    if s.wait then
        q.phase = "result"
        if t - s.wait > 5 then return "failed", "puzzle_result_missing" end
        return
    end
    if not s.group or (anchor ~= 0 and anchor ~= s.anchor) then
        local group = choose(combinations.routes[map], s.tried, anchor)
        if not group then return "failed", "puzzle_combinations_exhausted" end
        assign(s, q, group, anchor)
    end
    local ready = settled(s, q, map, t)
    local draw = q.is_leader and not s.drawn
    local goal = draw and 0 or s.targets[c.id]
    q.phase = "position_" .. goal
    local reached, reason = positions.step(ctx, s.move, goal)
    if reason then return "failed", reason end
    if speaker and q.all and not s.hint and spot ~= s.targets[q.leader] then
        if #q.crew == 2 then
            local where = combinations.names[map][s.targets[q.leader]]
            q.say(
                s.changed and "队长，请换到" .. where .. "，我们配合你。"
                    or "队长，先找克鲁特领题，再请到" .. where .. "。"
            )
            s.hint = true
        elseif reached then
            q.say("队长，请站到机关外，在克鲁特旁边检查。")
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
                s.changed and "大家站稳了，请队长双击克鲁特检查。"
                    or "大家站稳了，队长领题后请再双击克鲁特检查。"
            )
            s.prompt = true
        end
    end
    if s.dialog then return dialog(s, q, t) end
end

return M
