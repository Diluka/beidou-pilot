-- 成长事务的动作代理门禁（T4.2c 切片 2）：equipment/ap/sp 的最终事务在
-- growth_arbiter 已授予租约、且动作代理启用时改由主控会话执行；成长仲裁关闭、
-- action_proxy=0 或旧镜像（无事件总线）时保持原本地直提路径。
--
-- 仲裁已启用但没有可用租约时返回 false, "lease_unavailable"：不允许绕过仲裁
-- 直接提交不可逆事务，由调用方保持等待/让出窗口。请求发布失败（事件总线拒绝）
-- 时退回本地直提：主控没有收到请求，不存在跨会话已派发未确认，重复提交风险为零；
-- 降级事件限频记录。
local action_client = require("legacy.lib.action_client")
local io_module = require("lib.io")
local M = {}

local PLUGIN_PREFIX = "growth:"
local DEGRADE_LOG_INTERVAL = 10

-- 代理路径：发布事务请求；成功返回 true, "<op>_requested_proxy"。
-- 本地直提路径：调用调用方提供的 native 闭包并原样返回其结果。
function M.submit(context, worker, slot, op, fields, native)
    local state = context.state
    if type(state) ~= "table" then return native() end
    local arbiter = state.growth_arbiter
    local proxy = action_client.enabled(context, state.bot_root)
    if type(arbiter) ~= "table" or arbiter.enabled ~= true or not proxy then return native() end
    if arbiter.granted ~= true or type(arbiter.request_id) ~= "string" or arbiter.request_id == "" then
        return false, "lease_unavailable"
    end
    fields = fields or {}
    fields.lease = arbiter.request_id
    local request_id, reason = action_client.request(context, PLUGIN_PREFIX .. worker, slot, op, fields)
    if request_id then return true, op .. "_requested_proxy" end
    local now = tonumber(context.tick and context.tick.time) or 0
    if not state.growth_action_degrade_at or now - state.growth_action_degrade_at >= DEGRADE_LOG_INTERVAL then
        state.growth_action_degrade_at = now
        pcall(io_module.event, context, "growth/action_proxy_degrade", {
            worker = worker,
            op = op,
            reason = tostring(reason),
            session_id = context.tick and context.tick.script_id,
        })
    end
    return native()
end

return M
