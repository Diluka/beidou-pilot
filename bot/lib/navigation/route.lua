-- 只规划到目标地图。接近门户、用卷、菜单操作和到图后的定位由执行器负责。
local M = {}

local SCROLL, RESERVE = 2030000, 10

local function quantity(value)
    return type(value) == "number" and value >= 0 and value % 1 == 0
end

local function map_id(value)
    return quantity(value) and value > 0 and value < 999999999
end

-- 原生 world-map route 返回的是整段有向路线。断链、缺坐标时不采纳其局部片段。
local function valid_route(legs, from, goal)
    if type(legs) ~= "table" then return false end
    for _, leg in ipairs(legs) do
        if type(leg) ~= "table" or not map_id(leg.from) or not map_id(leg.to) or leg.from == leg.to
            or (from and leg.from ~= from) or type(leg.portal) ~= "string" or leg.portal == "" then
            return false
        end
        local point = type(leg.portal_at) == "table" and leg.portal_at[1]
        if type(point) ~= "table" or type(point[1]) ~= "number" or type(point[2]) ~= "number" then return false end
        from = leg.to
    end
    return not goal or from == goal
end

-- 超级传送也算一段，必须严格缩短全程。同样长的回城路线优先用通用卷。
local function better(a, b)
    if a.cost ~= b.cost then return a.cost < b.cost end
    if a.teleport ~= b.teleport then return not a.teleport end
    if a.mesos ~= b.mesos then return a.mesos < b.mesos end
    return a.scroll_count > b.scroll_count
end

-- routes 是原生腿序列的数组，teleports 是 #792 针对本目标的 candidates。
-- 仅在当前出发地图已具备交接条件时开放传送；价格是参考值，执行器另核对实价。
function M.plan(from, goal, options)
    if not map_id(from) then return nil, "map_unknown" end
    if not map_id(goal) then return nil, "invalid_target" end
    local start = {from = from, to = from, legs = {}, cost = 0, mesos = 0, scroll_count = 0, teleport = false}
    if from == goal then return start end

    options = options or {}
    local routes, links = {}, {[from] = {}, [goal] = {}}
    local function connect(source, destination, legs)
        links[source] = links[source] or {}
        links[destination] = links[destination] or {}
        local list = links[source]
        list[#list + 1] = {to = destination, legs = legs}
    end

    -- 两条查询路线在中途相交且出口不同，交点也是可换乘的地点。
    local successor = {}
    local function add_route(legs)
        if #legs == 0 then return end
        routes[#routes + 1] = legs
        links[legs[1].from] = links[legs[1].from] or {}
        links[legs[#legs].to] = links[legs[#legs].to] or {}
        for _, leg in ipairs(legs) do
            if successor[leg.from] and successor[leg.from] ~= leg.to then links[leg.from] = links[leg.from] or {} end
            successor[leg.from] = leg.to
        end
    end

    local available = quantity(options.scroll_count) and math.max(0, options.scroll_count - RESERVE) or 0
    for _, scroll in ipairs(options.scrolls or {}) do
        if available > 0 and scroll.verified == true and scroll.item_id == SCROLL
            and map_id(scroll.from) and map_id(scroll.to) and scroll.from ~= scroll.to then
            connect(scroll.from, scroll.to, {{kind = "scroll", from = scroll.from, to = scroll.to, item_id = SCROLL}})
        end
    end
    for _, candidate in ipairs(options.teleports or {}) do
        local to = candidate.map_id
        if map_id(to) and (to == goal or candidate.category == "town" or candidate.category == "leveling")
            and valid_route(candidate.remaining, to, goal) then
            -- 即使无法付费，已知的普通余程仍可由其他路段接入。
            add_route(candidate.remaining)
            if options.teleport_ready == true and to ~= from and quantity(options.mesos)
                and quantity(candidate.price) and candidate.price <= options.mesos then
                connect(from, to, {{kind = "teleport", from = from, to = to, fee = candidate.price}})
            end
        end
    end
    for _, legs in ipairs(options.routes or {}) do
        if valid_route(legs) then add_route(legs) end
    end

    -- 只在已知换乘点切开原生路线；连续门户作为整体，不重建或搜索世界地图。
    for _, legs in ipairs(routes) do
        local section = {}
        for _, leg in ipairs(legs) do
            section[#section + 1] = {
                kind = "portal", from = leg.from, to = leg.to, portal = leg.portal, portal_at = leg.portal_at,
            }
            if links[leg.to] then
                connect(section[1].from, leg.to, section)
                section = {}
            end
        end
    end

    -- 按全程代价扩展换乘方案。同一地点较慢但省卷的方案仍可能是唯一能走完全程的方案。
    local open, settled = {start}, {}
    while #open > 0 do
        local first = 1
        for i = 2, #open do
            if better(open[i], open[first]) then first = i end
        end
        local plan = table.remove(open, first)
        if plan.to == goal then return plan end
        if not settled[plan.to] or plan.scroll_count < settled[plan.to] then
            settled[plan.to] = plan.scroll_count
            for _, link in ipairs(links[plan.to]) do
                local entry = link.legs[1]
                local used = plan.scroll_count + (entry.kind == "scroll" and 1 or 0)
                if used <= available and (not settled[link.to] or used < settled[link.to]) then
                    local legs = {table.unpack(plan.legs)}
                    for _, leg in ipairs(link.legs) do legs[#legs + 1] = leg end
                    open[#open + 1] = {
                        from = from, to = link.to, legs = legs, cost = #legs, scroll_count = used,
                        teleport = plan.teleport or entry.kind == "teleport", mesos = plan.mesos + (entry.fee or 0),
                    }
                end
            end
        end
    end
    return nil, "no_route"
end

-- action 只交给调用方一次。transaction 只描述当前段：failed 表示明确失败，
-- confirmed 表示执行器已核对交易和资源变化；未知时冻结进度，不推断成功或重新付费。
function M.step(plan, observed)
    if plan.result then return plan.result end
    local function finish(status, reason, leg)
        plan.result = {status = status, reason = reason, leg = leg}
        return plan.result
    end
    if observed.cancelled then return finish("cancelled") end
    if plan.pending and (observed.transaction == "confirmed" or observed.transaction == "failed") then
        plan.transaction, plan.reason = observed.transaction, observed.reason
    end
    if not map_id(observed.map_id) then return {status = "unknown", reason = "map_unknown"} end

    local index = plan.index or 1
    local leg = plan.legs[index]
    if plan.pending then
        if plan.transaction == "failed" then return finish("replan", plan.reason or "leg_failed", leg) end
        if observed.transaction == "unknown" then return {status = "unknown", reason = "transaction_unknown"} end
        if leg.kind ~= "portal" and plan.transaction ~= "confirmed" then return {status = "waiting"} end
        if observed.map_id == leg.from then return {status = "waiting"} end
        if observed.map_id ~= leg.to then return finish("replan", "unexpected_destination", leg) end
        index = index + 1
        plan.index, plan.pending, plan.transaction, plan.reason = index, false, nil, nil
        leg = plan.legs[index]
    end

    if not leg and observed.map_id == plan.to then return finish("arrived") end
    if not leg or observed.map_id ~= leg.from then return finish("replan", "map_changed", leg) end
    if leg.kind == "scroll" then
        if not quantity(observed.scroll_count) then return {status = "unknown", reason = "inventory_unknown"} end
        local remaining = plan.remaining_scrolls or plan.scroll_count
        if observed.scroll_count < RESERVE + remaining then return finish("replan", "scroll_reserve", leg) end
        plan.remaining_scrolls = remaining - 1
    elseif leg.kind == "teleport" then
        if not quantity(observed.mesos) then return {status = "unknown", reason = "mesos_unknown"} end
        if observed.mesos < leg.fee then return finish("replan", "insufficient_mesos", leg) end
    end
    plan.pending = true
    return {status = "action", leg = leg}
end

return M
