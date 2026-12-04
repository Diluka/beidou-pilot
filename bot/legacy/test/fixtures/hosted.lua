-- 共享 hosted（插件主机托管）假上下文（R5）。
--
-- R5 起主控只以“插件主机托管”形态运行：业务会话身份只来自主控插件主机发布的
-- bot.sessions 共享事实，CLI 旧注入字段不再作为回退。本夹具提供主控读取的最小
-- Runtime 接口，不启动真实插件主机，也不读写镜像文件：
--   plugin_root / context.plugins：托管能力检测与 plugin_host.step 的最小接口；
--   state.plugin_host.manifest：预置空清单，让真实 plugin_host.step 跳过读文件；
--   shared：bot.sessions 事实 + 额外事实 + 发布记录（读回最后一次发布值）；
--   tick.session_status：按会话 id 返回运行/放键状态，默认 running + released；
--   events：可选事件总线桩（缺省不安装：主控命令保持立即路径，便于离线断言）。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local M = {}

-- bot.sessions 事实值：managed=1 + 角色键（idle/navigate/follow/hunt/survival/
-- equipment/ap/sp）→ Runtime 会话 id。
function M.session_fact(sessions)
    local fact = {managed = "1"}
    for key, id in pairs(sessions or {}) do fact[key] = id end
    return fact
end

-- shared 骨架：read 先读本会话最近一次发布值，再读预置事实；publish 记录值。
-- facts[topic] 直接使用 Runtime read 返回的事实形状（{value=...} 或
-- {session_id=..., value=...} 等），便于复刻会话投影事实。
function M.shared(facts)
    facts = facts or {}
    local published = {}
    return {
        facts = facts,
        published = published,
        read = function(topic)
            local value = published[topic]
            if value ~= nil then return {value = value} end
            return facts[topic]
        end,
        publish = function(topic, value)
            published[topic] = value
            return true
        end,
    }
end

-- 空事件总线桩：publish 只记录，poll 每次返回空批次。挂载后主控的外部意图入口
-- 会启用但拿不到 grant，因此只适合不依赖命令应用时序的托管主流程断言。
function M.bus()
    local bus = {published = {}, polls = 0}
    function bus.publish(topic, value)
        bus.published[#bus.published + 1] = {topic = topic, value = value}
        return #bus.published
    end
    function bus.poll()
        bus.polls = bus.polls + 1
        return {events = {}, next = bus.polls}
    end
    return bus
end

-- 把托管运行时接口装到既有 context 上（不覆盖调用方已提供的 state/tick 字段）。
-- options:
--   sessions       角色键 → 会话 id 映射（写入 bot.sessions 事实）
--   status         会话 id → session_status 结果；缺省 running + control_released
--   default_status 未列入 status 时的缺省会话状态
--   session_status 直接替换 tick.session_status（需要按 id 断言的测试用）
--   facts          额外共享事实（topic → Runtime read 事实形状）
--   shared         直接替换 shared 骨架（例如测试需要组合自定义 read）
--   plugins        显式 plugins API；传 false 模拟旧 Runtime（无插件会话 API）
--   events         挂载事件总线桩；缺省不安装
function M.install(context, options)
    options = options or {}
    context.tick = context.tick or {}
    context.state = context.state or {}
    local sessions = options.sessions or {}
    local facts = options.facts or {}
    facts["bot.sessions"] = {value = M.session_fact(sessions)}
    context.plugin_root = options.plugin_root or "/test/bot"
    if options.plugins ~= false then
        context.plugins = options.plugins or {
            start = function(_, id) return id end,
            stop = function() return true end,
        }
    end
    context.state.plugin_host = context.state.plugin_host or {manifest = {entries = {}, order = {}}}
    context.shared = options.shared or M.shared(facts)
    local status = options.status or {}
    local default_status = options.default_status or {status = "running", control_released = true}
    context.tick.session_status = options.session_status
        or function(session_id) return status[session_id] or default_status end
    context.tick.script_id = context.tick.script_id or "controller"
    if options.events then context.events = options.events end
    return context
end

return M
