-- 主控内的聊天入口。原生只接收与发送；控制指令和邮箱请求由 manager 一起裁决。
local text = require("lib.agent.chat_text")
local bridge = require("lib.agent.chat_bridge")
local trace = require("lib.agent.chat_trace")
local kpqSignal = require("lib.kpq.protocol").parse
local lpqSignal = require("lib.lpq.protocol").parse
local function partySignal(line) return kpqSignal(line) or lpqSignal(line) end
local mailbox = require("lib.io")
local enabled = require("lib.config").enabled
local M = {}

local labels = {hunt = "打猎", stop = "停止", supply = "补给", revive = "复活", follow = "跟随"}
local reasons = {
    hunt_disabled = "已关闭狩猎",
    party_disabled = "已关闭组队与跟随",
    revive_disabled = "已关闭复活",
    travel_disabled = "已关闭跨图与换频道",
    kpq_exit_forbidden = "组队任务期间不能离开副本",
    lpq_exit_forbidden = "时空裂缝期间不能离开副本",
    restock_disabled = "已关闭补货",
    superseded = "已被更新的指令替换",
    character_alive = "角色仍然存活",
    character_dead = "角色已死亡",
    hp_insufficient = "生命值不足以施放技能",
    agent_maintenance_unavailable = "需要常驻主控",
    supply_catalog_unavailable = "没有可用的商店资料",
    supply_busy = "正在处理其他补给请求",
    supply_slot_unavailable = "补给请求槽或运行身份不可用",
    revive_busy = "正在处理复活请求",
    revive_not_confirmed = "复活结果未确认，请先观察角色状态",
    invalid_follow_target = "用法：#跟随 [角色名]",
    character_unavailable = "当前角色信息不完整",
    window_blocked = "对话或商店仍阻挡操作，可用 #停止 撤销旧目标",
    follow_self = "不能跟随自己",
    target_changed = "目标身份不符",
    different_channel = "不在同一频道",
    timeout_or_offline = "查找超时或角色离线",
    same_map = "未在当前地图看见目标",
    no_route = "没有可用的跨图路线",
    route_timeout = "查询跨图路线超时",
    insufficient_mesos = "传送金币不足",
    teleport_unconfirmed = "传送结果未确认",
    teleport_handoff_failed = "传送交接未完成，请核对位置和金币",
    scroll_unconfirmed = "回城卷使用结果未确认",
    no_path = "没有可达路径",
    find_timeout = "查找超时",
    busy = "已有找人请求正在处理",
    uncertain = "上次查找结果尚未确认",
    portal_result_unconfirmed = "无法确认过门结果",
    portal_timeout = "过门超时",
    cash_shop = "目标在商城",
    itc = "目标在交易中心",
}

local function reply(context, sender, line)
    if not enabled(context.state.bot_root, "chat") then return end
    for _, part in ipairs(text.parts(line)) do
        local ok, reason = context.chat.whisper(sender, part, {source = "command"})
        if not ok then
            mailbox.event(context, "agent/chat/reply_failed", {sender = sender, reason = reason})
            return
        end
    end
end

-- 和原版固定槽监听器共用协议，结果仍能在主控放键、交接和重启期间送达。
local function occupied(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

function M.request(context, kind, message)
    local run = os.getenv("RUN_ID")
    if not run or run == "" then return false end
    local identity
    if kind == "quest" then
        identity = "selector="
    else
        local instance = context.game.world.instance_id
        if not instance or instance == "" then return false end
        identity = "instance_id=" .. instance
    end
    -- 消息时间只裁决指令先后；补给结果监听从实际入槽开始计时，不计等窗耗时。
    local created = kind == "supply" and os.time() * 1000 or message.created_ms
    local data = ("id=%s\nsender=%s\n%s\ncreated_ms=%d\nrun_id=%s\n"):format(
        message.id, message.sender, identity, created, run)
    local directory = context.state.bot_root .. "/" .. kind
    for index = 1, 8 do
        local slot = directory .. "/slot" .. index
        if not occupied(slot .. ".request") and not occupied(slot .. ".processing") and not occupied(slot .. ".reply") then
            local temporary = slot .. ".request." .. message.id .. ".tmp"
            local file = io.open(temporary, "wb")
            if not file then return false end
            local written = file:write(data)
            if file:close() and written and os.rename(temporary, slot .. ".request") then return true end
            os.remove(temporary)
            return false
        end
    end
    return false
end

function M.follow_failed(context, request, reason)
    if request.sender then
        reply(context, request.sender, "已停止跟随 " .. request.target .. "：" .. (reasons[reason] or reason))
    end
end

function M.receipt(context, command)
    local reason = command._reason
    mailbox.event(context, "agent/chat/command", {
        request_id = command.id, source = command.source, sender = command.sender, channel = command.channel,
        kind = command.kind, target = command.target, accepted = command._ok, reason = reason,
    })
    if not command._ok then
        reply(context, command.sender, labels[command.kind] .. "未完成：" .. (reasons[reason] or reason))
    elseif command.kind == "revive" then
        reply(context, command.sender, "复活成功")
    elseif command.kind == "follow" then
        reply(context, command.sender, "跟随请求已受理：" .. command.target)
    else
        reply(context, command.sender, labels[command.kind] .. "请求已受理")
    end
end

local function receive(context, state, message, commands, config)
    local action, argument, invalid = text.parse(message, config)
    if message.text:sub(1, 1) == "#" then
        if invalid and not state.invalid_aliases then
            context.game.log("聊天别名配置无效，已使用默认指令")
        end
        state.invalid_aliases = invalid
    end
    if not action then return bridge.plain(message.channel, message.text) end
    local sender = message.sender
    if action == "location" then
        if state.last_location and message.created_ms - state.last_location < 1500 then return end
        state.last_location = message.created_ms
    end
    if labels[action] then
        local target
        if action == "follow" then
            target = argument ~= "" and argument or sender
        elseif argument ~= "" then
            return reply(context, sender, "用法：#" .. labels[action])
        end
        commands[#commands + 1] = {
            id = message.id, created_ms = message.created_ms, kind = action, source = "chat",
            sender = sender, channel = message.channel, target = target, _ok = true,
        }
    elseif action == "quest" then
        if argument ~= "" then return reply(context, sender, "聊天只支持查询任务列表，请发送 #任务") end
        local ok = M.request(context, "quest", message)
        reply(context, sender, ok and "任务列表查询已提交" or "任务请求槽或运行身份不可用")
    elseif action == "channel" then
        local channel = tonumber(argument:match("^%d+$") or "")
        if not channel or channel < 1 or channel > 20 then
            reply(context, sender, "用法：#频道 数字（1 到 20）")
        elseif not enabled(context.state.bot_root, "travel") then
            reply(context, sender, reasons.travel_disabled)
        elseif context.chat.info().channel == channel then
            reply(context, sender, "已在频道 " .. channel)
        elseif state.pq_guard then
            reply(context, sender, reasons[state.pq_guard])
        else
            local ok, reason = context.chat.change_channel(channel)
            reply(context, sender, ok and ("已请求切换到频道 " .. channel) or ("切换频道失败：" .. reason))
        end
    elseif action == "unknown" then
        reply(context, sender, "未知指令，发送 #帮助 查看")
    else
        for _, line in ipairs(text.query(action, context, state)) do reply(context, sender, line) end
    end
end

function M.poll(context, state, commands)
    if not context.chat then return bridge.clear(context, state, "lua_unavailable") end
    local messages, reason = context.chat.poll(context.handoff_from)
    -- 先取得收件权；停用期间也排空两个队列，避免重开后补执行或补记。
    local sent = messages and context.chat.sent and context.chat.sent()
    trace.receipts(context, sent, "lua_receipt")
    context.state.chat_enabled = enabled(context.state.bot_root, "chat")
    if not context.state.chat_enabled then return bridge.clear(context, state, "lua_unavailable", sent) end
    if not messages then
        bridge.clear(context, state, "lua_unavailable")
        if state.chat_error ~= reason then mailbox.event(context, "agent/chat/unavailable", {reason = reason}) end
        state.chat_error = reason
        return
    end
    state.chat_error = nil
    local config
    for _, message in ipairs(messages) do
        if not config and message.text:sub(1, 1) == "#" then
            local file = io.open("/config/chat-shortcuts.conf", "rb")
            config = file and file:read(8193) or ""
            if file then file:close() end
        end
        if message.channel == "party" and (require("lib.agent.kpq").forward(context, state, message)
            or require("lib.agent.lpq").forward(context, state, message)) then
            message.source = "coordination"
        else
            message.source = receive(context, state, message, commands, config) and "chat" or "command"
        end
        message.kind = message.source == "chat" and "heard" or "context"
    end
    for _, message in ipairs(sent or {}) do
        message.kind = "sent"
        message.source = message.source or "script"
        messages[#messages + 1] = message
    end
    if #messages > 0 or state.chat_pending then
        bridge.poll(context, state, #messages > 0 and messages or nil, partySignal)
    end
end

return M
