-- 关内分房保留成员和收票进度，跨关重建。单关委派不能升级为整局。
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
            if id and (not signal.level or signal.level == q.level) and (not signal.map or signal.map == q.map) then
                if id == q.leader and not q.bot_leader and q.level == 8 and signal.kind == "leading" then
                    -- 队长带队通报可能晚于队员第一拍。撤下真人临时分工，保留已排除的答案。
                    q.bot_leader = true
                    q.stage.group, q.stage.anchor = nil, nil
                end
                q.messages[#q.messages + 1] = { id = id, signal = signal }
            end
        end
    end
end

local function room(main, map)
    return main == 922010200 and map == 922010201
        or main == 922010400 and map > main and map <= main + 5
        or main == 922010500 and map > main and map <= main + 6
end

local function enter(ctx, s, b)
    local c, w = ctx.game.character, ctx.game.world
    local old, map = s.q, math.tointeger(w.map_id)
    if not old then
        if not (b.signup and map == protocol.first) and (map ~= b.map or w.scene_generation ~= b.scene) then
            return nil, "unexpected_map"
        end
        if b.catalog then s.catalog = require("lib.agent.condition_catalog").read(b.catalog) end
    elseif old.map == map and old.scene == w.scene_generation then
        return old
    elseif not b.full then
        if old.clear and map == 922010900 then return nil, "lpq_passed" end
        return nil, "unexpected_map"
    elseif old.map == old.main and room(old.main, map) or room(old.main, old.map) and map == old.main then
        if old.dialog or old.rally then return nil, "unexpected_map" end
        old.map, old.scene, old.phase = map, w.scene_generation, "room"
        old.opened, old.clear, old.gate_empty = nil, false, nil
        return old
    elseif map == 922010000 and old.level and old.level > 0 then
        -- 整局提前退场，只从安全退场图回大厅，不声称获得奖励。
    elseif old.map == protocol.lobby and map == protocol.first and b.signup then
        -- 无论警示牌由谁点击，首关都以当前队伍重新报到。
    elseif
        old.map ~= old.main
        or map ~= old.map + 100
        or not (
            old.clear
            or old.level == 6 and old.stage.row == 16 and old.stage.enter
            or old.level == 9 and (not old.is_leader or old.submitting and old.drawn)
            or old.level == 10
        )
    then
        return nil, "unexpected_map"
    end
    local level = map ~= protocol.lobby and (map - 922010000) // 100 or nil
    local q = {
        scene = w.scene_generation,
        map = map,
        main = map,
        level = level,
        start = ctx.tick.time,
        leader = b.leader,
        is_leader = c.id == b.leader,
        bot_leader = s.bot_leader or b.bot_leader,
        roles = s.roles,
        workers = s.workers,
        catalog = s.catalog,
        phase = "entering",
        stage = {},
        messages = {},
        transfer = {},
        gate = {},
        meet = {},
    }
    team.bind(q, s, c.party)
    if b.full then
        q.card = require("lib.lpq.cards")[level]
        if q.card then
            q.target, q.item, q.stance_top = q.card.target, q.card.item, q.card.stance_top
        end
        if old then q.names = old.names end
    end
    s.q = q
    ctx.game.log(("时空裂缝入图 %d 队长%d"):format(map, b.leader))
    return q
end

local function advance(ctx, s, q)
    if (q.map == protocol.lobby or q.level == 0 or q.level >= 10) and dialog.blocked(q) then return end
    if q.map == protocol.lobby then return require("lib.lpq.entrance").step(ctx, q.stage, q) end
    if q.level == 0 or q.level >= 10 then return require("lib.lpq.prize").step(ctx, q) end
    if q.card and not q.joined_clear then
        local ready, why = require("lib.lpq.formation").meet(ctx, s, q)
        if why then return "failed", why end
        if not ready then return end
    end
    if q.level == 6 then
        q.wait_gate = team.wait_gate(ctx, q)
        if dialog.blocked(q) then return end
        return require("lib.lpq.numbers").step(ctx, q.stage, q)
    end
    if q.level ~= 8 then return require("lib.lpq.stages").step(ctx, q) end
    if q.clear then
        q.wait_gate = team.wait_gate(ctx, q)
        if q.wait_gate and ctx.tick.time - q.opened > 60 then return "failed", "gate_queue_timeout" end
    elseif q.is_leader and q.all and not q.announced then
        q.say(protocol.leading)
        q.announced = true
    end
    return puzzle.step(ctx, q.stage, q, board, actions)
end

function M.step(ctx, s, b, hold)
    local c, w = ctx.game.character, ctx.game.world
    if not team.matches(c, b, board.required) then return "failed", "lpq_identity_changed" end
    if b.full and s.q and s.q.level and w.map_id == protocol.lobby then
        return require("lib.lpq.prize").home(ctx, s.q)
    end
    local q, why = enter(ctx, s, b)
    if not q then return why == "lpq_passed" and "done" or "failed", why end
    team.observe(ctx, q)
    messages(ctx, q, s.controller)
    if q.outbox[1] and q.outbox[1].number == b.ack then table.remove(q.outbox, 1) end
    local d, events = ctx.game.dialog, ctx.game.scene.party_events
    local external = not q.dialog
        and d
        and (d.dialog_open or d.focused_talk_dialog_open or d.registered_talk_dialog_open or d.script_dialog_open)
    -- 对话消失时主控可能还在撤下关窗事务；本拍的空草稿不代表上拍输入已释放。
    q.external, q.blocked_dialog = external and d, nil
    if external then
        q.wait_window = true
        ctx.game.player.stop("owned")
    end
    if q.wait_window and not external then
        local owner = ctx.tick.session_status(s.controller)
        if owner and owner.control_released then q.wait_window = nil end
    end
    local missing_events = not events and q.level and q.level > 0 and q.level <= 10
    if hold or q.wait_window and not external or missing_events then
        if not q.dialog then ctx.game.player.stop("owned") end
        q.phase = q.wait_window and "waiting_window" or hold and "self_care" or "waiting_party_events"
    else
        if events then
            if q.clear == nil then
                q.joined_clear = events.clear
                -- 已有判错说明领过题；不能把历史次数归到此刻站位。
                if q.level == 8 and events.wrong > 0 then q.stage.drawn = true end
            end
            q.wrong, q.clear, q.pickups = events.wrong, events.clear, events.pickups
            if q.clear then q.opened = q.opened or ctx.tick.time end
        end
        if q.item then
            local inv = ctx.game.inventory
            q.passes = nil
            if inv.status == "ok" and inv.checksums_valid and #inv.unavailable == 0 then
                q.passes = 0
                for _, item in ipairs(inv.items) do
                    if item.item_id == q.item then q.passes = q.passes + item.quantity end
                end
            end
        end
        q.fighting = false
        dialog.attach(ctx, q)
        local status, reason = advance(ctx, s, q)
        q.messages = {}
        if status == "failed" then return status, reason end
    end
    local msg = q.outbox[1]
    return true,
        {
            map_id = q.map,
            scene = q.scene,
            level = q.level,
            passes = q.passes,
            total = q.total,
            fighting = q.fighting,
            phase = q.phase,
            blocked_dialog = q.blocked_dialog,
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
