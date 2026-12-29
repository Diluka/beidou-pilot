-- 导演只能给原消息填一句台词。目标、通道和有效期均由本端保管，不进入命令邮箱。
local encode = require("lib.io").encode
local parts = require("lib.agent.chat_text").parts
local party = require("lib.hunt.band").party
local M = {}

-- 只隔离 KPQ 的协作语句，普通提及废都、优惠券或通行证仍可聊天。
local protocol = {
    "^废都准备报名", "^废都等级符合要求", "^这局废都我来自动带队", "^优惠券收齐了",
    "^通行证已经由队长捡起", "^我已到克鲁特身边", "^通行证已落地", "^废都第%d+次检查",
    "，请把通行证交给我。$",
}

function M.plain(channel, line)
    if channel ~= "whisper" and channel ~= "party" then return false end
    if not utf8.len(line) or line:find("%c") or line:find("\194[\128-\159]")
        or line:find("\u{2028}") or line:find("\u{2029}") then return false end
    -- 所有固定指令及自定义别名都以 # 开始。
    local trimmed = line:gsub("　", " "):gsub("\u{a0}", " "):gsub("^%s+", "")
    if trimmed == "" or trimmed:find("^[#/@!]") then return false end
    if channel == "party" then
        for _, pattern in ipairs(protocol) do if trimmed:find(pattern) then return false end end
    end
    return true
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
    if not state.director then return end
    for _, binding in pairs(state.director) do discard(binding.slot) end
    state.director = nil
end

local function send(ctx, binding, line)
    -- 不拆成多条；可否无损转为 CP936 仍由原生入口裁决，失败不重试。
    if not M.plain(binding.channel, line) or #parts(line) ~= 1 then return end
    if binding.channel == "party" then
        ctx.chat.party(line)
    else
        ctx.chat.whisper(binding.sender, line)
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

function M.poll(ctx, state, incoming)
    local actor, session = ctx.game.character, ctx.tick.script_id
    local sample = party(actor)
    if not ctx.game.world.ready or not sample.character_id or not session or session == "" then return M.clear(state) end
    local pending = state.director or {}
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
    if not incoming and now < state.director_poll_at then return end
    state.director_poll_at = now + 0.5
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
                    if line then send(ctx, binding, line) end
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
                sender = sent and actor.name or message.sender, target = sent and not team and message.target or nil,
                party_id = team and sample.party_id or nil, party_generation = team and sample.party_generation or nil,
            })
            if not ok then break end
        end
    end
    state.director = next(pending) and pending or nil
end

return M
