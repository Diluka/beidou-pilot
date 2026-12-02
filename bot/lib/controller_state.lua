-- 主控动作状态事实（T4.3 R1a）：把主控在行为委派之外直接操作角色的窗口投影成
-- 一份共享事实，供行为插件在自主激活前判断“主控是否正在动作”。
--
-- 当前只发布事实（`bot.controller_state`，TTL 1s）并在变化时写 `controller/state`
-- 审计，不改主控现有动作路径、不参与仲裁；行为插件消费在 R1c 起接入，R4 迁移
-- 补给后再评估是否改成仲裁租约（见 docs/BOT_FRAMEWORK.md §9.4）。
--
-- kind 优先级从高到低：主控停手/恢复类窗口先于普通动态动作；同一 tick 只投影
-- 一个 kind。未命中任何窗口时 busy=false，不写 kind。field 表示主控即将在
-- idle/hunt/follow 模式直接执行行为，供自主行为插件接管前让出仲裁。
--
-- R1e：投影追加主控当前 mode 的目标（`target`），作为派生 mode 的目标事实；
-- 自主 follow 会话据此确认跟随对象，目标切换由插件侧撤销并重新激活。
local M = {}

local function busy(kind, state, mode, scene_generation)
    return {
        busy = true,
        kind = kind,
        mode = mode,
        scene_generation = scene_generation,
    }
end

local function growth_claim(state)
    local lane = state.growth_lane
    return type(lane) == "table" and lane.claim ~= nil
end

-- state 是主控 memory；mode 是主控模式；scene_generation 可省略。
-- 返回只含布尔/有限数字/字符串的浅层表，可直接作为共享事实值。
local function project(state, mode, scene_generation)
    if mode == "dead" then return busy("dead", state, mode, scene_generation) end
    if state.revive_pending ~= nil then return busy("revive", state, mode, scene_generation) end
    if state.supply_retreat ~= nil or mode == "retreat" or mode == "supply_hold" then
        return busy("retreat", state, mode, scene_generation)
    end
    if state.quick_move ~= nil then return busy("quick_move", state, mode, scene_generation) end
    if state.primary_idle_request ~= nil or state.primary_move_handoff ~= nil
        or state.primary_idle_release ~= nil then
        return busy("command", state, mode, scene_generation)
    end
    if state.travel ~= nil or mode == "travel" then return busy("travel", state, mode, scene_generation) end
    -- field：主控即将在 idle/hunt/follow 模式直接执行行为（例如回图/避险接管），
    -- 供自主行为插件在接管前让出仲裁。
    if state.controller_field == true then return busy("field", state, mode, scene_generation) end
    if state.idle_rope_exit ~= nil then return busy("rope_exit", state, mode, scene_generation) end
    if growth_claim(state) then return busy("growth", state, mode, scene_generation) end
    if mode == "recover" then return busy("recover", state, mode, scene_generation) end
    return {busy = false, mode = mode, scene_generation = scene_generation}
end

function M.snapshot(state, mode, scene_generation)
    if type(state) ~= "table" then state = {} end
    local snapshot = project(state, mode, scene_generation)
    local bot = state.bot
    local target = type(bot) == "table" and bot.target
    if type(target) == "string" and target ~= "" then snapshot.target = target end
    return snapshot
end

return M
