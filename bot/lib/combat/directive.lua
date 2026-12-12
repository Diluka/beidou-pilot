-- combat directive：把 Goal/Task 内联静态参数或共享事实解析成同一份执行体内部指令。
--
-- directive 表达执行期间可以高频变化、可丢弃的内容（区域、模式、目标、锁定纪元）；
-- combat Goal 只表示一场战斗会话。解析只做字段归一与归属校验，不持有时序状态。
local M = {}

M.DEFAULT_TOPIC = "agent.combat.directive"
M.MODES = {area_continuous = true, area_single = true, objects = true}

local function number(value)
    if type(value) == "boolean" then return nil end
    local parsed = tonumber(value)
    if parsed == nil or parsed ~= parsed or parsed == math.huge or parsed == -math.huge then return nil end
    return parsed
end

-- objects 模式的 object_ids 在线格式是逗号分隔 uint32。
function M.parse_object_ids(text)
    if type(text) == "number" then return {text} end
    if type(text) ~= "string" or text == "" then return nil, "object_ids_missing" end
    local ids = {}
    for token in text:gmatch("[^,]+") do
        local id = number(token)
        if id == nil or id <= 0 or id % 1 ~= 0 then return nil, "object_ids_invalid" end
        ids[#ids + 1] = id
    end
    if #ids == 0 then return nil, "object_ids_missing" end
    return ids
end

local function region_from(source)
    local left = number(source.region_left)
    local top = number(source.region_top)
    local right = number(source.region_right)
    local bottom = number(source.region_bottom)
    if left == nil or top == nil or right == nil or bottom == nil then return nil end
    if left > right or top > bottom then return nil, "region_invalid" end
    return {left = left, top = top, right = right, bottom = bottom}
end

local function build(source)
    local mode = source.mode
    if not M.MODES[mode] then return nil, "mode_invalid" end
    local directive = {
        mode = mode,
        version = number(source.version) or 0,
        selection_epoch = number(source.selection_epoch) or 0,
        focus_object_id = number(source.focus_object_id),
    }
    if mode ~= "objects" then
        local region, region_reason = region_from(source)
        if not region then return nil, region_reason or "region_missing" end
        directive.region = region
    else
        local ids, ids_reason = M.parse_object_ids(source.object_ids)
        if not ids then return nil, ids_reason end
        directive.object_ids = ids
        directive.region = region_from(source)
    end
    return directive
end

local function task_value(env)
    local fact = type(env.read) == "function" and env.read(env.task_topic) or nil
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil end
    return fact.value
end

local function inline_directive(task)
    if type(task.directive_topic) == "string" and task.directive_topic ~= "" then return nil end
    if task.mode == nil then return nil end
    return task
end

-- 解析当前 directive：内联参数优先；否则读共享事实。
-- 归属（goal_id/task_id）与地图不匹配时返回 nil,reason，执行体只释放 skill 并等待。
function M.resolve(state, task, world, env)
    local source = inline_directive(task)
    if source then
        local directive, reason = build(source)
        if not directive then return nil, reason end
        directive.source = "task"
        directive.map_id = number(task.map_id) or world.map_id
        if directive.map_id ~= world.map_id then return nil, "map_mismatch" end
        return directive
    end
    local topic = task.directive_topic
    if type(topic) ~= "string" or topic == "" then topic = M.DEFAULT_TOPIC end
    local fact = type(env.read) == "function" and env.read(topic) or nil
    if type(fact) ~= "table" or type(fact.value) ~= "table" then return nil, "directive_missing" end
    local value = fact.value
    if value.task_id ~= nil and tostring(value.task_id) ~= tostring(state.task_id) then
        return nil, "directive_task_mismatch"
    end
    if value.goal_id ~= nil and tostring(value.goal_id) ~= tostring(state.goal_id) then
        return nil, "directive_goal_mismatch"
    end
    local directive, reason = build(value)
    if not directive then return nil, reason end
    directive.source = "shared"
    directive.map_id = number(value.map_id) or world.map_id
    if directive.map_id ~= world.map_id then return nil, "map_mismatch" end
    return directive
end

function M.contains_region(region, x, y)
    if type(region) ~= "table" or type(x) ~= "number" or type(y) ~= "number" then return false end
    return x >= region.left and x <= region.right and y >= region.top and y <= region.bottom
end

function M.candidates(world, directive)
    local result = {}
    local wanted
    if directive.mode == "objects" then
        wanted = {}
        for _, id in ipairs(directive.object_ids) do wanted[id] = true end
    end
    for _, mob in ipairs(world.mobs or {}) do
        local id = tonumber(mob.object_id)
        if id and id > 0 and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and type(mob.x) == "number" and type(mob.y) == "number"
            and ((wanted and wanted[id]) or (not wanted and M.contains_region(directive.region, mob.x, mob.y))) then
            result[#result + 1] = mob
        end
    end
    return result
end

return M
