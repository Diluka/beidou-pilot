-- dev 阶段的目标来源：读取 /work/bot/agent-goal.conf，文件内容变化时由入口提交新目标。
--
-- 行式 key=value，仅为 P2 真机验收提供外部目标入口；生产接线后由真实调用方
-- （navigate/follow/hunt 等）通过目标协议提交，不再使用本文件。
local M = {}

function M.parse(text)
    if type(text) ~= "string" then return nil, "unavailable" end
    local values = {}
    for line in text:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if key then values[key] = value end
    end
    local id = values.id
    if not id or id == "" then return nil, "missing_id" end
    local kind = values.kind or "point"
    if kind == "attack" or kind == "combat" then
        local spec = {kind = "attack", directive = {}}
        local directive = spec.directive
        directive.mode = values.mode
        directive.map_id = tonumber(values.map_id)
        for _, field in ipairs({"region_left", "region_top", "region_right", "region_bottom",
            "selection_epoch", "focus_object_id"}) do
            directive[field] = tonumber(values[field])
        end
        if values.object_ids and values.object_ids ~= "" then directive.object_ids = values.object_ids end
        if values.directive_topic and values.directive_topic ~= "" then
            spec.directive_topic = values.directive_topic
            spec.directive = nil
        end
        if not directive.mode and not spec.directive_topic then return nil, "missing_mode" end
        spec.hp_floor = tonumber(values.hp_floor)
        spec.skill_id = tonumber(values.skill_id)
        spec.range_policy = values.range_policy
        spec.proximity_range = tonumber(values.proximity_range)
        return {id = id, spec = spec}
    end
    if kind ~= "point" and kind ~= "platform" then return nil, "invalid_kind" end
    local target = {kind = kind}
    if kind == "point" then
        target.x = tonumber(values.x)
        target.y = tonumber(values.y)
        if target.x == nil or target.y == nil then return nil, "invalid_point" end
    else
        target.platform = tonumber(values.platform)
        target.x = tonumber(values.x)
        target.y = tonumber(values.y)
        if target.platform == nil then return nil, "invalid_platform" end
    end
    target.tolerance = tonumber(values.tolerance) or 12
    target.stay_after_arrival = values.stay_after_arrival == "1"
    if values.block and values.block ~= "" then target.block = values.block end
    -- dev 协同验收：avoid_damage=1 时导航 Goal 并发 combat 清怪。
    if values.avoid_damage == "1" then
        target.avoid_damage = true
        for _, field in ipairs({"region_left", "region_top", "region_right", "region_bottom",
            "combat_skill_id", "combat_proximity_range", "combat_hp_floor"}) do
            target[field] = tonumber(values[field])
        end
    end
    return {id = id, spec = {kind = "navigate", target = target}}
end

function M.read(path)
    local file = io.open(path, "r")
    if not file then return nil, "unavailable" end
    local text = file:read("*a")
    file:close()
    return M.parse(text)
end

return M
