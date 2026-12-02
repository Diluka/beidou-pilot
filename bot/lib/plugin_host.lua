-- 公共插件主机：读取镜像公共清单 bot/plugins.conf，通过 Runtime 的
-- context.plugins.start/stop 启动并监督独立插件会话。
--
-- 兼容旧路径：没有注入 context.plugin_root 或 Runtime 未提供 context.plugins
-- 时整个主机 no-op，不改变旧主控行为。插件故障只发布事件并按退避重启，
-- 超过上限后禁用；任何内部异常都不向主控抛出。
local M = {}

local MAX_RESTARTS = 3
local BACKOFF_SECONDS = {1, 2, 4}
local MAX_SOURCE_BYTES = 1024 * 1024
local VERIFY_DELAY = 0.5
local EVENT_TTL_MS = 2000
local MAX_INTERVAL_MS = 600000
local MAX_ENTRY_BYTES = 256
local MAX_ORDER = 1000000
local LEGACY_ROLES = {survival = true, behavior = true, growth = true}
local BEHAVIOR_KINDS = {idle = true, navigate = true, follow = true, hunt = true}
local GROWTH_KINDS = {equipment = true, ap = true, sp = true}

local function emit(context, topic, payload)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return false end
    local ok, seq = pcall(api.publish, topic, payload, {level = "normal", ttl_ms = EVENT_TTL_MS})
    return ok and seq ~= nil
end

local function read_text(path)
    local file = io.open(path, "r")
    if not file then return nil, "unavailable" end
    local content = file:read("*a")
    file:close()
    if type(content) ~= "string" then return nil, "read_failed" end
    if #content > MAX_SOURCE_BYTES then return nil, "source_too_large" end
    return content
end

-- 优先用容器路径读公共包；Wine 下若容器路径不可解析，回退到原生包根
-- （plugin_package_root 由 CLI 注入，如 Z:\opt\beidou-pilot\bot）。
local function read_plugin_text(context, relative)
    local root = context.plugin_root
    local text, reason = read_text(root .. relative)
    if text then return text end
    local native = context.plugin_package_root
    if type(native) == "string" and native ~= "" then
        local fallback, fallback_reason = read_text(native .. relative)
        if fallback then return fallback end
        return nil, fallback_reason or reason
    end
    return nil, reason
end

local function valid_entry(value)
    if type(value) ~= "string" or value == "" or #value > MAX_ENTRY_BYTES then return false end
    local first = value:sub(1, 1)
    if first == "/" or first == "\\" then return false end
    return value:find("%.%.", 1) == nil
end

-- 行式清单：plugin.<id>.enabled/legacy/role/kind/entry/order/interval_ms。
-- legacy 条目登记由 CLI 启动的现有会话，主控插件主机跳过；非 legacy 条目
-- 保持 T2 语义（入口 plugins/<id>/main.lua，主控启动）。
local function parse_manifest(text)
    local entries, order = {}, {}
    local function current(id)
        local entry = entries[id]
        if not entry then
            entry = {id = id, enabled = false, legacy = false, interval_ms = 1000}
            entries[id] = entry
            order[#order + 1] = id
        end
        return entry
    end
    for line in text:gmatch("[^\r\n]+") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
            local key, value = trimmed:match("^([%w_%.%-]+)%s*=%s*(.-)%s*$")
            if not key then return nil, "invalid_line" end
            local id, field = key:match("^plugin%.([%w_-]+)%.([%w_]+)$")
            if not id or id == "" then return nil, "invalid_key" end
            local entry = current(id)
            if field == "enabled" or field == "legacy" then
                if value ~= "0" and value ~= "1" then return nil, "invalid_" .. field .. ":" .. id end
                entry[field] = value == "1"
            elseif field == "interval_ms" then
                local parsed = tonumber(value)
                if not parsed or parsed % 1 ~= 0 or parsed < 1 or parsed > MAX_INTERVAL_MS then
                    return nil, "invalid_interval:" .. id
                end
                entry.interval_ms = parsed
            elseif field == "role" then
                if not LEGACY_ROLES[value] then return nil, "invalid_role:" .. id end
                entry.role = value
            elseif field == "kind" then
                if value == "" then return nil, "invalid_kind:" .. id end
                entry.kind = value
            elseif field == "entry" then
                entry.entry = value
            elseif field == "order" then
                local parsed = tonumber(value)
                if not parsed or parsed % 1 ~= 0 or parsed < 1 or parsed > MAX_ORDER then
                    return nil, "invalid_order:" .. id
                end
                entry.order = parsed
            else
                return nil, "unknown_field:" .. field
            end
        end
    end
    for id, entry in pairs(entries) do
        if entry.legacy then
            if entry.role == nil then return nil, "missing_role:" .. id end
            if not valid_entry(entry.entry) then return nil, "invalid_entry:" .. id end
            if entry.order == nil then return nil, "missing_order:" .. id end
            if entry.role == "behavior" then
                if entry.kind == nil then return nil, "missing_kind:" .. id end
                if not BEHAVIOR_KINDS[entry.kind] then return nil, "invalid_kind:" .. id end
            elseif entry.role == "growth" then
                if entry.kind == nil then return nil, "missing_kind:" .. id end
                if not GROWTH_KINDS[entry.kind] then return nil, "invalid_kind:" .. id end
            elseif entry.role == "survival" and entry.kind ~= nil then
                return nil, "unexpected_kind:" .. id
            end
        elseif entry.role ~= nil or entry.kind ~= nil or entry.entry ~= nil or entry.order ~= nil then
            return nil, "unexpected_legacy_field:" .. id
        end
    end
    table.sort(order)
    return {entries = entries, order = order}
end

local function host_state(context)
    local state = context.state
    if type(state) ~= "table" then return nil end
    state.plugin_host = state.plugin_host or {
        seq = 0,
        manifest = nil,
        manifest_faults = 0,
        manifest_next_at = 0,
        manifest_disabled = false,
        plugins = {},
    }
    return state.plugin_host
end

local function backoff(faults)
    return BACKOFF_SECONDS[math.min(faults, #BACKOFF_SECONDS)]
end

local function record_failure(context, entry, now, topic, reason, status)
    local previous = entry.session_id
    entry.session_id = nil
    entry.faults = entry.faults + 1
    emit(context, topic, {
        plugin = entry.id,
        id = entry.id,
        session_id = previous,
        reason = reason,
        faults = entry.faults,
        status = type(status) == "table" and status.status or nil,
        error = type(status) == "table" and status.error or nil,
    })
    if entry.faults > MAX_RESTARTS then
        entry.disabled = true
        emit(context, "plugin.disabled", {plugin = entry.id, id = entry.id, reason = reason, faults = entry.faults})
    else
        entry.next_at = now + backoff(entry.faults)
    end
end

local function load_manifest(context, host, root, now)
    if host.manifest or host.manifest_disabled then return host.manifest end
    if now < host.manifest_next_at then return nil end
    local text, read_reason = read_plugin_text(context, "/plugins.conf")
    local manifest, parse_reason
    if text then manifest, parse_reason = parse_manifest(text) end
    if not manifest then
        host.manifest_faults = host.manifest_faults + 1
        local reason = read_reason or ("invalid:" .. tostring(parse_reason))
        emit(context, "plugin.invalid", {
            plugin = "manifest",
            id = "manifest",
            reason = reason,
            path = root .. "/plugins.conf",
            faults = host.manifest_faults,
        })
        if host.manifest_faults > MAX_RESTARTS then
            host.manifest_disabled = true
            emit(context, "plugin.disabled",
                {plugin = "manifest", id = "manifest", reason = reason, faults = host.manifest_faults})
        else
            host.manifest_next_at = now + backoff(host.manifest_faults)
        end
        return nil
    end
    host.manifest = manifest
    return manifest
end

local function status_of(context, deps, session_id)
    if deps and type(deps.session_status) == "function" then
        local ok, status = pcall(deps.session_status, session_id)
        if ok then return status end
        return nil
    end
    local tick = context.tick
    if type(tick) ~= "table" or type(tick.session_status) ~= "function" then return nil end
    local ok, status = pcall(tick.session_status, session_id)
    if not ok then return nil end
    return status
end

local function check_plugin(context, deps, entry, now)
    if entry.disabled or not entry.session_id then return end
    if now < entry.verify_at then return end
    local status = status_of(context, deps, entry.session_id)
    if type(status) ~= "table" then
        -- 启动是延迟创建的：若本次 start 后尚未到 1s，先等 Runtime 完成创建。
        if now - entry.started_at < 1 then return end
        record_failure(context, entry, now, "plugin.fault", "session_missing")
        return
    end
    if status.status == "running" and status.error == nil then return end
    -- 会话已结束但输入释放还在收尾时先等待，只有确认 control_released 才计故障。
    if status.status ~= "running" and status.control_released ~= true then return end
    record_failure(context, entry, now, "plugin.fault",
        status.error or status.reason or status.status or "session_ended", status)
end

local function start_plugin(context, host, root, entry, now)
    if entry.disabled or entry.session_id or now < entry.next_at then return end
    local source, reason = read_plugin_text(context, "/plugins/" .. entry.id .. "/main.lua")
    if not source then
        record_failure(context, entry, now, "plugin.invalid", reason or "source_unavailable")
        return
    end
    host.seq = host.seq + 1
    local session_id = "plugin:" .. entry.id .. ":" .. host.seq
    local ok, started, start_reason = pcall(context.plugins.start, session_id, source, context.plugin_package_root)
    if not ok then
        start_reason, started = tostring(started), nil
    end
    if not started then
        record_failure(context, entry, now, "plugin.fault", start_reason or "start_rejected")
        return
    end
    entry.session_id = started
    entry.started_at = now
    entry.verify_at = now + VERIFY_DELAY
end

local function step_impl(context, deps)
    if type(context) ~= "table" then return false, "invalid_context" end
    local root = context.plugin_root
    local api = context.plugins
    if type(root) ~= "string" or root == "" then return false, "plugin_root_unavailable" end
    if type(api) ~= "table" or type(api.start) ~= "function" then return false, "plugins_api_unavailable" end
    local host = host_state(context)
    if not host then return false, "state_unavailable" end
    local now = tonumber(deps and deps.now) or tonumber(context.tick and context.tick.time) or 0
    local manifest = load_manifest(context, host, root, now)
    if not manifest then return false, nil end
    for _, id in ipairs(manifest.order) do
        local spec = manifest.entries[id]
        -- legacy 条目由 CLI 负责启动与监督，主控插件主机不重复启动、不监控。
        if spec.enabled and not spec.legacy then
            local entry = host.plugins[id]
            if not entry then
                entry = {
                    id = id,
                    session_id = nil,
                    faults = 0,
                    next_at = 0,
                    disabled = false,
                    started_at = 0,
                    verify_at = 0,
                    interval_ms = spec.interval_ms,
                }
                host.plugins[id] = entry
            end
            check_plugin(context, deps, entry, now)
            start_plugin(context, host, root, entry, now)
        end
    end
    return true
end

-- 每 tick 调用一次；不阻塞、不抛出，内部错误转成 (false, reason) 由主控记录。
function M.step(context, deps)
    local ok, result, reason = pcall(step_impl, context, deps)
    if not ok then return false, tostring(result) end
    return result, reason
end

return M
