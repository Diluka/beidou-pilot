-- 域协调器接口预留（T6）：只提供跨 bot 事件通道与外部 domain.assignment 输入契约，
-- 不实现协调服务、协议、租约或冲突解决。外部桥按固定槽位文件投递其它 bot/域的事件，
-- 主控每 tick 读取有界数量并作为一般总线事件发布；域级输入只读，不直接触碰动作槽，
-- 本地评分/紧急仲裁机制不变。
--
-- 入站：<bot_root>/domain/inbox/slot<N>.assignment（N=1..8，行式 key=value）
--   必填 domain_id、origin_bot_id、assignment_id、kind、issued_at_ms；
--   可选 target、ttl_ms；未知/重复字段、非法字符与非整数数值整条拒绝。
--   读取后改名为 <slot>.processing，成功发布后删除；发布失败保留原地重试。
-- 出站：M.publish 写入下一个空闲 <bot_root>/domain/outbox/slot<N>.event，同时发布
--   本地 domain.event 事件；ref/payload 为可选不透明字符串，由后续协调器定义语义。
-- 开关：config.conf 的 domain_channel=1 才启用（默认关闭，无协调器时零影响）。
local M = {}

local INBOX_SLOTS = 8
local OUTBOX_SLOTS = 8
local MAX_FILE_BYTES = 16 * 1024
local MAX_ID_BYTES = 128
local MAX_KIND_BYTES = 64
local MAX_TARGET_BYTES = 128
local MAX_PAYLOAD_BYTES = 512
local MAX_TTL_MS = 600000
local ID_PATTERN = "^[%w_.:%-]+$"

local function audit(context, kind, data)
    local ok, io_module = pcall(require, "lib.io")
    if not ok or type(io_module) ~= "table" or type(io_module.event) ~= "function" then return end
    pcall(io_module.event, context, kind, data)
end

local function root_of(context)
    local state = context and context.state
    return state and type(state.bot_root) == "string" and state.bot_root or "/work/bot"
end

local function enabled(context)
    local state = context and context.state
    if type(state) ~= "table" then return false end
    local gate = state.domain_channel
    if type(gate) ~= "table" then gate = {enabled = false}; state.domain_channel = gate end
    if gate.enabled_checked then return gate.enabled end
    gate.enabled_checked = true
    local file = io.open(root_of(context) .. "/config.conf", "r")
    if file then
        for line in file:lines() do
            local key, value = line:match("^([%w_]+)=(.*)$")
            if key == "domain_channel" then gate.enabled = value == "1" end
        end
        file:close()
    end
    return gate.enabled
end

-- Windows/Wine 下未关闭的文件句柄会让同目录 rename/remove 返回 EACCES；
-- 槽位存在性检查必须读后立刻关闭（真机验收发现，离线 POSIX 测试不复现）。
local function exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

local function read_text(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    if type(text) ~= "string" or #text > MAX_FILE_BYTES then return nil end
    return text
end

local function remove(path)
    if exists(path) then os.remove(path) end
end

local function write_atomic(path, text)
    local temporary = path .. ".tmp"
    local file = io.open(temporary, "wb")
    if not file then return false end
    local written = file:write(text)
    local closed = file:close()
    if not written or not closed then os.remove(temporary); return false end
    if exists(path) then os.remove(path) end
    return os.rename(temporary, path) and true or false
end

local function valid_id(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match(ID_PATTERN) ~= nil
end

local function integer(value, minimum, maximum)
    if type(value) ~= "number" or value ~= value or value % 1 ~= 0
        or value < minimum or value > maximum then return nil end
    return value
end

-- 行式 envelope：只接受浅层标量；任何未知字段或重复字段整条拒绝。
local function parse_assignment(text)
    if type(text) ~= "string" then return nil, "unreadable" end
    local fields = {}
    for line in text:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if not key then return nil, "invalid_line" end
        if fields[key] ~= nil then return nil, "duplicate_field" end
        fields[key] = value
    end
    for key in pairs(fields) do
        if key ~= "domain_id" and key ~= "origin_bot_id" and key ~= "assignment_id"
            and key ~= "kind" and key ~= "target" and key ~= "issued_at_ms" and key ~= "ttl_ms" then
            return nil, "unknown_field"
        end
    end
    if not valid_id(fields.domain_id, MAX_ID_BYTES) then return nil, "invalid_domain_id" end
    if not valid_id(fields.origin_bot_id, MAX_ID_BYTES) then return nil, "invalid_origin_bot_id" end
    if not valid_id(fields.assignment_id, MAX_ID_BYTES) then return nil, "invalid_assignment_id" end
    if not valid_id(fields.kind, MAX_KIND_BYTES) then return nil, "invalid_kind" end
    local assignment = {
        domain_id = fields.domain_id,
        origin_bot_id = fields.origin_bot_id,
        assignment_id = fields.assignment_id,
        kind = fields.kind,
        issued_at_ms = integer(tonumber(fields.issued_at_ms), 0, 9007199254740992),
    }
    if not assignment.issued_at_ms then return nil, "invalid_issued_at" end
    if fields.target ~= nil then
        if #fields.target == 0 or #fields.target > MAX_TARGET_BYTES
            or fields.target:find("[%c]", 1, true) then return nil, "invalid_target" end
        assignment.target = fields.target
    end
    if fields.ttl_ms ~= nil then
        assignment.ttl_ms = integer(tonumber(fields.ttl_ms), 0, MAX_TTL_MS)
        if not assignment.ttl_ms then return nil, "invalid_ttl" end
    end
    return assignment
end

local function publish_assignment(context, assignment)
    local api = context and context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then
        return false, "events_unavailable"
    end
    local value = {
        domain_id = assignment.domain_id,
        origin_bot_id = assignment.origin_bot_id,
        assignment_id = assignment.assignment_id,
        kind = assignment.kind,
        issued_at_ms = assignment.issued_at_ms,
        local_bot_id = tostring(context.tick and context.tick.script_id or ""),
    }
    if assignment.target ~= nil then value.target = assignment.target end
    if assignment.ttl_ms ~= nil then value.ttl_ms = assignment.ttl_ms end
    local called, seq = pcall(api.publish, "domain.assignment", value, {level = "normal"})
    if not called or seq == nil then return false, "publish_failed" end
    return true, value
end

-- 处理一个已占用的 processing 文件：发布成功才删除，失败保留并下 tick 重试。
local function handle_path(context, path)
    local text = read_text(path)
    local assignment, reason = parse_assignment(text)
    if not assignment then
        remove(path)
        audit(context, "domain/assignment_rejected", {ref = path, reason = reason})
        return false, reason
    end
    local published, value = publish_assignment(context, assignment)
    if not published then
        audit(context, "domain/channel_error", {ref = path, reason = value})
        return false, value
    end
    remove(path)
    audit(context, "domain/assignment", value)
    return true
end

-- 入站通道：读取有界的固定槽位文件，把其它 bot/域的输入作为一般事件发布。
-- 返回处理数量与错误原因；未启用或没有事件总线时不做任何 IO。
function M.poll(context)
    if not enabled(context) then return 0, "disabled" end
    local api = context and context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return 0, "events_unavailable" end
    local directory = root_of(context) .. "/domain/inbox"
    local processed, last_error = 0, nil
    for slot = 1, INBOX_SLOTS do
        local path = directory .. "/slot" .. slot .. ".assignment"
        local processing = path .. ".processing"
        local target = processing
        if not exists(processing) then
            if exists(path) and not os.rename(path, processing) then
                last_error = "claim_failed"
                target = nil
            else
                target = processing
            end
        end
        if target and exists(target) then
            local ok, reason = handle_path(context, target)
            if ok then processed = processed + 1 else last_error = reason end
        end
    end
    return processed, last_error
end

-- 出站通道：把本地域事件发布到总线并投递到外部桥可读取的空闲槽位。
-- 槽位写满只记录错误，不中断调用方；语义由后续协调器定义。
function M.publish(context, envelope)
    if type(envelope) ~= "table" then return false, "invalid_envelope" end
    if not valid_id(envelope.domain_id, MAX_ID_BYTES) then return false, "invalid_domain_id" end
    if not valid_id(envelope.bot_id, MAX_ID_BYTES) then return false, "invalid_bot_id" end
    if not valid_id(envelope.event, MAX_KIND_BYTES) then return false, "invalid_event" end
    for key, value in pairs(envelope) do
        if key ~= "domain_id" and key ~= "bot_id" and key ~= "event"
            and key ~= "ref" and key ~= "payload" then return false, "unknown_field" end
        if key == "ref" and (type(value) ~= "string" or #value == 0 or #value > MAX_ID_BYTES
            or value:find("[%c]", 1, true)) then return false, "invalid_ref" end
        if key == "payload" and (type(value) ~= "string" or #value > MAX_PAYLOAD_BYTES) then
            return false, "invalid_payload"
        end
    end
    local api = context and context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return false, "events_unavailable" end
    local value = {
        domain_id = envelope.domain_id,
        bot_id = envelope.bot_id,
        event = envelope.event,
        local_bot_id = tostring(context.tick and context.tick.script_id or ""),
        published_at_ms = os.time() * 1000,
    }
    if envelope.ref ~= nil then value.ref = envelope.ref end
    if envelope.payload ~= nil then value.payload = envelope.payload end
    local called, seq = pcall(api.publish, "domain.event", value, {level = "normal"})
    if not called or seq == nil then return false, "publish_failed" end
    audit(context, "domain/event", value)
    local directory = root_of(context) .. "/domain/outbox"
    local lines = {
        "domain_id=" .. value.domain_id,
        "bot_id=" .. value.bot_id,
        "event=" .. value.event,
        "published_at_ms=" .. tostring(value.published_at_ms),
    }
    if value.ref ~= nil then lines[#lines + 1] = "ref=" .. value.ref end
    if value.payload ~= nil then lines[#lines + 1] = "payload=" .. value.payload end
    local text = table.concat(lines, "\n") .. "\n"
    for slot = 1, OUTBOX_SLOTS do
        local path = directory .. "/slot" .. slot .. ".event"
        if not exists(path) then
            if not write_atomic(path, text) then
                audit(context, "domain/channel_error", {reason = "outbox_write_failed", slot = slot})
                return true, value
            end
            return true, value
        end
    end
    audit(context, "domain/channel_error", {reason = "outbox_full"})
    return true, value
end

return M
