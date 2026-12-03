-- Private host lease projection. The marker keeps the controller parked until
-- explicitly removed; the shorter interaction deadline never ends that hold.
--
-- R4 机械切片 C：主控 workflow 窗口的到达停驻判定、补给装备窗口选择、
-- controller_context 的成长窗口事实投影与 bot.workflow_yield claim 构造收口到
-- 本模块。除 read 读取文件外只做纯计算：不读时钟、不发布事实、不改 memory，
-- 世界观察、会话表与当前时间都由调用方传入；marker 读取条件、停手清理、动作
-- 派发、让行 publish 与全部事件仍由主控 main.lua 持有。
local M = {}

function M.read(root, instance_id, controller_id, character_id)
    if not instance_id or not controller_id or not character_id or character_id <= 0 then return end
    local file = io.open(root .. "/workflow-input.conf", "r")
    if not file then return end
    local text = file:read(513)
    file:close()
    if not text or #text > 512 then return end
    local version, kind, token, instance, controller, character, scene, deadline, suffix = text:match(
        "^([12]) (%l+) ([0-9a-f]+) ([%w_-]+) ([0-9a-f]+) (%d+) (%d+) (%d+)([^\n]*)\n$")
    if (kind ~= "quest" and kind ~= "supply") or #token ~= 32 or controller ~= controller_id
        or instance ~= instance_id or tonumber(character) ~= character_id or #scene > 15 or #deadline > 12 then return end
    local equipment_ref
    if version == "2" then
        equipment_ref = suffix:match("^ (eq1|[%w_.|%-]+)$")
        if kind ~= "supply" or not equipment_ref or #equipment_ref > 240 then return end
    elseif suffix ~= "" then return end
    return {kind = kind, token = token, character_id = character_id, equipment_ref = equipment_ref,
        scene_generation = tonumber(scene), expires_at = tonumber(deadline)}
end

-- 补给撤退的交接是否已原生确认到达：只有 handoff_id 存在且状态为 arrived 才算
-- 停驻。主控原先的局部变量只在条件中消费真值，false 与 nil 等价。
function M.parked(retreat)
    if not retreat or not retreat.handoff_id or retreat.status ~= "arrived" then return false end
    return true
end

-- 选择本轮要驱动的补给装备窗口：必须已到达（由调用方先用 parked 门禁）、本次
-- 运行时观察到 growth_sessions、marker 是带 equipment_ref 的 supply 窗口、场景
-- 代次与当前世界一致且尚未过期。返回原 marker 表，主控据此写 memory.growth_workflow。
function M.select(marker, world, growth_sessions, now)
    if not growth_sessions or not marker then return end
    if marker.kind ~= "supply" or not marker.equipment_ref then return end
    if marker.scene_generation ~= world.scene_generation then return end
    if marker.expires_at <= now then return end
    return marker
end

-- 构造 bot.controller_context 的成长窗口字段：只输出非 nil 字段，缺省字段保持
-- 缺省，主控直接合并到 controller_context，不做二次判断。字段集合与取值和原先
-- 内联构造逐字一致。
function M.workflow_facts(memory, workflow_hold)
    local facts = {}
    if workflow_hold and workflow_hold.token then facts.growth_supply_token = workflow_hold.token end
    local growth_workflow = memory and memory.growth_workflow
    if type(growth_workflow) == "table" then
        if growth_workflow.token then facts.growth_workflow_token = growth_workflow.token end
        if growth_workflow.equipment_ref then
            facts.growth_workflow_equipment_ref = growth_workflow.equipment_ref
        end
        if growth_workflow.expires_at then facts.growth_workflow_expires_at = growth_workflow.expires_at end
        if growth_workflow.scene_generation then
            facts.growth_workflow_scene_generation = growth_workflow.scene_generation
        end
    end
    return facts
end

-- 构造 bot.workflow_yield claim 表；发布仍由主控在命中 marker 的分支里完成。
-- allow_input 只在没有装备引用、场景代次一致且窗口未过期时放行。会话名映射按
-- 原顺序合并：先 behavior 会话，再由 growth 会话覆盖同名项。
function M.claim(marker, character_id, scene_generation, survival_session_id, behavior_sessions, growth_sessions, now)
    local claim = {kind = marker.kind, token = marker.token, request_id = marker.token,
        character_id = character_id, scene_generation = scene_generation,
        survival = survival_session_id,
        allow_input = not marker.equipment_ref and marker.scene_generation == scene_generation
            and marker.expires_at > now}
    for name, id in pairs(behavior_sessions) do claim[name] = id end
    for name, id in pairs(growth_sessions or {}) do claim[name] = id end
    return claim
end

return M
