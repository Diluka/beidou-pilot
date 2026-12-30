-- @tick.gear 1
-- @tick.budget_ms 250
-- @tick.overrun skip
-- 手动 script start 绝对路径时，确保能按包根 require lib.*。
local function ensure_package_path()
    local source = debug.getinfo(1, "S").source
    local root = type(source) == "string" and source:match("^@(.-)/[^/]+$") or nil
    if root and root ~= "" and not package.path:find(root .. "/?.lua;", 1, true) then
        package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
    end
end
ensure_package_path()

-- 主控启动调度、移动和战斗会话，将外部指令转换为目标。
local protocol = require("lib.agent.protocol")
local manager = require("lib.agent.manager")
local config = require("lib.config")
local io_module = require("lib.io")

local function env(context)
    return {
        now = tonumber(context.tick and context.tick.time) or 0,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            local ok, seq = context.events.publish(topic, value, options)
            if ok then io_module.event(context, "agent/" .. topic:gsub("%.", "/"), value) end
            return ok, seq
        end,
    }
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table"
        or type(context.plugins) ~= "table" or type(context.tick) ~= "table" then
        context.state.agent_main_unavailable = "runtime_api_unavailable"
        return "done"
    end
    local state = context.state
    state.management = config.refresh(state.bot_root, state.legacy_purchase_off)
    state.agent_manager = state.agent_manager or manager.new()
    local ok, reason = manager.step(context, state.agent_manager)
    if not ok then
        context.state.agent_main_error = tostring(reason)
        context.events.publish("agent.error", {scope = "manager", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "failed", tostring(reason)
    end
    if type(ok) == "table" then
        if ok.kind == "agent_operation" then reason = "agent_handoff" end
        if ok.done and (reason == "agent_handoff" or reason == "reward_handoff" or reason == "advance_handoff") then
            -- 交出动作执行权，不交出本轮收件箱。普通退出不留历史命令。
            ok.command_handoff = true
            ok.chat_handoff = config.enabled(state.bot_root, "chat")
        end
        return ok, reason
    end
    return true
end
