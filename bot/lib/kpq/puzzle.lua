local puzzle = require("lib.party_quest.puzzle")
local boards = require("lib.kpq.boards")
local actions = {
    npc_name = "克鲁特",
    move = require("lib.kpq.positions").step,
    wrong = require("lib.kpq.protocol").wrong,
}

-- 克鲁特每次都给出一页对话。结果特效可能先于正文到达，仍须等原版关页。
function actions.dialog(s, q, t)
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

local M = {}

function M.step(ctx, s, q) return puzzle.step(ctx, s, q, boards[q.map], actions) end

return M
