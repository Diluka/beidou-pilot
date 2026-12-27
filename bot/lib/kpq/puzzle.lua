local positions = require("lib.kpq.positions")
local M = {}

-- 每行枚举全部三选组合，数字从左到右是三人的站位，换题尽量只动一人。
-- 三人时末位给队长：优先靠克鲁特，减少队长在检查间换位。没有预设正确答案。
local routes = {
    [103000801] = { 234, 134, 124, 123 },
    [103000802] = { 123, 143, 243, 253, 153, 453, 154, 254, 214, 152 },
    [103000803] = { 456, 356, 346, 246, 256, 236, 136, 156, 146, 126, 123, 143, 153, 253, 243, 453, 245, 145, 125, 124 },
}
local names = {
    [103000801] = { "左下绳", "左上绳", "右上绳", "右下绳" },
    [103000802] = { "左侧平台", "中下平台", "右侧平台", "右上平台", "左上平台" },
    [103000803] = { "顶层木桶", "中层左桶", "中层右桶", "底层左桶", "底层中桶", "底层右桶" },
}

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

-- 通报实际排除的组合，而非让各端按自己的站稳时间各换一题。地点名称同时区分关卡。
local function describe(map, group)
    local labels = names[map]
    return table.concat({ labels[group // 100], labels[group // 10 % 10], labels[group % 10] }, "、")
end

local function result(s, q, map, commander, mine, ready)
    local wrong = q.wrong > s.wrong
    local checked = not q.is_leader or s.checked == s.wrong
    if wrong then
        s.wrong, s.wait, s.prompt = q.wrong, nil, nil
    end
    if q.clear then return end
    if mine then
        if not wrong or not ready or not checked then return end
        q.say(("废都第%d次检查，%s不对，换一组。"):format(q.wrong, describe(map, s.group)))
        s.tried[s.group] = true
    else
        for _, msg in ipairs(q.messages) do
            if msg.id == commander then
                local n, places = msg.text:match("^废都第(%d+)次检查，(.+)不对，换一组。$")
                if n then
                    for _, group in ipairs(routes[map]) do
                        if not s.tried[group] and describe(map, group) == places then s.pending[group] = tonumber(n) end
                    end
                end
            end
        end
        -- 队聊与现场特效没有先后保证；单看队聊不能推进，也不能代替开门特效。
        for group, n in pairs(s.pending) do
            if n > 0 and n <= q.wrong then
                s.tried[group], s.pending[group] = true, nil
            end
        end
    end
    if s.tried[s.group] then
        s.group, s.ready, s.hint, s.changed = nil, nil, nil, true
    end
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
    return t - s.ready >= 0.45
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
        s.move, s.tried, s.pending, s.x, s.y = {}, {}, {}, {}, {}
        s.wrong = q.wrong
    end
    local manual = not q.bot_leader and not q.is_leader
    local commander = manual and q.crew[1] or q.leader
    local speaker = manual and c.id == commander
    local leader = q.players[q.leader]
    local spot = leader and positions.at(map, leader) or 0
    local anchor = manual and #q.crew == 2 and spot or 0
    local ready = s.group and settled(s, q, map, t)
    result(s, q, map, commander, c.id == commander, ready)
    if s.dialog then
        q.phase = s.dialog
        return dialog(s, q, t)
    end
    if q.clear then
        q.phase = "gate"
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
        local group = choose(routes[map], s.tried, anchor)
        if not group then return "failed", "puzzle_combinations_exhausted" end
        assign(s, q, group, anchor)
        ready = false
    end
    local draw = q.is_leader and not s.drawn
    local goal = draw and 0 or s.targets[c.id]
    q.phase = "position_" .. goal
    local reached, reason = positions.step(ctx, s.move, goal)
    if reason then return "failed", reason end
    if speaker and q.all and not s.hint and spot ~= s.targets[q.leader] then
        if #q.crew == 2 then
            local where = names[map][s.targets[q.leader]]
            q.say(
                s.changed and "队长，请换到" .. where .. "，我们配合你。"
                    or "队长，先找克鲁特领题，再请到" .. where .. "。"
            )
            s.hint = true
        elseif reached then
            q.say("队长，请站到机关外，在克鲁特旁边等我们站稳。")
            s.hint = true
        end
    end
    if not reached then return end
    if draw and q.all then
        s.dialog = "draw"
    elseif ready and t - s.ready >= 1 then
        q.phase = "ready"
        if q.is_leader then
            s.dialog, s.checked = "check", q.wrong
        elseif speaker and not s.prompt then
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
