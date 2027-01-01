-- combat directive：把 Goal/Task 内联静态参数或共享事实解析成同一份执行体内部指令。
--
-- directive 表达执行期间可以高频变化、可丢弃的内容（区域、模式、目标、锁定纪元）；
-- combat Goal 只表示一场战斗会话。解析只做字段归一与归属校验，不持有时序状态。
local protocol = require("lib.agent.protocol")
local terrain = require("lib.terrain")
local range = require("lib.hunt_range")
local mob_filter = require("lib.combat.mob_filter")
local band = require("lib.hunt.band")
local audit = require("lib.combat.audit")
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
    local types, reason = mob_filter.parse(source.mob_ids)
    if reason or types and (mode == "objects" or source.proximity_range) then return nil, "invalid_mob_ids" end
    local directive = {
        mode = mode,
        types = types,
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

function M.movement(task, world, env, order)
    local fact = env.read(protocol.state_topic("movement"))
    local move = fact and fact.value
    if not move or move.goal_id ~= task.goal_id or move.request_id ~= task.request_id
        or move.map_id ~= world.map_id or move.scene_generation ~= world.scene_generation
        or (task.map_id and task.map_id ~= world.map_id) then return nil end
    if order and (move.hunt_version ~= order.version
        or (order.movement_id and move.task_id ~= order.movement_id)) then return nil end
    if order and order.scope_seq and (move.scope_seq ~= order.scope_seq or move.applied_version ~= order.version) then
        -- 已读新版、仍在收尾：不能把旧行走段或起跳确认当成本轮授权。
        return {can_redirect = false}
    end
    return move
end

-- 导航中的选区跟随本拍地面行走段，而不是覆盖起终点的固定矩形。
-- 路段失效只是这拍不能攻击，不能把前方暂时没怪当作整段导航已清场。
function M.escort_directive(task, world, env, move)
    local c = world.character
    if not move or move.phase ~= "executing" or not move.walk_to or not move.platform
        or c.on_ground ~= true or c.on_rope then
        return nil, "movement_priority"
    end
    local sign = move.walk_to > move.x and 1 or -1
    local direction = sign == 1 and "right" or "left"
    if (move.walk_to - c.x) * sign <= 0 or env.facing() ~= direction then return nil, "movement_priority" end
    local nav = env.navigation()
    if not nav or terrain.platform_at(nav, c.x, c.y, nav.model.stand_height) ~= move.platform then
        return nil, "movement_priority"
    end
    if world.monsters_complete ~= true then return nil, "monsters_incomplete" end
    local region = region_from(task)
    if task.region_left and not region then return nil, "region_invalid" end
    return {
        mode = "area_continuous", region = region, direction = direction, walk_to = move.walk_to,
        landing_platform = move.landing_platform, landing_x = move.landing_x,
        platform = move.platform, navigation = nav, scene_generation = move.scene_generation,
    }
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
    if task.escort then return M.escort_directive(task, world, env, M.movement(task, world, env)) end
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

local function along_route(directive, origin, mob, shot)
    local dx = mob.x - origin.x
    local sign = directive.direction == "right" and 1 or -1
    if dx * sign <= 0 or directive.region and not M.contains_region(directive.region, mob.x, mob.y) then return false end
    local on_path = (mob.x - directive.walk_to) * sign <= 0
    -- 飞行怪没有稳定的脚下平台，只考虑当前朝向的实际几何。出手前仍要核实弹道和近身挥击。
    if mob.can_fly == true then
        return on_path and shot and mob.attack_rect and range.may_overlap(shot, origin, mob, directive.direction)
    end
    local platform = terrain.platform_at(directive.navigation, mob.x, mob.y, 12)
    if platform == directive.platform then return on_path end
    -- 只顺手清下一跳落点上的怪，不把相邻楼层整片纳入赶路目标。
    local x, r = directive.landing_x, mob.attack_rect
    return x and platform == directive.landing_platform and r and r.left <= x and x <= r.right
        and shot and range.may_overlap(shot, origin, mob, directive.direction)
end

function M.candidates(world, directive, shot)
    local result = {}
    local wanted
    if directive.mode == "objects" then
        wanted = {}
        for _, id in ipairs(directive.object_ids) do wanted[id] = true end
    end
    for _, mob in ipairs(world.mobs or {}) do
        local id = tonumber(mob.object_id)
        if id and id > 0 and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and type(mob.x) == "number" and type(mob.y) == "number" then
            local include
            if wanted then
                include = wanted[id]
            elseif directive.walk_to then
                include = along_route(directive, world.character, mob, shot)
            else
                include = M.contains_region(directive.region, mob.x, mob.y)
            end
            if include and (not directive.types or directive.types[mob.template_id])
                and (not directive.assignment or audit.check(directive.audit, directive.kind,
                    band.target(directive.assignment, mob, directive.target_scope))) then
                result[#result + 1] = mob
            end
        end
    end
    return result
end

-- 区域连续允许原版在本轮候选间替选，不改变独立锁定/指定对象的语义。
function M.interchangeable(shot, list, extra)
    if #list + (extra and #extra or 0) < 2 then return end
    shot.interchangeable = {}
    for _, mob in ipairs(list) do shot.interchangeable[mob.object_id] = true end
    if extra then
        for _, mob in ipairs(extra) do shot.interchangeable[mob.object_id] = true end
    end
end

-- 机动接战每拍只借一组反向射线。被挡后下一拍从后一个候选开始，转身时仍要重验。
function M.open_side(world, shot, list, side, ray, offset)
    M.interchangeable(shot, list)
    for i = 1, #list do
        local index = ((offset or 0) + i - 1) % #list + 1
        local mob = list[index]
        local status, why = range.evaluate(shot, world.character, mob, side, ray, world)
        if status == "inside" then return mob, index - 1 end
        if status == "blocked" or why == "terrain_clearance_unknown" then return nil, index end
    end
end

-- 炮位不追对象。按本拍真实投射带和原版射线先查正面，再查背面；
-- 相邻层按受击框选，不要求怪物脚点和射手落在同一窗口。
function M.turret(order, world, shot, facing, ray, types, offset)
    local c = world.character
    if facing ~= "left" and facing ~= "right" then return nil, "facing_unknown" end
    local skip, front, back = {}, {}, {}
    shot.scan_cache = {left = {}, right = {}}
    local reverse = facing == "left" and "right" or "left"
    if shot.pressure and shot.pressure[facing] and not shot.pressure[reverse] then
        facing, reverse = reverse, facing
    end
    for id in (order.skip_ids or ""):gmatch("%d+") do skip[tonumber(id)] = true end
    for _, mob in ipairs(world.mobs) do
        if mob.object_id and mob.object_id > 0 and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and mob.x and mob.y and mob.attack_rect and not skip[mob.object_id] and (not types or types[mob.template_id]) then
            if range.may_overlap(shot, c, mob, facing) then front[#front + 1] = mob end
            if range.may_overlap(shot, c, mob, reverse) then back[#back + 1] = mob end
        end
    end
    -- 一拍最多 12 条原版射线，弓弩两个起点。背面有候选时给它留一次，
    -- 超额部分逐拍轮转，不能让墙前几只怪永远占满查询。
    local budget = 12 // #shot.effects[1].geometry.near_candidates
    local reason = "turret_empty"
    for i, targets in ipairs({front, back}) do
        local side = i == 1 and facing or reverse
        local limit = i == 1 and #back > 0 and budget - 1 or budget
        local start = #targets > limit and offset or 0
        table.sort(targets, function(a, b) return math.abs(a.x - c.x) < math.abs(b.x - c.x) end)
        for j = 1, math.min(#targets, limit) do
            local mob = targets[(start + j - 1) % #targets + 1]
            local status, why = range.evaluate(shot, c, mob, side, ray, world)
            if status == "inside" then return mob, side end
            if status == "blocked" or why == "terrain_clearance_unknown" then budget = budget - 1 end
            if reason ~= "terrain_clearance_unknown" then reason = why end
        end
        if #targets > limit then reason = "terrain_clearance_unknown" end
    end
    return nil, reason
end

-- 同层顺手接射不扩大追击区。只补当前位置有攻击机会的主攻，不为窗口外目标另找站位。
function M.continue_here(order, world, graph, shot, env, types, assignment, stats)
    local c = world.character
    local here = terrain.platform_at(graph, c.x, c.y, 12)
    if not here or here ~= order.platform or order.target_scope == "edge" then return end
    local g = shot.effects[1].geometry
    local reach = g.far_x or math.max(-g.min_x, g.max_x)
    local candidates = M.candidates(world, {region = {left = c.x - reach, right = c.x + reach,
        top = c.y - 120, bottom = c.y + 120},
        types = types, assignment = assignment, audit = stats, kind = "primary"})
    local facing = env.facing()
    if facing ~= "left" and facing ~= "right" then return end
    local region = region_from(order)
    table.sort(candidates, function(a, b) return math.abs(a.x - c.x) < math.abs(b.x - c.x) end)
    for _, mob in ipairs(candidates) do
        if not mob.can_fly and terrain.platform_at(graph, mob.x, mob.y, 12) == here
            and not M.contains_region(region, mob.x, mob.y)
            and range.may_overlap(shot, c, mob, facing) then
            local status, _, direction = env.aim(shot, c, mob, facing, env.attack_terrain(), world)
            if status == "inside" and direction == facing then return mob end
        end
    end
end

-- 只为走到主攻的攻击站位清障。怪在高处时可能要反向拉开，不能直接用怪物横坐标代替行走终点。
function M.blockers(world, graph, target, types, shot, region, facing, assignment, stats)
    local c = world.character
    if not c.on_ground or not graph or not world.monsters_complete or target.can_fly then return end
    local here = terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
    if not here then return end
    -- 先求不穿越平台边界的几何站位，不实际下发；若连这段路都不存在，就不为杂怪停步。
    local point = range.approach(shot, c, target, graph.platforms[here], world, nil, nil, audit.room(assignment, stats))
    if not point or (point.x - c.x) * (target.x - c.x) <= 0
        or (point.x > c.x and "right" or "left") ~= facing then return end
    local route = {navigation = graph, platform = here, region = region, direction = facing, walk_to = point.x}
    route.assignment, route.audit, route.kind = assignment, stats, "clear"
    local result
    for _, mob in ipairs(M.candidates(world, route, shot)) do
        if mob ~= target and (not types or mob.template_id and not types[mob.template_id]) and mob.attack_rect then
            result = result or {}
            result[#result + 1] = mob
        end
    end
    return result
end

-- 附近首战先清本平台和原地能打的飞行怪。邻层不跨层追击。
function M.hunt_candidates(order, world, graph, shot, env, types, assignment, stats, technique)
    local skip, here, nearby, flying = {}, {}, {}, {}
    for id in (order.skip_ids or ""):gmatch("%d+") do skip[tonumber(id)] = true end
    local window = {region = region_from(order), types = types, assignment = assignment, audit = stats,
        target_scope = order.target_scope, kind = order.target_scope or "primary"}
    for _, mob in ipairs(M.candidates(world, window)) do
        if not skip[tonumber(mob.object_id)] then
            if mob.can_fly == true then
                if mob.attack_rect then flying[#flying + 1] = mob end
            else
                local platform = terrain.platform_at(graph, mob.x, mob.y, 12)
                if platform == order.platform then
                    here[#here + 1] = mob
                elseif platform and order.local_area then
                    nearby[#nearby + 1] = mob
                end
            end
        end
    end
    local c = world.character
    if #flying > 0 then
        if assignment then M.interchangeable(shot, flying, here) end
        local adjust = {}
        for _, mob in ipairs(flying) do
            -- 本轮仅看几何，不在筛选时耗尽原生射线额度。提前交接与最终出手各自核实真实弹道。
            local status, reason = env.aim(shot, c, mob, env.facing(), nil, world)
            if status == "inside" or reason == "terrain_clearance_unknown" then
                here[#here + 1] = mob
            elseif status == "outside" or status == "variable" then
                adjust[#adjust + 1] = mob
            end
        end
        if assignment then shot.interchangeable = nil end
        flying = adjust
    end
    if #here > 0 then return here, false end
    for _, mob in ipairs(nearby) do
        local status = env.aim(shot, world.character, mob, env.facing(), env.attack_terrain(), world)
        if status == "inside" then here[#here + 1] = mob end
    end
    if #here > 0 then return here, true end
    -- 邻台不值得追过去，但当前脚点可能有合适的战斗起跳窗口。只允许本地出手。
    if technique and technique.can_start and not (assignment and assignment.platforms) then
        for _, mob in ipairs(nearby) do
            if technique.can_start(graph, c, mob, shot, world, env.facing(), env.attack_terrain()) then
                return {mob}, true
            end
        end
    end
    -- 每拍最多下达一个短移点。先试较近对象，共用本拍投射几何，不复用上一拍位置。
    if #flying > 0 and order.phase == "fight"
        and terrain.platform_at(graph, c.x, c.y, graph.model.stand_height) == order.platform then
        table.sort(flying, function(a, b)
            local da, db = (a.x-c.x)^2 + (a.y-c.y)^2, (b.x-c.x)^2 + (b.y-c.y)^2
            if da ~= db then return da < db end
            return a.object_id < b.object_id
        end)
        -- 分区只裁目标窗口，不把原先 400px 战场的短移预算缩到补位带的一半。
        local limit = assignment and 200 or (order.region_right - order.region_left) / 2
        local room = audit.room(assignment, stats)
        local probe = {effects = shot.effects, free_aim = shot.free_aim, intervening = shot.intervening}
        if assignment then M.interchangeable(probe, flying) end
        if shot.effects[1].geometry.melee_guard then probe.scan_cache = {left = {}, right = {}} end
        for _, mob in ipairs(flying) do
            local point = range.approach(probe, c, mob, graph.platforms[order.platform], world, nil, limit, room)
            if point and terrain.platform_at(graph, point.x, point.y, graph.model.stand_height) == order.platform then
                return {mob}, false, point
            end
        end
    end
    return here, true
end

return M
