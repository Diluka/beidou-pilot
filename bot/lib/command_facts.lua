-- 命令事实（T4.3 R2 切片 6）：把主控的命令事件、持久命令状态事实与行为命令映射
-- 从 main.lua 收口到本模块。收口三块与命令相关、但不需要主控状态机参与的事实：
--
-- 1) 应用成功的业务命令发布恰好一条 `command.<kind>` 总线事件（浅层标量）并写
--    `command/event` 审计；被拒绝、superseded/expired 的命令不发布；
-- 2) 每 tick 把主控当前行为命令投影为 `bot.command_state` 共享事实（TTL 1s），
--    签名变化时写 `command/state` 审计；
-- 3) 把行为命令映射为行为事实（kind/target），由主控调用自身 set_behavior 应用，
--    行为状态归属保持不变。
--
-- 本模块只读 context、主控 memory 与命令表，不持有行为状态，也不改动事件时机。
local io_module = require("lib.io")

local M = {}

-- R1f/R1b：获得应用窗口并已应用命令发布 `command.<kind>` 总线事件（浅层标量）。
-- status/revive 等只读或生命优先命令不在事件范围内。
local EVENT_KINDS = {hunt = true, follow = true, stay = true, stop = true, move = true, supply = true}
-- 与主控其它共享事实一致：每 tick 重发一次做租约式续期。
local STATE_TTL_MS = 1000

-- 应用成功的命令发布恰好一条总线事件并写审计。事件总线缺失或发布失败时不写
-- 审计；被拒绝、superseded/expired 的命令由调用方跳过本函数，不发布事件。
function M.publish_event(context, command, now)
    if not EVENT_KINDS[command.kind] then return end
    local value = {
        kind = command.kind,
        request_id = tostring(command.id),
        source = command.source ~= nil and tostring(command.source) or "host",
        issued_at = now,
        ttl = tonumber(command.ttl) or 0,
    }
    if command.target ~= nil then value.target = tostring(command.target) end
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return end
    local called, seq = pcall(api.publish, "command." .. command.kind, value, {level = "normal"})
    if called and seq ~= nil then
        io_module.event(context, "command/event", value)
    end
end

-- 当前行为命令的持久投影与签名审计。字段集合保持 R1f-2a 契约：kind/issued_at_ms
-- 恒有，target/request_id/source 仅在存在时写入；共享事实与审计使用同一张浅层标量表。
function M.publish_state(context, memory, behavior)
    local shared = context.shared
    if not shared then return end
    local state = {
        kind = behavior.kind,
        issued_at_ms = behavior.issued_at_ms,
    }
    if behavior.target then state.target = behavior.target end
    if behavior.request_id then state.request_id = behavior.request_id end
    if behavior.source then state.source = behavior.source end
    shared.publish("bot.command_state", state, STATE_TTL_MS, "role")
    local signature = tostring(behavior.kind) .. "|" .. tostring(behavior.target) .. "|"
        .. tostring(behavior.request_id)
    if memory.command_state_signature ~= signature then
        memory.command_state_signature = signature
        io_module.event(context, "command/state", state)
    end
end

-- 行为命令 → 行为事实映射：follow 带目标；hunt 保持 target 空；stop/stay/move
-- 回到 idle。其它命令不改变当前行为事实。
function M.behavior_for(command)
    local kind = command.kind
    if kind == "follow" then return "follow", command.target end
    if kind == "hunt" then return "hunt" end
    if kind == "stop" or kind == "stay" or kind == "move" then return "idle" end
end

return M
