-- 统一外部意图入口（T7）：CLI、Web（host 邮箱）与游戏内聊天指令进入同一条
-- latest-only 意图序列，经仲裁器 external 通道强制切换。紧急事件持有期间外部
-- 意图不打断，紧急结束后执行最新一条；不设 owner，actor 只保留字段位置用于审计。
--
-- 来源识别（三源同权，只用于审计与调试）：id 前缀 chat_/revive_ 是原生聊天桥
-- 写入的 source=host 命令，按 id 识别为 chat；其余 source=cli 为 CLI，source=host
-- 为宿主适配器（当前 Web 控制台与 tools/botctl 共用 host 适配器），source=web/chat
-- 留给后续独立适配器；不做身份门槛，也不决定优先级。
--
-- 容量 1：新意图到达即覆盖旧意图（排队中的意图与已授予但未应用完的旧命令），
-- 旧命令写 rejected=superseded 回执；command.ttl>0 的排队意图超时后撤销并写
-- rejected=expired。回执写入 lib.receipts 的 outbox，由 io.publish 统一落盘。
-- 主控在命令应用/拒绝结果确定后调用 complete 释放外部窗口。意图只在真正提交时
-- 发布一次，不逐 tick 重发；外部窗口的续期与撤销由仲裁器负责。
--
-- 回退：Runtime 无 context.events 或 config.conf 的 external_intake=0 时禁用，
-- 主控全部走旧立即路径；开关按会话缓存一次，运行中改 config.conf 需重启 Bot。
local receipts_out = require("lib.receipts")
local M = {}

local PLUGIN_ID = "external"
local EVENT_TTL_MS = 2000
-- 进入外部意图序列的命令：status 只读、revive 生命优先保持立即路径（优先级边界）。
local ELIGIBLE_KINDS = {
    hunt = true,
    follow = true,
    travel = true,
    move = true,
    supply = true,
    stop = true,
    stay = true,
}

local function now_of(context)
    local time = context.tick and context.tick.time
    return type(time) == "number" and time or 0
end

-- 审计写 events.jsonl；惰性 require lib.io 便于离线测试替换。
local function audit(context, kind, payload)
    local ok_module, io_module = pcall(require, "lib.io")
    if not ok_module or type(io_module) ~= "table" or type(io_module.event) ~= "function" then return end
    pcall(io_module.event, context, kind, payload)
end

-- 事件值只支持浅层标量；意图事件最高到 urgent 级别。
local function publish_event(context, topic, value, level)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return false end
    local called, seq = pcall(api.publish, topic, value, {level = level, ttl_ms = EVENT_TTL_MS})
    return called and seq ~= nil
end

local function origin_of(command)
    local id = command.id
    if type(id) == "string" and (id:match("^chat_") ~= nil or id:match("^revive_") ~= nil) then
        return "chat"
    end
    local source = command.source
    if source == "cli" or source == "web" or source == "chat" then return source end
    return "host"
end

-- 启用条件与 survival/behavior 仲裁开关一致：总线可发布且可 poll，config.conf
-- 的 external_intake=0 关闭；配置按会话缓存一次。
local function config_of(context, state)
    if state.config then return state.config end
    local config = {enabled = false}
    local api = context.events
    if type(api) == "table" and type(api.publish) == "function" and type(api.poll) == "function" then
        config.enabled = true
        local root = context.state and context.state.bot_root or "/work/bot"
        local file = io.open(root .. "/config.conf", "r")
        if file then
            for line in file:lines() do
                local key, value = line:match("^([%w_]+)=(.*)$")
                if key == "external_intake" then config.enabled = value ~= "0" end
            end
            file:close()
        end
    end
    state.config = config
    return config
end

local function ensure_state(context)
    if type(context) ~= "table" or type(context.state) ~= "table" then return nil end
    local state = context.state.intake
    if type(state) ~= "table" then
        -- seq：全局到达序号（request_id 与评分都来自它）；pending：已提交待授予；
        -- current：已授予、step 返回、等待 complete 收口。
        state = {seq = 0, pending = nil, current = nil, config = nil}
        context.state.intake = state
    end
    return state
end

-- 直接写拒绝回执：写入 receipts outbox，保留 command._path 由 io.publish 落盘。
local function reject_receipt(context, intent, reason)
    local command = intent.command
    if type(command) ~= "table" then return end
    command._ok, command._reason = false, reason
    receipts_out.offer(context, command)
end

local function audit_superseded(context, intent, reason)
    reject_receipt(context, intent, reason)
    audit(context, "intake/superseded", {
        plugin = PLUGIN_ID,
        request_id = intent.request_id,
        intent = intent.kind,
        origin = intent.origin,
        reason = reason,
    })
end

-- 撤销当前/排队意图（超时或仲裁器抢占）：发回执并记 intake/preempt。
local function audit_preempted(context, intent, reason)
    reject_receipt(context, intent, reason)
    audit(context, "intake/preempt", {
        plugin = PLUGIN_ID,
        request_id = intent.request_id,
        intent = intent.kind,
        origin = intent.origin,
        reason = reason,
    })
end

function M.enabled(context)
    local state = ensure_state(context)
    if not state then return false end
    return config_of(context, state).enabled
end

-- 命令分类：合法且可执行（_ok=true）的业务命令进入外部序列；status/revive 与
-- _ok=false 的非法命令保持主控旧立即路径，以便返回原有拒绝回执。
function M.eligible(context, command)
    if type(context) ~= "table" or type(command) ~= "table" then return false end
    if command._ok ~= true or not ELIGIBLE_KINDS[command.kind] then return false end
    local state = ensure_state(context)
    if not state then return false end
    return config_of(context, state).enabled
end

-- 提交一条外部意图：分配全局序号与 request_id=external:<seq>，发布 intent.external；
-- 发布成功后覆盖旧排队/已授予意图（latest-only）。发布失败返回 false，主控把该命令
-- 留在旧立即路径处理，避免事件总线异常时丢失命令。
function M.submit(context, command)
    local state = ensure_state(context)
    if not state then return false, "state_unavailable" end
    if not M.eligible(context, command) then return false, "ineligible" end
    state.seq = state.seq + 1
    local seq = state.seq
    local request_id = "external:" .. seq
    local origin = origin_of(command)
    -- 事件 ttl_ms=0 表示不额外覆盖外部窗口默认 TTL；命令自身 TTL 由 step 排队超时
    -- 处理（邮箱当前命令多为 ttl=0，不走该分支）。
    local window_ttl = 0
    local command_ttl = tonumber(command.ttl)
    if command_ttl and command_ttl > 0 then
        window_ttl = math.floor(command_ttl * 1000)
        if window_ttl < 100 then window_ttl = 100 end
        if window_ttl > 60000 then window_ttl = 60000 end
    end
    local published = publish_event(context, "intent.external", {
        plugin = PLUGIN_ID,
        request_id = request_id,
        intent = command.kind,
        score = seq,
        ttl_ms = window_ttl,
    }, "urgent")
    if not published then return false, "publish_failed" end

    command._intake_request_id = request_id
    command._intake_origin = origin
    local intent = {
        command = command,
        request_id = request_id,
        seq = seq,
        kind = command.kind,
        origin = origin,
        actor = command.actor, -- 预留：邮箱协议暂不携带操作者，只保留字段位置
        submitted_at = now_of(context),
    }
    -- 容量 1：新意图到达即覆盖旧意图，旧命令回执标记 superseded。
    if state.pending then
        local previous = state.pending
        state.pending = nil
        audit_superseded(context, previous, "superseded")
    end
    if state.current then
        local previous = state.current
        state.current = nil
        audit_superseded(context, previous, "superseded")
    end
    state.pending = intent
    audit(context, "intake/submit", {
        plugin = PLUGIN_ID,
        request_id = request_id,
        intent = intent.kind,
        origin = origin,
        score = seq,
    })
    return true
end

-- 消费外部通道裁决：grant 把 pending 转 current；preempt/release/yield 命中 current
-- 时视为窗口被撤销（例如紧急事件抢占或窗口 TTL），写拒绝回执并清 current。
function M.consumer(context, event)
    if type(event) ~= "table" then return false end
    local topic = event.topic
    if topic ~= "decision.grant" and topic ~= "decision.preempt"
        and topic ~= "decision.release" and topic ~= "decision.yield" then
        return false
    end
    local value = event.value
    if type(value) ~= "table" or value.plugin ~= PLUGIN_ID then return false end
    local request_id = value.request_id
    if type(request_id) ~= "string" or request_id == "" then return false end
    local state = ensure_state(context)
    if not state then return false end

    if topic == "decision.grant" then
        if not state.pending or state.pending.request_id ~= request_id then return false end
        if state.current then
            local previous = state.current
            state.current = nil
            audit_superseded(context, previous, "superseded")
        end
        state.current = state.pending
        state.current.granted_at = now_of(context)
        state.pending = nil
        audit(context, "intake/grant", {
            plugin = PLUGIN_ID,
            request_id = request_id,
            intent = state.current.kind,
            origin = state.current.origin,
        })
        return true
    end

    if not state.current or state.current.request_id ~= request_id then return false end
    local reason = type(value.reason) == "string" and value.reason or "preempted"
    local current = state.current
    state.current = nil
    audit_preempted(context, current, reason)
    return true
end

-- 已授予且未完成的命令返回给主控应用；command.ttl>0 的排队意图超时先撤销。
function M.step(context)
    local state = ensure_state(context)
    if not state then return nil end
    if not config_of(context, state).enabled then return nil end
    local pending = state.pending
    if pending then
        local ttl = tonumber(pending.command.ttl) or 0
        local created = tonumber(pending.command.created_ms) or 0
        if ttl > 0 and os.time() * 1000 - created >= ttl * 1000 then
            state.pending = nil
            publish_event(context, "intent.release", {request_id = pending.request_id}, "normal")
            audit_preempted(context, pending, "expired")
        end
    end
    if state.current then return state.current.command end
    return nil
end

-- 命令应用/拒绝结果已定：发布 intent.release 释放外部窗口并审计。当前窗口已被
-- 抢占时只清理残留标记（例如早退路径跨越窗口 TTL），不重复发布。
-- 命令准入：session/character 身份校验归 Intake 所有，主控命令循环只调用这里。
-- 返回 false 时 command._ok/_reason 已更新为既有拒绝文案。
function M.admit(context, command, character)
    if type(command) ~= "table" or command._ok ~= true then return true end
    if not (command.session_id or command.character_id) then return true end
    local session_id = context and context.tick and context.tick.script_id
    if command.session_id and command.session_id ~= tostring(session_id) then
        command._ok, command._reason = false, "session_mismatch"
        return false
    end
    if command.character_id then
        local character_id = type(character) == "table" and character.id or nil
        if character_id == nil or tonumber(command.character_id) ~= character_id then
            command._ok, command._reason = false, "character_changed"
            return false
        end
    end
    return true
end

-- 回执边界：主控对非外部意图命令、以及延迟到放键确认后的 idle 回执，都通过
-- Intake 写 receipts outbox；Intake 自己的 superseded/expired 拒绝也走这里。
function M.ack(context, command, ok, reason)
    if type(command) ~= "table" then return false end
    if ok ~= nil then command._ok = ok == true end
    if reason ~= nil then command._reason = reason end
    if command._skip_receipt then return true end
    return receipts_out.offer(context, command)
end

-- 延迟回执：CLI stop 在 native 放键确认后才落回执；只允许一次。
function M.finish_delayed(context, request, ok, reason)
    if type(request) ~= "table" or request._receipt_reported then return false end
    request._receipt_reported = true
    return M.ack(context, {
        id = request.id, _path = request._path, _ok = ok, _reason = reason,
    })
end

-- 结算：唯一负责命令回执与外部意图窗口收口。返回 "defer" 时调用方负责把
-- command 记为 primary_idle_request（延迟到放键确认后再落回执）。defer 只推迟
-- 回执，不推迟外部意图窗口收口：complete 必须在同 tick 执行。
function M.settle(context, command)
    if type(command) ~= "table" then return false end
    local defer = command._ok and command.kind == "stop" and command.source == "cli"
        and command.session_id ~= nil
    if defer then command._defer_receipt = true end
    if command._intake_request_id then
        if not M.complete(context, command) and not command._defer_receipt then
            M.ack(context, command)
        end
    elseif not command._skip_receipt and not command._defer_receipt then
        M.ack(context, command)
    end
    return defer and "defer" or "settled"
end

function M.complete(context, command)
    if type(command) ~= "table" then return false end
    local state = ensure_state(context)
    if not state then return false end
    local request_id = command._intake_request_id
    if type(request_id) ~= "string" or request_id == "" then return false end
    command._intake_request_id = nil
    local current = state.current
    if not current or current.request_id ~= request_id or current.command ~= command then
        return false
    end
    state.current = nil
    publish_event(context, "intent.release", {request_id = request_id}, "normal")
    audit(context, "intake/apply", {
        plugin = PLUGIN_ID,
        request_id = request_id,
        intent = current.kind,
        origin = current.origin,
        ok = command._ok == true,
        reason = type(command._reason) == "string" and command._reason or (command._ok and "applied" or "rejected"),
    })
    if not command._defer_receipt then
        M.ack(context, command)
    end
    return true
end

return M
