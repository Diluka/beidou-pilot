-- Web 只给原消息填一句台词。客户端保管目标、频道和有效期，不进入命令邮箱。
local encode = require("lib.io").encode
local parts = require("lib.agent.chat_text").parts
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
    local file = io.open(path, "rb")
    if not file then return end
    local data = file:read(1025) or ""
    file:close()
    return #data <= 1024 and data or ""
end

local function discard(slot)
    os.remove(slot .. ".request")
    os.remove(slot .. ".reply")
end

function M.clear(state)
    if not state.chat_pending then return end
    for _, binding in pairs(state.chat_pending) do discard(binding.slot) end
    state.chat_pending = nil
end

local function send(ctx, binding, line, partySignal)
    -- 不拆成多条；可否无损转为 CP936 仍由原生入口裁决，失败不重试。
    if not M.plain(binding.channel, line) or #parts(line) ~= 1 then return end
    local meta = {source = "director", reply_to = binding.id}
    if binding.channel == "party" then
        if partySignal(line) then return end
        ctx.chat.party(line, meta)
    else
        ctx.chat.whisper(binding.sender, line, meta)
    end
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
    if not index then return false end
    local slot = root .. "/director" .. index
    local tmp = slot .. ".request.tmp"
    local file = io.open(tmp, "wb")
    if not file then return false end
    local written = file:write(encode(request), "\n")
    if file:close() and written then
        pending[index] = nil
        discard(slot)
        if os.rename(tmp, slot .. ".request") then
            request.text, request.slot = nil, slot
            pending[index] = request
            return true
        end
    end
    os.remove(tmp)
    return false
end

function M.poll(ctx, state, incoming, partySignal)
    local actor, session = ctx.game.character, ctx.tick.script_id
    local sample = party(actor)
    if not ctx.game.world.ready or not sample.character_id or not session or session == "" then return M.clear(state) end
    local pending = state.chat_pending or {}
    -- 不等磁盘轮询才检查身份；即使下一拍切回原角色或队伍也不能恢复旧绑定。
    for i, binding in pairs(pending) do
        if binding.session_id ~= session or binding.character_id ~= sample.character_id
            or binding.channel == "party" and (binding.party_id ~= sample.party_id
                or binding.party_generation ~= sample.party_generation) then
            discard(binding.slot)
            pending[i] = nil
        end
    end
    if not incoming and not next(pending) then return M.clear(state) end
    local now = ctx.tick.time
    if not incoming and now < state.chat_poll_at then return end
    state.chat_poll_at = now + 0.5
    local root = ctx.state.bot_root
    local conf = read(root .. "/director.conf") or ""
    local owner, expires = conf:match("^session_id=([^\r\n]+)\nexpires_ms=(%d+)\n$")
    -- os.time 只能读整秒，取本秒末端为上界，宁可提前放弃也不补发过期台词。
    local wall = (os.time() + 1) * 1000
    if owner ~= session or tonumber(expires) <= wall then return M.clear(state) end
    for i, binding in pairs(pending) do
        if wall >= binding.created_ms + 20000 then
            discard(binding.slot)
            pending[i] = nil
        elseif binding.kind ~= "heard" then
            -- 仅历史槽没有回复权，Web 取走后立即让位。
            if taken(binding.slot) then
                os.remove(binding.slot .. ".reply")
                pending[i] = nil
            end
        else
            local path = binding.slot .. ".reply"
            local data = read(path)
            if data then
                os.remove(path)
                local id, body = data:match("^id=([^\r\n]+)\n(.*)$")
                if id == binding.id then
                    pending[i] = nil
                    os.remove(binding.slot .. ".request")
                    local line = body:match("^text=([^\r\n]*)\n$")
                    if line then send(ctx, binding, line, partySignal) end
                end
            end
        end
    end
    for _, message in ipairs(incoming or {}) do
        local team = message.channel == "party"
        local sent = message.kind == "sent"
        if (team or message.channel == "whisper") and (sent or message.sender ~= actor.name)
            and (not team or sample.party_id and message.party_generation == sample.party_generation)
            and message.created_ms <= wall and wall < message.created_ms + 20000 then
            local ok = offer(root, pending, {
                id = message.id, session_id = session, character_id = sample.character_id, created_ms = message.created_ms,
                kind = message.kind, channel = message.channel, text = message.text,
                source = message.source, reply_to = sent and message.reply_to or nil,
                sender = sent and actor.name or message.sender, target = sent and not team and message.target or nil,
                party_id = team and sample.party_id or nil, party_generation = team and sample.party_generation or nil,
            })
            if not ok then break end
        end
    end
    state.chat_pending = next(pending) and pending or nil
end

return M
