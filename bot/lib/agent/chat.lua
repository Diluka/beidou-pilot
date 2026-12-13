-- 主控内的聊天入口。原生只接收与发送；控制指令和邮箱请求由 manager 一起裁决。
local text = require("lib.agent.chat_text")
local mailbox = require("lib.io")
local M = {}

local labels = {hunt = "打猎", stop = "停止", supply = "补给", revive = "复活"}
local reasons = {
    superseded = "已被更新的指令替换",
    character_alive = "角色仍然存活",
    character_dead = "角色已死亡",
    hp_floor = "生命值未超过安全下限",
    agent_maintenance_unavailable = "需要常驻主控",
    supply_catalog_unavailable = "没有可用的商店资料",
    supply_busy = "正在处理其他补给请求",
    supply_slot_unavailable = "补给请求槽或运行身份不可用",
    revive_busy = "正在处理复活请求",
    revive_not_confirmed = "复活结果未确认，请先观察角色状态",
}

local function reply(context, sender, line)
    for _, part in ipairs(text.parts(line)) do
        local ok, reason = context.chat.whisper(sender, part)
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

function M.request(context, kind, message, selector)
    local run = os.getenv("RUN_ID")
    if not run or run == "" then return false end
    local identity
    if kind == "quest" then
        identity = "selector=" .. selector
    else
        local instance = context.game.world.instance_id
        if not instance or instance == "" then return false end
        identity = "instance_id=" .. instance
    end
    local data = ("id=%s\nsender=%s\n%s\ncreated_ms=%d\nrun_id=%s\n"):format(
        message.id, message.sender, identity, message.created_ms, run)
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

function M.receipt(context, command)
    local reason = command._reason
    mailbox.event(context, "agent/chat/command", {
        request_id = command.id, source = command.source, sender = command.sender, channel = command.channel,
        kind = command.kind, accepted = command._ok, reason = reason,
    })
    if not command._ok then
        reply(context, command.sender, labels[command.kind] .. "未完成：" .. (reasons[reason] or reason))
    elseif command.kind == "revive" then
        reply(context, command.sender, "复活成功")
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
    if not action then return end
    local sender = message.sender
    if action == "location" then
        if state.last_location and message.created_ms - state.last_location < 1500 then return end
        state.last_location = message.created_ms
    end
    if labels[action] then
        if argument ~= "" then return reply(context, sender, "用法：#" .. labels[action]) end
        commands[#commands + 1] = {
            id = message.id, created_ms = message.created_ms, kind = action, source = "chat",
            sender = sender, channel = message.channel, _ok = true,
        }
    elseif action == "follow" or action == "summon" then
        reply(context, sender, "新版暂不支持" .. (action == "follow" and "跟随" or "召唤"))
    elseif action == "quest" then
        local ok = M.request(context, "quest", message, argument)
        reply(context, sender, ok and "任务请求已提交" or "任务请求槽或运行身份不可用")
    elseif action == "channel" then
        local channel = tonumber(argument:match("^%d+$") or "")
        if not channel or channel < 1 or channel > 20 then
            reply(context, sender, "用法：#频道 数字（1 到 20）")
        elseif context.chat.info().channel == channel then
            reply(context, sender, "已在频道 " .. channel)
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
    if not context.chat then return end
    local messages, reason = context.chat.poll()
    if not messages then
        if state.chat_error ~= reason then mailbox.event(context, "agent/chat/unavailable", {reason = reason}) end
        state.chat_error = reason
        return
    end
    state.chat_error = nil
    if #messages == 0 then return end
    local config
    for _, message in ipairs(messages) do
        if not config and message.text:sub(1, 1) == "#" then
            local file = io.open("/config/chat-shortcuts.conf", "rb")
            config = file and file:read(8193) or ""
            if file then file:close() end
        end
        receive(context, state, message, commands, config)
    end
end

return M
