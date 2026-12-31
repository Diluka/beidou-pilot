-- Web 只给原消息填一句台词。客户端保管目标、频道和有效期，不进入命令邮箱。
local encode = require("lib.io").encode
local parts = require("lib.agent.chat_text").parts
local trace = require("lib.agent.chat_trace")
local party = require("lib.hunt.band").party
local M = {}

function M.plain(channel, line)
    if channel ~= "whisper" and channel ~= "party" then return false end
    if not utf8.len(line) or line:find("%c") or line:find("\194[\128-\159]")
        or line:find("\u{2028}") or line:find("\u{2029}") then return false end
    -- 所有固定指令及自定义别名都以 # 开始。
    local trimmed = line:gsub("　", " "):gsub("\u{a0}", " "):gsub("^%s+", "")
    return trimmed ~= "" and not trimmed:find("^[#/@!]")
end

local function read(path)
    local file, _, errno = io.open(path, "rb")
    if not file then return nil, errno ~= 2 end
    local data, error = file:read(1025)
    file:close()
    if not data then return "", error ~= nil end
    return #data <= 1024 and data or ""
end

local function discard(slot)
    local removed = os.remove(slot .. ".request")
    os.remove(slot .. ".reply")
    return removed
end

local function invalidate(ctx, binding, index, reason)
    if binding.kind == "sent" and binding.source == "director" then
        -- Web 取走回执会删除原文件；只记录本端实际清掉的同一份回执。
        local data = read(binding.slot .. ".request")
        if discard(binding.slot) and data and data:find('"id":' .. encode(binding.id) .. ',', 1, true) then
            trace.receipt(ctx, binding, "lua_removed", index)
            trace.receipt(ctx, binding, reason, index)
        end
        return
    end
    -- Web 取走请求后也可以选择沉默；只有确实存在对应台词才算拒发。
    if binding.kind == "heard" then
        local data = read(binding.slot .. ".reply")
        if data and data:match("^id=([^\r\n]+)\n") == binding.id then
            trace.reply(ctx, binding, "lua_read", index)
            trace.reply(ctx, binding, "lua_matched", index)
            trace.reply(ctx, binding, reason, index)
        end
    end
    discard(binding.slot)
end

function M.clear(ctx, state, reason, incoming)
    trace.receipts(ctx, incoming, reason)
    if not state.chat_pending then return end
    for i, binding in pairs(state.chat_pending) do invalidate(ctx, binding, i, reason) end
    state.chat_pending = nil
end

local rejected = {
    chat_queue_full = "lua_chat_queue_full", chat_encoding = "lua_chat_encoding", chat_too_long = "lua_chat_too_long",
    invalid_target = "lua_invalid_target", invalid_text = "lua_invalid_text", invalid_options = "lua_invalid_options",
    outside_main = "lua_outside_main",
}

local function send(ctx, binding, line, partySignal, index)
    -- 不拆成多条；可否无损转为 CP936 仍由原生入口裁决，失败不重试。
    if not line or not M.plain(binding.channel, line) or #parts(line) ~= 1 then
        return trace.reply(ctx, binding, "lua_invalid_reply", index)
    end
    if binding.channel == "party" and partySignal(line) then
        return trace.reply(ctx, binding, "lua_party_signal", index)
    end
    trace.reply(ctx, binding, "lua_validated", index)
    local meta = {source = "director", reply_to = binding.id}
    local ok, reason
    if binding.channel == "party" then
        ok, reason = ctx.chat.party(line, meta)
    else
        ok, reason = ctx.chat.whisper(binding.sender, line, meta)
    end
    trace.reply(ctx, binding, ok and "lua_queued" or rejected[reason] or "lua_queue_rejected", index)
end

local function taken(slot)
    local file, _, errno = io.open(slot .. ".request", "rb")
    if file then file:close(); return false end
    return errno == 2
end

local function offer(root, pending, request)
    local index, oldest
    for i = 1, 8 do
        if not pending[i] then index = i; break end
    end
    -- 无需应答时 Web 只取走请求。只有槽满且有新消息，才让最早已取走的请求让位。
    if not index then
        for i, binding in ipairs(pending) do
            if (binding.kind ~= "heard" or not oldest or binding.created_ms < oldest) and taken(binding.slot) then
                if binding.kind ~= "heard" then index = i; break end
                index, oldest = i, binding.created_ms
            end
        end
    end
    if not index then return false, "lua_slots_full" end
    local slot = root .. "/director" .. index
    local tmp = slot .. ".request.tmp"
    local file = io.open(tmp, "wb")
    if not file then return false, "lua_write_failed", index end
    local written = file:write(encode(request), "\n")
    if file:close() and written then
        pending[index] = nil
        discard(slot)
        if os.rename(tmp, slot .. ".request") then
            request.text, request.slot = nil, slot
            pending[index] = request
            return true, "lua_published", index
        end
    end
    os.remove(tmp)
    return false, "lua_write_failed", index
end

function M.poll(ctx, state, incoming, partySignal)
    local actor, session = ctx.game.character, ctx.tick.script_id
    local sample = party(actor)
    if not ctx.game.world.ready or not sample.character_id or not session or session == "" then
        return M.clear(ctx, state, "lua_unavailable", incoming)
    end
    local pending = state.chat_pending or {}
    -- 不等磁盘轮询才检查身份；即使下一拍切回原角色或队伍也不能恢复旧绑定。
    for i, binding in pairs(pending) do
        local changed = binding.session_id ~= session or binding.character_id ~= sample.character_id
        if changed or binding.channel == "party" and (binding.party_id ~= sample.party_id
                or binding.party_generation ~= sample.party_generation) then
            invalidate(ctx, binding, i, changed and "lua_session_changed" or "lua_party_changed")
            pending[i] = nil
        end
    end
    if not incoming and not next(pending) then state.chat_pending = nil; return end
    local now = ctx.tick.time
    if not incoming and now < state.chat_poll_at then return end
    state.chat_poll_at = now + 0.5
    local root = ctx.state.bot_root
    local conf = read(root .. "/director.conf") or ""
    local owner, expires = conf:match("^session_id=([^\r\n]+)\nexpires_ms=(%d+)\n$")
    -- os.time 只能读整秒，取本秒末端为上界，宁可提前放弃也不补发过期台词。
    local wall = (os.time() + 1) * 1000
    if owner ~= session or tonumber(expires) <= wall then
        return M.clear(ctx, state, owner and owner ~= session and "lua_session_changed" or "lua_lease_invalid", incoming)
    end
    for i, binding in pairs(pending) do
        if wall >= binding.created_ms + 20000 then
            invalidate(ctx, binding, i, "lua_expired")
            pending[i] = nil
        elseif binding.kind ~= "heard" then
            -- 仅历史槽没有回复权，Web 取走后立即让位。
            if taken(binding.slot) then
                os.remove(binding.slot .. ".reply")
                pending[i] = nil
            end
        else
            local path = binding.slot .. ".reply"
            local data, failed = read(path)
            if failed and not binding.read_failed then
                trace.reply(ctx, binding, "lua_read_failed", i)
                binding.read_failed = true
            end
            if data then
                os.remove(path)
                if not failed then trace.reply(ctx, binding, "lua_read", i) end
                local id, body = data:match("^id=([^\r\n]+)\n(.*)$")
                if id == binding.id then
                    trace.reply(ctx, binding, "lua_matched", i)
                    pending[i] = nil
                    os.remove(binding.slot .. ".request")
                    local line = body:match("^text=([^\r\n]*)\n$")
                    send(ctx, binding, line, partySignal, i)
                elseif not failed then
                    trace.reply(ctx, binding, id and "lua_id_mismatch" or "lua_invalid_reply", i)
                end
            end
        end
    end
    for i, message in ipairs(incoming or {}) do
        local team = message.channel == "party"
        local sent = message.kind == "sent"
        if (team or message.channel == "whisper") and (sent or message.sender ~= actor.name) then
            if team and (not sample.party_id or message.party_generation ~= sample.party_generation) then
                trace.receipt(ctx, message, "lua_party_changed")
            elseif message.created_ms > wall then
                trace.receipt(ctx, message, "lua_future")
            elseif wall >= message.created_ms + 20000 then
                trace.receipt(ctx, message, "lua_expired")
            else
                local ok, result, index = offer(root, pending, {
                    id = message.id, session_id = session, character_id = sample.character_id,
                    created_ms = message.created_ms, kind = message.kind, channel = message.channel, text = message.text,
                    source = message.source, reply_to = sent and message.reply_to or nil,
                    sender = sent and actor.name or message.sender, target = sent and not team and message.target or nil,
                    party_id = team and sample.party_id or nil, party_generation = team and sample.party_generation or nil,
                })
                trace.receipt(ctx, message, result, index)
                if not ok then
                    trace.receipts(ctx, incoming, "lua_batch_stopped", i + 1)
                    break
                end
            end
        end
    end
    state.chat_pending = next(pending) and pending or nil
end

return M
