-- 只接管第八关，不报名、不战斗。各端以原队身份和本端收到的场景事件为准。
local board = require("lib.lpq.board")
local protocol = require("lib.lpq.protocol")
local dialog = require("lib.party_quest.dialog")
local puzzle = require("lib.party_quest.puzzle")
local team = require("lib.party_quest.team")
local M = {}
local actions = { npc_name = "蓝气球", move = require("lib.lpq.positions").step, wrong = protocol.wrong }

function actions.dialog(s, q, t)
    if not s.page then
        -- 有效验题只广播特效，不弹结果页；人数不符则相反，不应排除任何组合。
        local verdict = s.dialog == "check" and (q.clear or q.wrong > s.checked)
        local text, reason, finished = q.talk(2040043, verdict)
        if reason then return "failed", reason end
        if finished then
            s.dialog = nil
            return
        end
        if not text then return end
        if s.dialog == "draw" and text:find("欢迎来到", 1, true) and text:find("箱子", 1, true) then
            s.page = "draw"
        elseif s.dialog == "check" and text:find("还没有找到5个箱子", 1, true) then
            s.page = "invalid"
        elseif text:find("传送门已经打开", 1, true) then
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
    if s.page == "draw" then s.drawn = true end
    if s.page == "clear" and not q.clear then s.wait = t end
    s.dialog, s.page, s.ready = nil, nil, nil
end

local function messages(ctx, q, controller)
    local batch = ctx.events.poll()
    for _, event in ipairs(batch and batch.events or {}) do
        if event.source == controller and event.topic == "lpq.party" and event.value.scene == q.scene then
            local signal = event.value
            local id = q.names[signal.sender]
            if id then
                if id == q.leader and not q.bot_leader then
                    -- 队长带队通报可能晚于队员第一拍。撤下真人临时分工，保留已排除的答案。
                    q.bot_leader = true
                    q.stage.group, q.stage.anchor = nil, nil
                end
                if signal.kind == "wrong" then q.messages[#q.messages + 1] = { id = id, signal = signal } end
            end
        end
    end
end

function M.step(ctx, s, b, hold)
    local c, w = ctx.game.character, ctx.game.world
    if not team.matches(c, b, board.required) then return "failed", "lpq_identity_changed" end
    local q = s.q
    if q and q.clear and w.map_id == 922010900 then return "done", "lpq_passed" end
    if w.map_id ~= protocol.map or w.scene_generation ~= b.scene then return "failed", "unexpected_map" end
    if not q then
        q = {
            map = w.map_id,
            scene = b.scene,
            leader = b.leader,
            is_leader = c.id == b.leader,
            stage = {},
            messages = {},
        }
        team.bind(q, s, c.party)
        s.q = q
    end
    team.observe(ctx, q)
    messages(ctx, q, s.controller)
    if q.outbox[1] and q.outbox[1].number == b.ack then table.remove(q.outbox, 1) end
    local d, events = ctx.game.dialog, ctx.game.scene.party_events
    local external = not q.dialog
        and d
        and (d.dialog_open or d.focused_talk_dialog_open or d.registered_talk_dialog_open or d.script_dialog_open)
    -- 对话消失时主控可能还在撤下关窗事务；本拍的空草稿不代表上拍输入已释放。
    if external then q.wait_window = true end
    if q.wait_window and not external then
        local owner = ctx.tick.session_status(s.controller)
        if owner and owner.control_released then q.wait_window = nil end
    end
    if hold or q.wait_window or not events then
        if not q.dialog then ctx.game.player.stop("owned") end
        q.phase = q.wait_window and "waiting_window" or hold and "self_care" or "waiting_party_events"
    else
        q.wrong, q.clear = events.wrong, events.clear
        if q.clear then
            q.opened = q.opened or ctx.tick.time
            q.wait_gate = team.wait_gate(ctx, q)
            if q.wait_gate and ctx.tick.time - q.opened > 60 then return "failed", "gate_queue_timeout" end
        elseif q.is_leader and q.all and not q.announced then
            q.say(protocol.leading)
            q.announced = true
        end
        dialog.attach(ctx, q)
        local status, reason = puzzle.step(ctx, q.stage, q, board, actions)
        q.messages = {}
        if status == "failed" then return status, reason end
    end
    local msg = q.outbox[1]
    return true,
        {
            map_id = q.map,
            phase = q.phase,
            unused_dialog = external and d.dialog_address or nil,
            all = q.all,
            leader = q.leader,
            wrong = q.wrong,
            clear = q.clear,
            spot = q.stage.targets and q.stage.targets[c.id],
            say = msg and msg.text,
            number = msg and msg.number,
        }
end

return M
