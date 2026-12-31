-- 仅记录本端编号和固定事件码；日志不可用时放弃这一行，不影响聊天。
local M = {}

local function identifier(value)
    return type(value) == "string" and #value <= 128 and value:match("^[A-Za-z0-9_.-]+$")
end

local function append(root, session, id, channel, event, slot)
    if not identifier(session) or not identifier(id) or (channel ~= "party" and channel ~= "whisper") then return end
    local line = ("%d %s %s %s %s %d\n"):format(os.time() * 1000, session, id, channel, event, slot or 0)
    local path = root .. "/director-lua.log"
    local file = io.open(path, "a+b")
    if not file then return end
    local size = file:seek("end")
    if not size then file:close(); return end
    if size + #line > 128 * 1024 then
        file:close()
        os.remove(path .. ".1")
        if not os.rename(path, path .. ".1") then return end
        file = io.open(path, "ab")
        if not file then return end
    end
    file:write(line)
    file:close()
end

function M.reply(ctx, binding, event, slot)
    append(ctx.state.bot_root, binding.session_id, binding.id, binding.channel, event, slot)
end

function M.receipt(ctx, message, event, slot)
    if message.source == "director" then
        append(ctx.state.bot_root, message.session_id or ctx.tick.script_id, message.reply_to, message.channel, event, slot)
    end
end

function M.receipts(ctx, messages, event, first)
    if not messages then return end
    for i = first or 1, #messages do M.receipt(ctx, messages[i], event) end
end

return M
