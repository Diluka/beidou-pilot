-- 地面怪按脚下平台归属，飞行怪按可达的接战平台归属。这里只预选几何，
-- 不把预计站位当成弹道已通，出手仍由 combat 核验现场。
local terrain = require("lib.terrain")
local range = require("lib.hunt_range")
local space = require("lib.combat.space")
local mob_filter = require("lib.combat.mob_filter")
local focus = require("lib.combat.focus")
local band = require("lib.hunt.band")
local rotation = require("lib.hunt.rotation")
local visits = require("lib.hunt.visits")
local M = {}

-- 战场用闭区间表示整数脚点；中间分区的两条补位带不能合成一个窗口。
function M.window(field, a, scope, x)
    if not a then return field end
    field.band, field.target_scope = a, scope or "primary"
    local left, right
    if a.zones then
        local zone = a.zones[field.platform]
        left, right = zone.left, zone.right
    elseif scope == "edge" then
        left = x < a.x_min and a.x_min - a.assist_px or a.x_max
        right = left + a.assist_px - 1
    else
        left, right = a.x_min, a.x_max_inclusive and a.x_max or a.x_max - 1
    end
    field.left, field.right = math.max(field.left, left), math.min(field.right, right)
    return field
end

local function group(graph, world, field, skip, types, options)
    local scope = field or options
    local groups, seen, flying = {}, {}, {}
    for _, mob in ipairs(world.mobs) do
        local id = tonumber(mob.object_id)
        if id and id > 0 and not seen[id] and not (skip and skip[id]) and (not types or types[mob.template_id])
            and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and type(mob.x) == "number" and type(mob.y) == "number"
            and band.target(scope.band, mob, scope.target_scope)
            and (not field or mob.x >= field.left and mob.x <= field.right
                and mob.y >= field.top and mob.y <= field.bottom) then
            if mob.can_fly == true then
                -- 先按对象去重。全图扫描再分配候选平台；固定窗口只复核原接战台。
                if mob.attack_rect then
                    seen[id] = true
                    flying[#flying + 1] = mob
                end
            else
                local index = terrain.platform_at(graph, mob.x, mob.y, 12)
                if index and (not field or index == field.platform) then
                    seen[id] = true
                    local list = groups[index] or {}
                    list[#list + 1] = mob
                    groups[index] = list
                end
            end
        end
    end
    return groups, flying
end

function M.members(graph, world, field, skip_ids, types)
    local groups, flying = group(graph, world, field, skip_ids, types)
    local members = groups[field.platform] or {}
    for _, mob in ipairs(flying) do members[#members + 1] = mob end
    return members
end

-- 目标群中只要还有可从原落点接战的怪，就没必要反复重算最后一段路。
-- 这只是保留路线的依据，不能授予出手许可。
function M.covers(graph, world, shot, field, current)
    if not band.inside(field.band, field.x, field.y) then return false end
    local stance = {x = field.x, y = field.y, magic_origin_is_caster = world.character.magic_origin_is_caster}
    for _, mob in ipairs(M.members(graph, world, field)) do
        if current.ids[tonumber(mob.object_id)] and (range.may_overlap(shot, stance, mob, "left")
            or range.may_overlap(shot, stance, mob, "right") or shot.alternate and (
                range.may_overlap(shot.alternate, stance, mob, "left")
                or range.may_overlap(shot.alternate, stance, mob, "right"))) then return true end
    end
    return false
end

-- 只保留最近一张静态图的边和一个起点的落点表，不缓存活怪、选区或攻击判断。
-- 同一次扫描复用落点搜索；临时禁边变化或到期后重新构图。
local cache
local function routes(graph, character, options)
    local here = terrain.platform_at(graph, character.x, character.y, graph.model.stand_height)
    if not here then return {} end
    local speed, jump = options.speed or 100, options.max_jump_height
    local blocked
    if options.blocked and next(options.blocked) then
        local keys = {}
        for key in pairs(options.blocked) do keys[#keys + 1] = key end
        table.sort(keys)
        blocked = table.concat(keys, ",")
    end
    if not cache or cache.graph ~= graph or cache.shortcuts ~= graph.shortcuts
        or cache.speed ~= speed or cache.jump ~= jump or cache.blocked ~= blocked then
        cache = {graph = graph, shortcuts = graph.shortcuts, speed = speed, jump = jump, blocked = blocked,
            search = terrain.arrivals(graph, options)}
    end
    if cache.here ~= here or cache.x ~= character.x then
        cache.here, cache.x = here, character.x
        cache.points = cache.search(here, character.x)
    end
    return cache.points
end
M.routes = routes

-- 本人实际移动能力和临时禁边可能不同，不能用第一处可达落点代表整个集合。
function M.reachable(graph, character, options)
    local arrivals = routes(graph, character, options)
    for index in pairs(options.band.zones) do
        if not arrivals[index] then return false end
    end
    return true
end

-- 同平台重叠窗口中，较小一群的多数成员一致才视为同一群。不能仅因边界碰上
-- 一个游走对象，就让两个大群共享改道确认或失败记录。
function M.same(a, b)
    if a.platform ~= b.platform or a.right < b.left or b.right < a.left
        or a.bottom < b.top or b.bottom < a.top then return false end
    local shared = 0
    for id in pairs(a.ids) do
        if b.ids[id] then shared = shared + 1 end
    end
    return shared * 2 > math.min(a.count, b.count)
end

-- 用技能外包框先排除肯定碰不到的坡段和其他怪，避免逐站位扫描整张图。
-- 这里只做粗筛，分段和近身挥击仍交给 hunt_range。
local function envelope(g)
    local reach, top, bottom = g.far_x, g.min_y, g.max_y
    if g.kind == "forward_bands" then
        local height = reach // g.half_height.divisor
        top, bottom = g.center_y - height, g.center_y + height
    elseif g.kind == "action_rectangle" then
        top, bottom = math.huge, -math.huge
    else
        reach = math.max(-g.min_x, g.max_x)
    end
    for _, box in ipairs(g.boxes or g.melee_guard or {}) do
        reach = math.max(reach, -box[1], box[3])
        top, bottom = math.min(top, box[2]), math.max(bottom, box[4])
    end
    return reach, top, bottom
end

local function intersects(platform, left, right, top, bottom)
    if platform.right < left or platform.left > right then return false end
    local s = platform.segments
    for i = 1, #s, 4 do
        if s[i] <= right and s[i + 1] >= left and math.min(s[i + 2], s[i + 3]) <= bottom
            and math.max(s[i + 2], s[i + 3]) >= top then return true end
    end
    return false
end

local function stance(graph, world, attack, mob, arrivals, speed, only, a)
    local c = world.character
    local rect, g = mob.attack_rect, attack.effects[1].geometry
    if not rect then return end
    local reach, top, bottom = envelope(g)
    local left, right = rect.left - reach, rect.right + reach
    local y1, y2 = rect.top - bottom, rect.bottom - top
    local threats
    if g.melee_guard then
        -- 同一朝向下，目标和干扰对象都要碰到身前的扫描带或挥击框。
        -- 二者间距至多一个射程，另计挥击框越过角色背后的部分。
        local span = reach
        for _, box in ipairs(g.melee_guard) do span = math.max(span, reach - box[1]) end
        threats = {}
        for _, other in ipairs(world.mobs) do
            local r = other.attack_rect
            if not r or r.right >= rect.left - span and r.left <= rect.right + span
                and r.bottom >= y1 + top and r.top <= y2 + bottom then
                threats[#threats + 1] = other
            end
        end
    end
    if band.standing(a, c) and (not only or terrain.platform_at(graph, c.x, c.y, graph.model.stand_height) == only) then
        for _, direction in ipairs({"left", "right"}) do
            local status, reason = range.evaluate(attack, c, mob, direction, nil, world, threats)
            if status == "inside" or reason == "terrain_clearance_unknown" then
                return {x = c.x, y = c.y, eta = 0}
            end
        end
    end
    local best
    for index = only or 1, only or #graph.platforms do
        local platform = graph.platforms[index]
        local points = arrivals[index]
        if points and (not a or not a.zones or a.zones[index]) and (not best or points[1].eta < best.eta)
            and intersects(platform, left, right, y1, y2) then
            -- 从实际来路一侧靠近，而非从平台中心出发。多个入口分别计入最后一段步行。
            local origin = {x = points[1].x, magic_origin_is_caster = c.magic_origin_is_caster, landings = points}
            -- 转场沿途的敌人不等于最终立足点被占，途中仍可提前交接。
            local room = not only and space.room(world, platform, attack, mob)
            local point = range.approach(attack, origin, mob, platform, world, threats, nil, band.room(a, room))
            if point then
                for _, landing in ipairs(points) do
                    local eta = landing.eta + math.abs(landing.x - point.x) / speed
                    if not best or eta < best.eta then best = {x = point.x, y = point.y, eta = eta} end
                end
            end
        end
    end
    return best
end

local function assess(graph, world, shot, field, mobs, options, arrivals, stances, minimum)
    -- 独立狩猎允许原版替选；分区时按本窗口重算，不能把另一区的怪标作可替选。
    local attack = shot
    if shot.effects[1].geometry.melee_guard then
        attack = {effects = shot.effects, free_aim = not field.band, scan_cache = stances.scan_cache}
        if field.band then
            attack.interchangeable = {}
            mob_filter.projectiles(attack, graph, options.types, nil, field.band)
            for _, mob in ipairs(mobs) do attack.interchangeable[mob.object_id] = true end
            stances = {}
        end
    end
    local ids, count, best, assist = {}, 0
    for i, mob in ipairs(mobs) do
        if count + #mobs - i + 1 < minimum then return nil, "blocked" end
        local id = tonumber(mob.object_id)
        local cache, only = stances, nil
        if mob.can_fly == true then
            -- 空中同一对象在不同平台上的站位和代价不能串用。
            only = field.platform
            stances.air = stances.air or {}
            stances.air[only] = stances.air[only] or {}
            cache = stances.air[only]
        end
        if cache[id] == nil then
            local point = stance(graph, world, attack, mob, arrivals, options.speed or 100, only, field.band)
            if shot.alternate and (not point or point.eta > 0) then
                local other = stance(graph, world, shot.alternate, mob, arrivals, options.speed or 100, only, field.band)
                if other and (not point or other.eta < point.eta) then point = other end
            end
            cache[id] = point or false
        end
        local point = cache[id]
        if point then
            count, ids[id] = count + 1, true
            if not best or point.eta < best.eta then best = point end
            if options.focus and focus.priority(options.focus, mob) == 1 then
                local left = focus.remaining(options.focus, mob)
                if left > point.eta then assist = math.max(assist or 0, left) end
            end
        end
    end
    if not best then return nil, "blocked" end
    return {platform = field.platform, left = field.left, right = field.right, top = field.top, bottom = field.bottom,
        ids = ids, count = count, x = best.x, y = best.y, eta = best.eta, assist_seconds = assist,
        band = field.band, target_scope = field.target_scope}
end

function M.refresh(graph, world, shot, field, options)
    local mobs = M.members(graph, world, field, options.skip_ids, options.types)
    if #mobs == 0 then
        if options.skip_ids and #M.members(graph, world, field, nil, options.types) > 0 then return nil, "blocked" end
        return nil, "empty"
    end
    return assess(graph, world, shot, field, mobs, options, routes(graph, world.character, options), {}, 1)
end

-- 沿用改道时每只怪折算的两秒。用实际接战台计算换层，能从本台射到邻层时不算换层。
function M.score(field, graph, c, here, direction, history)
    local stance = terrain.platform_at(graph, field.x, field.y, graph.model.stand_height)
    field.stance, field.factor = stance, visits.factor(history, stance, field.eta, field.count)
    if not field.factor then return end
    local turn = direction and (field.left + field.right - 2 * c.x) * direction < 0
    return 2 * field.count * field.factor - field.eta - (stance ~= here and 4 or 0) - (turn and 2 or 0)
end

local function before(a, b)
    if (a.eta == 0) ~= (b.eta == 0) then return a.eta == 0 end
    if a.score ~= b.score then return a.score > b.score end
    if a.eta ~= b.eta then return a.eta < b.eta end
    if a.platform ~= b.platform then return a.platform < b.platform end
    if a.left ~= b.left then return a.left < b.left end
    return a.top < b.top
end

function M.scan(graph, world, shot, options)
    local groups, flying = group(graph, world, nil, options.skip_ids, options.types, options)
    if not next(groups) and #flying == 0 then return {} end
    local arrivals = routes(graph, world.character, options)
    if #flying > 0 then
        -- 只扩展受击框和技能外包框能相交的可达平台。每个窗口仍由 assess
        -- 校验实际分带、站位和近身挥击，不把粗筛数量作为怪群分数。
        local reach, top, bottom = envelope(shot.effects[1].geometry)
        if shot.alternate then
            local x, y1, y2 = envelope(shot.alternate.effects[1].geometry)
            reach, top, bottom = math.max(reach, x), math.min(top, y1), math.max(bottom, y2)
        end
        for index in pairs(arrivals) do
            local platform = graph.platforms[index]
            for _, mob in ipairs(flying) do
                local r = mob.attack_rect
                if intersects(platform, r.left - reach, r.right + reach, r.top - bottom, r.bottom - top) then
                    local list = groups[index] or {}
                    list[#list + 1] = mob
                    groups[index] = list
                end
            end
        end
    end
    local windows, minimum = {}, options.min_count or 1
    for index, list in pairs(groups) do
        table.sort(list, function(a, b)
            if a.x ~= b.x then return a.x < b.x end
            return a.object_id < b.object_id
        end)
        -- 滑到每个新右端才生成窗口。取最外侧脚点的中点留出走动余量，
        -- 同一批对象的子区间不另立候选；不同窗口仍独立比较，不能累加。
        local previous = 0
        for first, mob in ipairs(list) do
            local last, low, high = first, mob.y, mob.y
            while last < #list do
                local other = list[last + 1]
                if options.target_scope == "edge" and mob.x < options.band.x_min
                    and other.x >= options.band.x_max then break end
                local top, bottom = math.min(low, other.y), math.max(high, other.y)
                if other.x - mob.x > 400 or bottom - top > 240 then break end
                last, low, high = last + 1, top, bottom
            end
            if last > previous and last - first + 1 >= minimum then
                local x, y = (mob.x + list[last].x) / 2, (low + high) / 2
                windows[#windows + 1] = M.window({platform = index, left = x - 200, right = x + 200,
                    top = y - 120, bottom = y + 120, first = first, last = last, count = last - first + 1},
                    options.band, options.target_scope, mob.x)
                previous = last
            end
            if last == #list then break end
        end
    end
    if #windows == 0 then return {} end
    -- 只有已经能原地接战时，才能用怪数上界裁剪更小的窗口。
    table.sort(windows, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return math.abs(a.left + 200 - world.character.x) < math.abs(b.left + 200 - world.character.x)
    end)
    local result, stances = {}, {}
    local c = world.character
    local here = terrain.platform_at(graph, c.x, c.y, graph.model.stand_height)
    if shot.effects[1].geometry.melee_guard then stances.scan_cache = {left = {}, right = {}} end
    for _, field in ipairs(windows) do
        if field.count < minimum then break end
        local members = {table.unpack(groups[field.platform], field.first, field.last)}
        local candidate = assess(graph, world, shot, field, members, options, arrivals, stances, minimum)
        if candidate and candidate.count >= minimum then
            for _, failed in ipairs(options.exclude or {}) do
                if M.same(candidate, failed) then candidate = nil; break end
            end
            if candidate then
                local evidence = rotation.at(options.heat, graph, candidate)
                if evidence and evidence.unsafe then goto continue end
                candidate.rate = evidence and evidence.rate
                candidate.score = M.score(candidate, graph, c, here, options.direction, options.history)
                if not candidate.score then goto continue end
                -- 仅替代同分同耗时下的平台编号排序，不改变可达性、热力风险或途中改道门槛。
                local peer = options.peer
                if peer and not options.band then
                    candidate.shared = peer.x >= candidate.left and peer.x <= candidate.right
                        and peer.y >= candidate.top and peer.y <= candidate.bottom
                end
                -- 有站位样本时不能按怪数裁掉另一处实收更高的小群。
                if options.best_only and not options.heat and not options.peer and not options.compare_team then
                    if not result[1] or before(candidate, result[1]) then result[1] = candidate end
                    if result[1].eta == 0 then minimum = math.max(minimum, result[1].score / 2) end
                else
                    result[#result + 1] = candidate
                end
            end
        end
        ::continue::
    end
    table.sort(result, before)
    if options.compare_team then options.candidates = result end
    if options.best_only and (options.heat or options.peer) then
        local best = options.heat and rotation.best(result) or result[1]
        if best and options.peer and not options.band and not best.shared then
            for _, other in ipairs(result) do
                if other.shared and other.score == best.score and other.eta == best.eta and other.rate == best.rate then
                    other.selection_basis = best.selection_basis
                    return {other}
                end
            end
        end
        return {best}
    end
    return result
end

-- 到达估算只算到平台入口。逐段取主区交集，给最后一步预留刹车空间，
-- 交集很窄时仍保留中点；是否入区由角色实际接地位置确认。
function M.entry(graph, world, options)
    local a, best, best_distance = options.band
    for index, points in pairs(routes(graph, world.character, options)) do
        local zone = a.zones and a.zones[index]
        if a.zones and not zone then goto continue end
        local lo = zone and zone.left or a.x_min
        local hi = zone and zone.right or (a.x_max_inclusive and a.x_max or a.x_max - 1)
        local center = (lo + (zone and hi or a.x_max)) / 2
        local platform = graph.platforms[index]
        local segments = platform.segments
        for i = 1, #segments, 4 do
            local l, r, y, y2 = segments[i], segments[i+1], segments[i+2], segments[i+3]
            local left = math.max(l, platform.left, lo)
            local right = math.min(r, platform.right, hi)
            if left <= right and (l < r or y == y2) then
                local margin = math.min(16, (right - left) / 2)
                for _, landing in ipairs(points) do
                    local x = math.max(left + margin, math.min(landing.x, right - margin))
                    local eta = landing.eta + math.abs(landing.x - x) / (options.speed or 100)
                    local d = math.abs(x - center)
                    if not best or eta < best.eta or eta == best.eta
                        and (d < best_distance or d == best_distance and index < best.platform) then
                        local height = l == r and y or y + (y2 - y) * (x - l) / (r - l)
                        if band.inside(a, x, height) then
                            best, best_distance = {platform = index, x = x, y = height, eta = eta}, d
                        end
                    end
                end
            end
        end
        ::continue::
    end
    return best
end

-- 普通入口只为刹车留余量。刚从战斗区被推到同台外侧时，按实际位移向内多走一小段。
-- 仅调整同一落脚台的终点，不改变分区、借道路径或攻击权限。
function M.reentry(graph, world, options, point, origin, horizon)
    if graph.shortcuts and #graph.shortcuts > 0 then return end
    local a, c = options.band, world.character
    local zone = a.zones and a.zones[point.platform]
    local platform = graph.platforms[point.platform]
    local lo = math.max(platform.left, zone and zone.left or a.x_min)
    local hi = math.min(platform.right, zone and zone.right or (a.x_max_inclusive and a.x_max or a.x_max - 1))
    if c.x >= lo and c.x <= hi or origin < lo or origin > hi then return end
    local sign = c.x < lo and 1 or -1
    local edge = sign == 1 and lo or hi
    -- 原入口的 16px 刹车余量覆盖执行器 12px 到达容差；不能刚走满位移就提前刹停。
    local depth = math.min(math.abs(c.x - origin) + 16, (hi - lo) / 2, options.speed * horizon)
    local x = edge + sign * depth
    if (x - point.x) * sign <= 0 then return end
    local segments = platform.segments
    for i = 1, #segments, 4 do
        local left, right, y1, y2 = segments[i], segments[i+1], segments[i+2], segments[i+3]
        if left <= x and x <= right and left < right then
            local y = y1 + (x - left) * (y2 - y1) / (right - left)
            local target = {platform = point.platform, x = x, y = y, retreat = sign, selection_basis = "reentry_clearance"}
            if M.clear_entry(graph, world, options.heat, target) and band.inside(a, x, y) then return target end
            return
        end
    end
end

function M.clear_entry(graph, world, heat, target)
    local risk = rotation.at(heat, graph, target)
    if risk and risk.unsafe then return false end
    local from, x = world.character.x, target.x
    local left, right = math.min(from, x) - 12, math.max(from, x) + 12
    local seg = graph.platforms[target.platform].segments
    local covered, top, bottom = left, math.huge, -math.huge
    for i = 1, #seg, 4 do
        if seg[i] <= right and seg[i+1] >= left then
            if seg[i] > covered then return false end
            covered = math.max(covered, seg[i+1])
            top, bottom = math.min(top, seg[i+2], seg[i+3]), math.max(bottom, seg[i+2], seg[i+3])
        end
    end
    if covered < right then return false end
    top = top - graph.model.stand_height
    for i = 1, #graph.walls, 3 do
        local walls = graph.walls
        if left <= walls[i] and walls[i] <= right and walls[i+1] <= bottom and walls[i+2] >= top then return false end
    end
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            local r = mob.attack_rect
            if not r or r.right >= left and r.left <= right and r.top <= bottom and r.bottom >= top then return false end
        end
    end
    return true
end

function M.scout(graph, world, spawns, visited, options)
    local arrivals, candidates = nil, {}
    for i, spawn in ipairs(spawns) do
        local index, match = terrain.platform_at(graph, spawn.x, spawn.y, graph.model.stand_height, true)
        local known = graph.foothold_platform[spawn.foothold]
        if known and index and known ~= index then
            index = nil
            for _, point in ipairs(match.candidates) do
                if point.index == known then index, match = known, point; break end
            end
        end
        if index and not visited[index] and band.inside(options.band, spawn.x, match.height) then
            arrivals = arrivals or routes(graph, world.character, options)
            local point = {platform = index, x = spawn.x, y = match.height}
            local evidence = rotation.at(options.heat, graph, point)
            if evidence and evidence.unsafe then goto continue end
            for _, landing in ipairs(arrivals[index] or {}) do
                local eta = landing.eta + math.abs(landing.x - spawn.x) / (options.speed or 100)
                if not point.eta or eta < point.eta then point.eta = eta end
            end
            if point.eta and visits.factor(options.history, index, point.eta, 1) then
                point.rate, point.rising = evidence and evidence.rate, evidence and evidence.rising
                point.spawn = i
                candidates[#candidates + 1] = point
            end
        end
        ::continue::
    end
    table.sort(candidates, function(a, b)
        if a.eta ~= b.eta then return a.eta < b.eta end
        if a.platform ~= b.platform then return a.platform < b.platform end
        return a.spawn < b.spawn
    end)
    return rotation.best(candidates)
end

return M
