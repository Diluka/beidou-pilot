-- 主控补给状态机中可机械外移的判定与状态构造（R4 前置切片）。
--
-- 本模块只读 context/state/world 并返回判定结果或状态表；低水位观察仍委托
-- lib.supply 的共享事实投影。停手清理、输入释放、模式转换、事件发送、撤退
-- 行走/路由/回城卷、交接与 workflow_window 仍由主控 main.lua 持有，本模块
-- 不 require main、不调用 player，也不发布事件；后续 #746/R4 切片再迁移。
local supply = require("legacy.lib.supply")
local M = {}

-- 低水位事实读取：与主控原先的 check_supply 等价，不缓存观察结果。
function M.check_supply(context, world)
    return supply.current(context, world)
end

-- 撤退与补给门禁所需的世界观察是否完整：地图、场景代次、坐标与正 HP。
-- 主控用它决定能否确认撤退现场（原局部变量 retreat_observed）。
function M.retreat_observed(world)
    local character = world.character or {}
    return world.ready and type(world.map_id) == "number" and type(world.scene_generation) == "number"
        and type(character.x) == "number" and type(character.y) == "number"
        and type(character.hp) == "number" and character.hp > 0
end

-- 构造 memory.supply_retreat。handoff_id 由主控计算后传入；自动补给
-- （source=resident_supply）产生交接时才记录 resume_kind，跟随目标撤退时
-- 才保留 resume_target。交接流程本身仍留在主控。
function M.retreat_record(facts)
    local handoff, source, previous = facts.handoff_id, facts.source, facts.previous
    return {
        reason = facts.reason,
        request_id = facts.request_id,
        source = source,
        status = "withdrawing",
        handoff_id = handoff,
        resume_kind = source == "resident_supply" and handoff and previous or nil,
        resume_target = previous == "follow" and facts.target or nil,
        resume_suspended = facts.travel_suspended,
    }
end

-- 命令循环的撤退/补给保护门禁。返回：
--   "ignore"  命令不在保护范围，主控继续其它准入检查；
--   "protect" 拒绝命令，reason 为 supply_protected；
--   "leave"   自动补给交接已完成/失败后允许离开 supply_hold。
-- check_supply 是主控传入的低水位观察回调，仅在原判定条件满足时调用。
function M.command_gate(command_kind, retreat, supply_requested, retreat_observed, check_supply)
    if command_kind ~= "hunt" and command_kind ~= "follow" and command_kind ~= "travel"
        and command_kind ~= "move" then
        return "ignore"
    end
    local resume_scoped = retreat and retreat.handoff_id and retreat.status == "arrived"
        and command_kind == "hunt"
    local leave = retreat and (retreat.failed or resume_scoped) and not supply_requested
        and retreat_observed and check_supply().status == "full"
    if leave then return "leave" end
    return "protect", "supply_protected"
end

-- 补给命令忙碌判定：quick move 优先于进行中的 scoped 交接。
function M.supply_busy(quick_move, retreat)
    if quick_move then return "move_busy" end
    if retreat and retreat.handoff_id and not retreat.failed then return "supply_in_flight" end
end

-- 地图绑定的 supply guard 判定：低水位/错误是否阻断自动回图，以及是否必须
-- 撤退到安全图。返回 nil 表示不阻断；否则返回 {reason, dangerous_map,
-- retreat_required}。停手、撤退记录与事件发送仍由主控执行。
function M.map_binding_guard(supply_guard, hunt_map, safe_map, map_id, scoped_supply)
    local status, reason = supply_guard.status, supply_guard.reason
    if not (status == "low" or status == "error" or reason == "supply_plan_required") then return nil end
    local dangerous_map = (hunt_map ~= nil and map_id == hunt_map)
        or (safe_map ~= nil and map_id ~= safe_map)
    return {
        reason = reason,
        dangerous_map = dangerous_map,
        retreat_required = not scoped_supply and reason == "low" and dangerous_map,
    }
end

-- 撤退失败的状态与事件载荷：failed 字段由主控按原顺序先设置；本函数写入
-- status/protection_reason 并返回 supply/retreat 事件值。停止 travel、模式
-- 转换、事件发送与清理 inflight 仍由主控负责。
function M.retreat_failure_record(retreat, reason, map_id, session_id)
    retreat.status, retreat.protection_reason = retreat.cancelled and "stopped" or "holding", reason
    return {
        map_id = map_id,
        goal = retreat.goal,
        reason = reason,
        result = "failed",
        session_id = session_id,
        request_id = retreat.request_id,
    }
end

return M
