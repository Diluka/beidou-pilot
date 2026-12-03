-- @tick.gear 3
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

--
-- 新执行模型的调度会话（P2 dev 入口）。仅用于第一阶段隔离验收：
-- 从 /work/bot/agent-goal.conf 读取静态目标，提交给 navigate / attack Handler，
-- 由 movement 执行体会话执行。生产接线后由真实调用方提交目标，本入口退役。
local protocol = require("lib.agent.protocol")
local scheduler = require("lib.agent.scheduler")
local navigate_handler = require("lib.agent.navigate_handler")
local attack_handler = require("lib.agent.attack_handler")
local dev_goal = require("lib.agent.dev_goal")
local io_module = require("lib.io")

local GOAL_PATH = "/work/bot/agent-goal.conf"
local GOAL_CHECK_INTERVAL = 0.5

local function env_of(context)
    return {
        now = 0,
        publish = function(topic, value, ttl_ms)
            if not protocol.flat(value) then return false, "invalid_value" end
            return context.shared.publish(topic, value, ttl_ms, "role")
        end,
        read = function(topic)
            return context.shared.read(topic)
        end,
        event = function(topic, value, options)
            if not protocol.flat(value) then return false, "invalid_value" end
            local ok, seq = context.events.publish(topic, value, options)
            if ok then io_module.event(context, "agent/" .. topic:gsub("%.", "/"), value) end
            return ok, seq
        end,
        poll = function()
            return context.events.poll()
        end,
    }
end

local function ensure_state(context)
    local state = context.state
    if not state.agent then
        state.agent = scheduler.new({
            handlers = {navigate = navigate_handler, attack = attack_handler},
        })
    end
    state.agent_dev = state.agent_dev or {
        file_id = nil,
        goal_id = nil,
        next_check_at = 0,
        last_error = nil,
    }
    return state.agent, state.agent_dev
end

local function submit_dev_goal(agent, dev, context, now)
    local parsed = dev_goal.read(GOAL_PATH)
    if not parsed then
        dev.last_error = nil
        return
    end
    if parsed.id == dev.file_id then return end
    if dev.goal_id then scheduler.cancel_goal(agent, dev.goal_id, now) end
    local goal_id, reason = scheduler.submit_goal(agent, parsed.spec, now)
    if not goal_id then
        dev.last_error = tostring(reason or "submit_failed")
        return
    end
    dev.file_id, dev.goal_id, dev.last_error = parsed.id, goal_id, nil
    context.events.publish("agent.dev_goal", {file_id = parsed.id, goal_id = goal_id}, {
        level = "normal",
        ttl_ms = 2000,
    })
    io_module.event(context, "agent/dev_goal", {file_id = parsed.id, goal_id = goal_id})
end

local function cancel_dev_goal(agent, dev, now)
    if not dev.goal_id then return end
    scheduler.cancel_goal(agent, dev.goal_id, now)
    dev.goal_id, dev.file_id = nil, nil
end

function main(context)
    if type(context.shared) ~= "table" or type(context.events) ~= "table" then
        context.state.agent_unavailable = "shared_or_events_unavailable"
        return "done"
    end
    local agent, dev = ensure_state(context)
    local now = tonumber(context.tick and context.tick.time) or 0
    if now >= dev.next_check_at then
        dev.next_check_at = now + GOAL_CHECK_INTERVAL
        local parsed = dev_goal.read(GOAL_PATH)
        if parsed then
            if parsed.id ~= dev.file_id then submit_dev_goal(agent, dev, context, now) end
        else
            cancel_dev_goal(agent, dev, now)
        end
    end
    local env = env_of(context)
    env.now = now
    local ok, reason = scheduler.step(agent, env)
    if not ok then
        context.state.agent_error = tostring(reason)
        context.events.publish("agent.error", {scope = "scheduler", reason = tostring(reason)}, {
            level = "urgent",
            ttl_ms = 2000,
        })
        return "done"
    end
    return true
end

