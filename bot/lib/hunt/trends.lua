-- 交战轨迹只保留连续观察段；与主控热力共用场景身份和格网，不共用采样频率。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local geometry = require("lib.hunt.geometry")
local mailbox = require("lib.io")
local M = {}

local SAMPLE, BIN, KEEP = 50, 250, 8
local RADIUS = 600

function M.reset(state)
    state.trend_window = nil
end

-- 只有主控当前轮次可以落盘。指标关闭、尚未收到主控首拍时仍可就地排序，
-- 使用原生单调时间；切入/切出主控时重新开始，两个时间原点不能拼接。
local function identity(state, env, world, nav)
    local actor, now = world.character, env.real_now
    local version = geometry.version(nav)
    local fact = env.read("agent.hunt.scene")
    local scene = fact and fact.value
    if scene and version and env.controller and fact.scope == "scene" and fact.session_id == env.controller
        and scene.character_id == actor.id and scene.request_id == state.params.request_id
        and scene.map_id == world.map_id and scene.generation == world.scene_generation
        and scene.terrain_version == version and scene.start and scene.observed_at
        and scene.start <= scene.observed_at and scene.observed_at <= now and now - scene.observed_at < 2.5 then
        return scene.run_id, scene.start, version
    end
    return nil, 0, version
end

-- 只在交接图时读广播游标，按本端收到的时间归桶。只知道场景，不用角色站位
-- 代替远端玩家站位；缺少本人出手记录时不拿执行体意图/准入冒充。
local function remote(w, source, ms)
    local scene = w.scene
    local events, seq = cells.remote(source, scene.map_id, scene.generation, w.remote_seq)
    local since = w.remote_ms
    w.remote_seq, w.remote_ms = seq, ms
    if not events then return end
    for _, event in ipairs(events) do
        if event.age_ms < 0 or ms - event.age_ms < since or event.character_id == scene.character_id then return end
    end
    for _, row in ipairs(w.graph.encounter) do
        local duration = math.min(ms, row.at_ms + BIN) - math.max(since, row.at_ms)
        if duration > 0 then
            row.remote_observed_ms = (row.remote_observed_ms or 0) + duration
            row.remote_attacks = row.remote_attacks or 0
        end
        for _, event in ipairs(events) do
            local received = ms - event.age_ms
            if received >= row.at_ms and received < row.at_ms + BIN then
                row.remote_attacks = (row.remote_attacks or 0) + 1
            end
        end
    end
end

-- 每桶位置、相对坐标、欧氏距离和怪数分别取样本算术均值。格号仅在桶内
-- 所有样本确属同一格时提供，避免把跨格或离地轨迹硬放在均值所在平台。
local function point(series, at, ms, x, y, cell)
    local p = series[#series]
    if not p or p.at_ms ~= at then
        if #series == KEEP then table.remove(series, 1) end
        p = {at_ms = at, samples = 0, first_ms = ms, cell_id = cell}
        series[#series + 1] = p
    end
    if p.cell_id ~= cell then p.cell_id = nil end
    local n = p.samples
    p.x, p.y = ((p.x or 0) * n + x) / (n + 1), ((p.y or 0) * n + y) / (n + 1)
    p.mean_ms = ((p.mean_ms or 0) * n + ms) / (n + 1)
    p.samples, p.last_ms = n + 1, ms
    return p
end

local function cell_id(window, nav, entity, tolerance)
    if not window.grid or not tolerance then return end
    local platform = cells.platform_at(nav, entity.x, entity.y, tolerance)
    local cell = cells.at(window.grid, platform, entity.x)
    return cell and cell.id
end

local function nearby(world)
    local actor, count = world.character, 0
    for _, mob in ipairs(world.mobs) do
        if mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            if not mob.active or not mob.x or not mob.y then return end
            if (mob.x - actor.x)^2 + (mob.y - actor.y)^2 <= RADIUS^2 then count = count + 1 end
        end
    end
    return count
end

-- 增量归入看到变化的拍，分母是对应的相邻有效观测间隔，不给首拍、
-- 升级或经验回退补零。HP 上升不等于药耗；总经验差不推断击杀和共享。
local function encounter(w, env, world, nav, at, ms)
    local c = world.character
    local cell = cell_id(w, nav, c, c.on_ground and not c.on_rope and nav.model.stand_height)
    local bins = w.graph.encounter
    local row = bins[#bins]
    local elapsed = w.last and ms - w.last or 0
    if not row or row.at_ms ~= at then
        if #bins == KEEP then table.remove(bins, 1) end
        row = {at_ms = at, samples = 0, first_ms = ms, from_ms = ms - elapsed, observed_ms = 0, actor_cell_id = cell}
        bins[#bins + 1] = row
    end
    -- 首笔差量可能横跨桶边界；上拍站位不同也不能给整桶标一个站位格。
    if row.actor_cell_id ~= cell or w.last and w.cell ~= cell then row.actor_cell_id = nil end
    w.cell = cell
    local n, count = row.samples, nearby(world)
    row.actor_x, row.actor_y = ((row.actor_x or 0) * n + c.x) / (n + 1), ((row.actor_y or 0) * n + c.y) / (n + 1)
    if count and (n == 0 or row.nearby_count) then
        row.nearby_count = ((row.nearby_count or 0) * n + count) / (n + 1)
    else
        row.nearby_count = nil
    end
    row.samples, row.last_ms, row.observed_ms = n + 1, ms, row.observed_ms + elapsed
    if c.hp and w.hp then
        row.hp_observed_ms = (row.hp_observed_ms or 0) + elapsed
        row.hp_down_observed = (row.hp_down_observed or 0) + math.max(0, w.hp - c.hp)
        row.hp_up_observed = (row.hp_up_observed or 0) + math.max(0, c.hp - w.hp)
    end
    local exp = env.character.experience
    if exp and w.exp and c.level and c.level == w.level and exp >= w.exp then
        row.exp_observed_ms = (row.exp_observed_ms or 0) + elapsed
        row.exp_received = (row.exp_received or 0) + exp - w.exp
    end
    w.hp, w.level, w.exp = c.hp, c.level, exp
end

-- 只对两段各有多个样本的连续桶判方向；比较均值对应的实际时间，
-- 变化未超过整数坐标的舍入误差时按基本停留处理，不推断仇恨或伤害。
local function direction(target)
    local points = target.points
    local a, b = points[#points - 1], points[#points]
    target.direction, target.closing_speed = "unknown", nil
    if not a or a.samples < 2 or b.samples < 2 then return end
    local delta = a.distance - b.distance
    target.closing_speed = delta * 1000 / (b.mean_ms - a.mean_ms)
    target.direction = delta > 2 and "approaching" or delta < -2 and "receding" or "stationary"
end

-- 返回值供当拍直接消费（在用窗口，勿跨拍缓存）。nil,true 表示图仍有效、
-- 本拍不必重排；nil,false 要求撤销旧排序。过大的场景不截断候选冒充全量。
function M.sample(state, env, world, mobs, nav)
    local c = world.character
    if not world.ready or not c or not c.id or not c.x or not c.y or c.hp and c.hp <= 0
        or not world.map_id or not world.scene_generation or world.monsters_complete ~= true
        or not world.mobs or #world.mobs > 512 or #mobs > 32 or env.context.tick.overrun then
        M.reset(state)
        return nil, false
    end
    local run, start, version = identity(state, env, world, nav)
    local ms = math.floor((env.real_now - start) * 1000 + 0.5)
    local w = state.trend_window
    local scope = state.assignment and state.assignment.scope_seq
    local context = cells.context(env.character, env.context.game.scene)
    local party = band.party(env.character)
    context.party_status, context.party_id = party.party_status, party.party_id
    context.party_generation = party.party_generation
    local prev = w and w.graph.player_context
    if not w or w.scene.run_id ~= run or w.start ~= start or w.scene.request_id ~= state.params.request_id
        or w.scene.character_id ~= c.id or w.scene.map_id ~= world.map_id
        or w.scene.generation ~= world.scene_generation
        or w.scene.terrain_version ~= version or w.task ~= state.task_id or w.scope ~= scope
        or prev.other_players ~= context.other_players or prev.party_relation ~= context.party_relation
        or prev.party_status ~= context.party_status or prev.party_id ~= context.party_id
        or prev.party_generation ~= context.party_generation or prev.exp_sharing ~= context.exp_sharing
        or ms < w.last or ms - w.last > 2 * SAMPLE then
        w = {
            scene = {run_id = run, request_id = state.params.request_id, character_id = c.id,
                map_id = world.map_id, generation = world.scene_generation, terrain_version = version,
                party_id = party.party_id, party_generation = party.party_generation, scope_seq = scope},
            start = start, task = state.task_id, scope = scope, grid = version and cells.grid(nav),
            graph = {sample_ms = SAMPLE, bin_ms = BIN, nearby_radius = RADIUS, encounter = {}, player_context = context,
                exp_basis = "character_exp_delta", exp_source = "unknown"},
            next_ms = ms, tracks = {},
        }
        state.trend_window = w
    end
    -- 即使不是取样拍，目标离场或换模板也必须马上切断。不能让同 ID 重现续上旧轨迹。
    local live = {}
    for _, mob in ipairs(mobs) do
        local id = mob.object_id
        if not id or id <= 0 or live[id] or not mob.x or not mob.y then
            M.reset(state)
            return nil, false
        end
        live[id] = mob
    end
    local changed = w.changed
    for id, track in pairs(w.tracks) do
        if not live[id] or live[id].template_id ~= track.template_id then
            w.tracks[id], changed = nil, true
        end
    end
    if ms < w.next_ms then
        w.changed = changed
        if not c.hp then w.hp = nil end
        if not env.character.experience then w.exp = nil end
        return nil, not changed and ms - w.graph.last_sample_ms <= 300
    end
    w.changed = nil
    -- 用截止时刻推进，30 Hz 执行体的 33/66 ms 交替不会漂成固定 66 ms，也不补帧。
    w.next_ms = w.next_ms + ((ms - w.next_ms) // SAMPLE + 1) * SAMPLE
    local at = ms - ms % BIN
    encounter(w, env, world, nav, at, ms)
    local graph, targets = w.graph, {}
    -- 首笔增量从上一桶末拍算起。采样有抖动时，即使仅八桶也可能略超两秒。
    if ms - graph.encounter[1].from_ms > BIN * KEEP then table.remove(graph.encounter, 1) end
    for i, mob in ipairs(mobs) do
        local id = mob.object_id
        local target = w.tracks[id]
        if not target then
            target = {object_id = id, template_id = mob.template_id, points = {}}
            w.tracks[id], changed = target, true
        end
        local cell = cell_id(w, nav, mob, not mob.can_fly and 12)
        local p = point(target.points, at, ms, mob.x, mob.y, cell)
        if target.points[1].at_ms < graph.encounter[1].at_ms then table.remove(target.points, 1) end
        local dx, dy, n = mob.x - c.x, mob.y - c.y, p.samples
        p.relative_dx = ((p.relative_dx or 0) * (n - 1) + dx) / n
        p.relative_dy = ((p.relative_dy or 0) * (n - 1) + dy) / n
        p.distance = ((p.distance or 0) * (n - 1) + math.sqrt(dx * dx + dy * dy)) / n
        targets[i] = target
    end
    w.last = ms
    w.scene.level = c.level
    -- 在桶的后半段交接，避免排序每次只拿到新桶的单点；首拍/对象变化立即交接。
    if not changed and graph.last_sample_ms and ms - graph.last_sample_ms <= 300
        and (ms - at < 150 or w.reported == at) then return nil, true end
    if ms - at >= 150 then w.reported = at end
    if not w.remote_ms or ms - w.remote_ms >= 150 then remote(w, env.context.game.remote_attacks, ms) end
    for _, target in ipairs(targets) do direction(target) end
    graph.from_ms, graph.to_ms, graph.last_sample_ms = graph.encounter[1].from_ms, ms, ms
    graph.max_hp, graph.targets = c.max_hp, mailbox.array(targets)
    return graph
end

function M.publish(state, env, graph, ranking)
    local w = state.trend_window
    if not w or w.graph ~= graph or not w.scene.run_id then return end
    if state.trend_written and env.real_now - state.trend_written < 0.5 then return end
    state.trend_written = env.real_now
    ranking.targets = mailbox.array(ranking.targets)
    local ok, err = cells.publish(env.bot_root .. "/hunt-trends.json", {
        schema = "beidou-hunt-maps/v1", ts_ms = os.time() * 1000,
        scene = w.scene, trends = graph, ranking = ranking,
    })
    if not ok and (not state.trend_error_at or env.real_now - state.trend_error_at >= 60) then
        state.trend_error_at = env.real_now
        env.event("hunt.trends_error", {reason = err})
    end
    return ok, err
end

return M
