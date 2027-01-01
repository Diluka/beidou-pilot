-- Hunt 只负责在当前地图指挥。整场只申请一次 move 和 skill，两个执行体
-- 读取同一条指令；清空、到达、暂时受阻均是阶段反馈，不是任务终态。
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local orders = require("lib.agent.hunt_order")
local terrain = require("lib.terrain")
local movement_graph = require("lib.movement.graph")
local skills = require("lib.combat.skills")
local hunt_effects = require("lib.combat.hunt_effects")
local mob_filter = require("lib.combat.mob_filter")
local explore = require("lib.combat.explore")
local focus = require("lib.combat.focus")
local fields = require("lib.hunt.fields")
local visits = require("lib.hunt.visits")
local band = require("lib.hunt.band")
local advice = require("lib.hunt.advice")
local rotation = require("lib.hunt.rotation")
local position = require("lib.hunt.position")
local turret = require("lib.hunt.turret")
local redistribute = require("lib.hunt.redistribute")
local opportunity = require("lib.hunt.opportunity")
local M = {}

local SCAN_INTERVAL, REDIRECT_COOLDOWN, ENTRY_TIMEOUT = 0.5, 2, 30
local REDIRECT_GAIN = 4
local REENTRY_WINDOW = 2 * SCAN_INTERVAL
local SKIP_SECONDS, SCOUT_DELAY, REST_SECONDS = 8, 2, 5
-- 指令和事件各限 1024 字节；15 个历史对象加本次受阻对象，含分隔符至多 176 字节。
local STALLED_LIMIT = 15

function M.start(goal)
    local spec = goal.spec
    local types, reason = mob_filter.parse(spec.mob_ids)
    if reason then error(reason) end
    local common = {
        hunt = true, directive_topic = orders.TOPIC, request_id = spec.request_id,
        map_id = spec.map_id, scene_generation = spec.scene_generation,
        hp_floor = spec.hp_floor, skill_id = spec.skill_id, area_skill_id = spec.area_skill_id,
        avoid_damage = spec.avoid_damage, mob_ids = spec.mob_ids,
    }
    goal.runtime = {version = 0, skipped = {}, excluded = {}, visited = {}, types = types}
    return {
        {executor = "movement", slots = {"move"}, params = common},
        {executor = "combat", slots = {"skill"}, params = common},
    }
end

function M.on_result(_, _, result)
    -- 任一执行体真正退出都不能让另一个独自运行。
    return {status = "failed", reason = result.reason or result.status}
end

local function feedback(env, order, role)
    local fact = env.read(protocol.state_topic(role))
    local value = fact and fact.value
    if value and value.goal_id == order.goal_id and value.request_id == order.request_id
        and value.task_id == order[role .. "_id"] and value.hunt_version == order.version then
        return value
    end
end

local function skip_ids(skipped)
    local ids = {}
    for id in pairs(skipped) do ids[#ids + 1] = string.format("%d", id) end
    if #ids > 0 then return table.concat(ids, ",") end
end

local function issue(goal, env, phase, reason, field)
    local s, spec = goal.runtime, goal.spec
    s.version = s.version + 1
    s.shift_probe = nil
    local order = {
        goal_id = goal.id, request_id = spec.request_id, movement_id = goal.tasks[1], combat_id = goal.tasks[2],
        map_id = spec.map_id, scene_generation = spec.scene_generation, version = s.version,
        phase = phase, reason = reason,
    }
    if s.lease then
        order.scope_seq, order.coord_entry = s.lease.scope_seq, s.entry_at and true
        if s.band and s.band.phase == "active" then order.target_scope = field and field.target_scope or "primary" end
    end
    if field then
        if phase == "travel" and field.eta then s.arrival = env.now + field.eta else s.arrival = nil end
        order.platform, order.count = field.platform, field.count
        order.turret, order.weapon = field.turret, field.weapon
        order.selection_basis = field.selection_basis
        order.x, order.y, order.leave_rope = field.x, field.y, field.leave_rope
        if phase ~= "scout" then
            order.mode, order.local_area = "area_continuous", field.local_area
            order.region_left, order.region_right = field.left, field.right
            order.region_top, order.region_bottom = field.top, field.bottom
            order.skip_ids = skip_ids(s.skipped)
        end
    end
    visits.order(s, env, phase, reason, field)
    s.fallen = nil
    if phase == "fight" and field ~= s.field then s.fighting_from = nil end
    s.order, s.field, s.next_scan = order, field, env.now + SCAN_INTERVAL
    s.challenger, s.empty, s.deferred = nil, false, false
    if phase == "fight" or phase == "travel" then s.visited, s.scout_at = {}, nil end
    env.event("hunt.decision", order, {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
end

local function nearby_field(c, platform, a)
    return fields.window({local_area = true, platform = platform,
        left = c.x - 200, right = c.x + 200, top = c.y - 120, bottom = c.y + 120}, a)
end

local function nearby(goal, env, c, platform)
    issue(goal, env, "fight", "nearby", nearby_field(c, platform, goal.runtime.band))
end

local function preferences(s, env)
    for i = #s.excluded, 1, -1 do
        if s.excluded[i].expiry <= env.now then table.remove(s.excluded, i) end
    end
    local motion = env.movement() or {}
    return {speed = motion.max_speed and motion.max_speed > 0 and motion.max_speed or nil,
        max_jump_height = motion.max_jump_height and motion.max_jump_height > 0 and motion.max_jump_height or nil,
        skip_ids = s.skipped, exclude = s.excluded, blocked = s.blocked, types = s.types, band = s.band,
        direction = s.direction, history = s.history, focus = s.focus}
end

-- 和往返报价一样按毫秒比较，避免恰好相差一拍时被浮点尾差判成超限。
local function over_interval(a, b)
    return math.floor(math.abs(a - b) * 1000 + 0.5) > SCAN_INTERVAL * 1000
end

-- 按怪群窗口的中心和所属平台匹配建议，不拿角色的射击站位代替目标群的位置。
-- 沿用本轮完整扫描与至多四处团队报价；不为诊断另算路线，也不让建议触发扫描。
local function prefer(s, best, candidates, facts, baseline)
    if not best and s.advisory_empty then return end
    s.advisory_empty = not best
    local lease, matches, matched = s.lease, {}, false
    for _, field in ipairs(candidates or {}) do
        local x = (field.left + field.right) / 2
        local zone = lease.zones and lease.zones[field.platform]
        if zone and x >= zone.left and x <= zone.right or not lease.zones and band.inside(lease, x) then
            matches[#matches + 1] = field
            if field == best then matched = true end
        end
    end
    local advised = matched and best or rotation.best(matches)
    local reason
    if not best then reason = "no_field"
    elseif matched then reason = "aligned"
    elseif not advised then reason = "no_candidate"
    elseif best.eta == 0 then reason = "engage_here"
    elseif best.assist_seconds then reason = "team_evidence"
    -- 相对探索前的原首选限一次重扫间隔，避免探索和建议叠加两份绕路余量。
    elseif advised.eta == 0 or over_interval(advised.eta, baseline.eta)
        or over_interval(advised.score, baseline.score) or advised.count < best.count
        or best.rate and (not advised.rate or advised.rate < best.rate) or fields.same(best, advised) then
        reason = "local_better"
    elseif facts then
        local base, other = facts.quotes[baseline], facts.quotes[advised]
        if not base or not other or other.remaining + other.support == 0
            or other.remaining < base.remaining or other.support < base.support
            or other.out + other.back > base.out + base.back + SCAN_INTERVAL * 1000
            or best.selection_basis == "marginal_gain" or best.selection_basis == "return_demand" then
            reason = "team_evidence"
        end
    end
    local record = {
        kind = lease.zones and "platform" or "fixed",
        reason = reason or "tie_break", matched = matched, available = advised ~= nil,
        chosen = not best and "none" or reason and "local" or "advised",
    }
    local function describe(prefix, field)
        if not field then return end
        record[prefix .. "_platform"] = field.platform
        record[prefix .. "_x"] = (field.left + field.right) / 2
        record[prefix .. "_count"] = field.count
        record[prefix .. "_eta_ms"] = math.ceil(field.eta * 1000)
    end
    describe("local", best)
    describe("advised", advised)
    s.advisory_record = record
    if reason then return best end
    -- 团队比较的 keep_cost 描述的是原首选，不能把它挂到实际改选的另一群上。
    s.verdict = nil
    advised.selection_basis = best.selection_basis
    return advised
end

-- 只在自然换场时错开同档去向。重叠窗口不重复抽签，已选好的收益、支援和折返依据优先。
local function spread(s, world, best, candidates, facts)
    if best.eta == 0 or best.selection_basis or best.shared or best.assist_seconds then return best end
    local base = facts and facts.quotes[best]
    if facts and (not base or base.support > 0) then return best end
    local choices = {best}
    for _, field in ipairs(candidates) do
        if field ~= best and field.eta > 0 and field.count == best.count and field.rate == best.rate
            and not over_interval(field.eta, best.eta) and not over_interval(field.score, best.score)
            and (not s.direction or (field.x - world.character.x) * (best.x - world.character.x) >= 0) then
            local quote = facts and facts.quotes[field]
            if base and (not quote or quote.remaining + quote.support < base.remaining
                or quote.remaining + quote.support == 0
                or quote.score < base.score - SCAN_INTERVAL * 1000) then goto continue end
            if field.assist_seconds and (not quote or quote.focus) then
                s.verdict = nil
                return field
            end
            for _, other in ipairs(choices) do
                if fields.same(field, other) then goto continue end
            end
            choices[#choices + 1] = field
        end
        ::continue::
    end
    if #choices == 1 then return best end
    -- 支援看全场；只有同台同一起步窗口的人需要错开去向，远处队友不占本地位次。
    local view = s.focus
    local origin = nearby_field(world.character, s.history.here)
    local members = {view.actor}
    for id, peer in pairs(view.peers) do
        if peer.x >= origin.left and peer.x <= origin.right and peer.y >= origin.top and peer.y <= origin.bottom
            and terrain.platform_at(s.graph, peer.x, peer.y, s.graph.model.stand_height) == origin.platform then
            members[#members + 1] = id
        end
    end
    if #members == 1 then return best end
    table.sort(choices, function(a, b)
        if a.platform ~= b.platform then return a.platform < b.platform end
        if a.left ~= b.left then return a.left < b.left end
        return a.top < b.top
    end)
    local index = explore.index(#choices, view.actor, members, view.seed, s.round)
    s.round = (s.round or 0) + 1
    if choices[index] ~= best then s.verdict = nil end
    return choices[index]
end

local function select_field(goal, env, world, shot, options, reason)
    local s = goal.runtime
    local advisory = s.lease and s.lease.advisory
    options.heat = options.heat or rotation.read(goal, env)
    if not advisory then options.peer = advice.current(goal, env) end
    options.best_only, options.target_scope = true, "primary"
    local facts = not shot.projection_only and redistribute.scene(goal, env, world)
    local party = not shot.projection_only and s.focus ~= nil
    options.compare_team = advisory or party or facts and true
    local best = fields.scan(s.graph, world, shot, options)[1]
    if best and facts then
        if advisory or party then facts.quotes = {} end
        local alternative = redistribute.compare(goal, env, world, best, options.candidates, facts, "select")
        if alternative then
            reason = redistribute.remember(s, env, s.field, alternative)
            best = alternative
        elseif s.departure and env.real_now < s.departure.until_time and best.platform == s.departure.platform
            and best.left <= s.departure.right and best.right >= s.departure.left then
            best.selection_basis, s.departure = "return_demand", nil
        end
    end
    local baseline = best
    if best and party then best = spread(s, world, best, options.candidates, facts) end
    if advisory then
        best = prefer(s, best, options.candidates, facts, baseline)
    elseif not best and s.band and s.band.assist_px and s.band.assist_px > 0 then
        options.target_scope = "edge"
        best = fields.scan(s.graph, world, shot, options)[1]
    end
    if best then
        issue(goal, env, best.eta == 0 and "fight" or "travel", reason or "field_selected", best)
        return true
    end
end

local function select_next(goal, env, world, shot, here, options, reason)
    local s = goal.runtime
    visits.finish(s, env)
    if select_field(goal, env, world, shot, options, reason) then return end
    -- 客户端列表为空不等于全图清空。静态出生点只做一圈探路，不计入密度。
    s.visited[here] = true
    s.scout_at = s.scout_at or env.now + SCOUT_DELAY
    if env.now >= s.scout_at then
        local next_point = fields.scout(s.graph, world, s.spawns, s.visited, options)
        if next_point then
            s.visited[next_point.platform] = true
            issue(goal, env, "scout", "scouting", next_point)
            return
        end
        s.visited, s.scout_at = {}, env.now + REST_SECONDS
    end
    local waiting = s.types and "no_matching_monsters" or "no_monsters"
    for _, mob in ipairs(world.mobs) do
        if (not s.types or s.types[mob.template_id]) and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and (band.target(s.band, mob, "primary") or band.target(s.band, mob, "edge")) then
            waiting = "no_reachable_field"
            break
        end
    end
    if not s.order or s.order.phase ~= "wait" or s.order.reason ~= waiting then issue(goal, env, "wait", waiting) end
end

local function challengers(current, candidates, destination)
    -- 小群可能靠路程胜出，但被同伴覆盖时不应挡住原本可选的群。最多复核两处往返。
    local smaller, regular
    for _, other in ipairs(candidates) do
        if other.score - current.score >= REDIRECT_GAIN and not fields.same(current, other)
            and not (destination and destination.rate and other.rate and other.rate < destination.rate) then
            if other.count < current.count then
                if not smaller or other.score > smaller.score then smaller = other end
            elseif not regular or other.score > regular.score then
                regular = other
            end
        end
    end
    if smaller and (not regular or smaller.score > regular.score) then return smaller, regular end
    return regular, smaller
end

local function reassess(goal, env, world, shot, here, move, fight, options)
    local s = goal.runtime
    local current, reason = fields.refresh(s.graph, world, shot, s.field, options)
    if not current then
        s.arrival = nil
        s.challenger = nil
        if reason == "empty" and not s.empty then s.empty = true; return end
        if not move.can_redirect then return end
        if reason ~= "empty" then
            s.field.expiry = env.now + SKIP_SECONDS
            table.insert(s.excluded, s.field)
        end
        return select_next(goal, env, world, shot, here, options, reason == "empty" and "field_empty" or "route_blocked")
    end
    s.empty = false
    s.arrival = current.eta > 0 and env.now + current.eta or nil
    options.heat = rotation.read(goal, env)
    local destination = rotation.at(options.heat, s.graph, s.field)
    local adjusted = rotation.at(options.heat, s.graph, current)
    current.score = fields.score(current, s.graph, world.character, here, options.direction, s.history)
    if not current.score or destination and destination.unsafe or adjusted and adjusted.unsafe then
        s.challenger = nil
        if move.can_redirect then return select_next(goal, env, world, shot, here, options, "exposure_risk") end
        return
    end
    -- ETA 为零可能只是预计几何重叠；提前交接必须由战斗核实弹道。
    if move.can_redirect and (fight.can_engage or move.phase == "arrived") then
        return issue(goal, env, "fight", "field_selected", current)
    end
    local facts = move.can_redirect and current.target_scope ~= "edge" and not shot.projection_only
        and redistribute.scene(goal, env, world)
    options.target_scope = current.target_scope
    -- 有可比实收依据的转场不因途中一波怪折返；清空、受阻或站位风险仍会重新选场。
    local better, fallback
    local anchored = s.field.selection_basis == "exp_yield" and destination and destination.rate
    if facts or not anchored then
        -- 每个目标最多贡献两秒。只剪掉零路程也不够改道的窗口；团队另算剩余工作量。
        if not facts then options.min_count = math.max(1, math.ceil((current.score + REDIRECT_GAIN) / 2)) end
        local candidates = fields.scan(s.graph, world, shot, options)
        if facts and env.now >= (s.redirect_at or 0) then
            current.rate = adjusted and adjusted.rate
            local shift = redistribute.compare(goal, env, world, current, candidates, facts, "travel")
            if shift then
                local why = redistribute.remember(s, env, current, shift)
                return issue(goal, env, shift.eta == 0 and "fight" or "travel", why, shift)
            end
        end
        if not anchored and not (facts and facts.compared) then
            better, fallback = challengers(current, candidates, destination)
        end
    end
    while move.can_redirect and better do
        local confirmed = s.challenger and fields.same(s.challenger, better) and env.now >= (s.redirect_at or 0)
        if redistribute.redirect(goal, env, world, current, better, facts, confirmed) then
            if not confirmed then break end
            s.redirect_at = env.now + REDIRECT_COOLDOWN
            return issue(goal, env, better.eta == 0 and "fight" or "travel", "better_field", better)
        end
        better, fallback = fallback, nil
    end
    -- 同一群可能有多个近似等价的跨层落点。原落点仍能接战，或尚未到达
    -- 最后一段平台时，不因怪物来回走动而重启长途路线。换区不受此限制。
    if not better and move.can_redirect and current.eta > 0 and env.now >= (s.adjust_at or 0)
        and (math.abs(current.x - s.field.x) >= 48 or math.abs(current.y - s.field.y) >= 24)
        and (here == terrain.platform_at(s.graph, s.field.x, s.field.y, 12)
            or here == terrain.platform_at(s.graph, current.x, current.y, 12))
        and not fields.covers(s.graph, world, shot, s.field, current) then
        s.adjust_at = env.now + REDIRECT_COOLDOWN
        return issue(goal, env, "travel", "field_moved", current)
    end
    s.challenger = better
end

-- 在原来的接战/等待窗口比较短步行。行进期间只校验原停点，不随队友坐标连续重定向。
local function local_position(goal, env, world, shot, here, move, fight, blocked)
    local s,c = goal.runtime,world.character
    local field = s.field
    local travelling = field and field.joint
    if not move.can_redirect and not blocked then return travelling end
    if travelling then
        local options = preferences(s,env)
        options.heat = rotation.read(goal,env)
        if not blocked and move.phase ~= "arrived" and fight.phase ~= "waiting_observation" and env.now < field.until_time
            and position.valid(s.graph,world,here,options,opportunity.read(goal,env,world),field,shot) then return true end
        s.joint_at = env.now + REDIRECT_COOLDOWN
        issue(goal, env, "fight", move.phase == "arrived" and "position_reached" or "position_recheck",
            nearby_field(c, here, s.band))
        return true
    end
    if blocked or (s.order.phase ~= "fight" and s.order.phase ~= "wait") or s.order.target_scope == "edge"
        or fight.phase == "jump_throw" or fight.phase == "waiting_observation" or shot.projection_only
        or goal.spec.skill_id or goal.spec.area_skill_id or env.now < (s.joint_at or 0) then return end
    s.joint_at = env.now + SCAN_INTERVAL
    local peers = opportunity.read(goal,env,world)
    if not peers then return end
    local options = preferences(s,env)
    options.heat = rotation.read(goal,env)
    local best,audit = position.compare(s.graph,world,shot,here,options,peers,env.now)
    if not audit then return end
    if fight.phase == "engaged" and (audit.stay == 0 or best and best.damage < audit.stay) then
        best,audit.reason = nil,"continue_engaged"
    end
    audit.request_id,audit.version = goal.spec.request_id,s.version
    env.event("hunt.position",audit,{level="normal",ttl_ms=protocol.RESULT_TTL_MS})
    if not best then return end
    local target = nearby_field(best,here,s.band)
    target.x,target.y,target.hp,target.joint = best.x,best.y,c.hp,true
    target.peer,target.kind,target.skill = best.peer,best.kind,best.skill
    target.eta = best.prediction.cost.travel_ms / 1000
    target.until_time = env.now + target.eta + SCAN_INTERVAL
    issue(goal,env,"travel",best.peer and "support_position" or "attack_position",target)
    return true
end

-- 只保留本窗口实际尝试过的存活对象，包括能原地打到的邻台目标。
local function attempted(world, field, previous, target_id)
    local ids, count = {}, 0
    for _, mob in ipairs(world.mobs) do
        local id = tonumber(mob.object_id)
        if id and id > 0 and (previous[id] or id == target_id) and not ids[id]
            and mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0)
            and mob.x and mob.x >= field.left and mob.x <= field.right
            and mob.y and mob.y >= field.top and mob.y <= field.bottom then
            ids[id], count = true, count + 1
            if count == STALLED_LIMIT then break end
        end
    end
    return ids
end

local function decide(goal, env, world, shot, here, move, fight)
    local s = goal.runtime
    local phase = s.order and s.order.phase
    if phase == "paused" and s.resume then
        local saved = s.resume
        if saved.field and saved.field.joint then
            s.resume = nil
            return nearby(goal,env,world.character,here)
        end
        if saved.phase == "travel" and #fields.members(s.graph, world, saved.field, s.skipped, s.types) == 0 then
            if not s.empty then s.empty = true; s.next_scan = env.now + SCAN_INTERVAL; return end
            if env.now < s.next_scan then return end
            s.resume = nil
            return select_next(goal, env, world, shot, here, preferences(s, env), "field_empty")
        end
        s.resume = nil
        return issue(goal, env, saved.phase, saved.reason, saved.field)
    end
    if not phase or phase == "paused" then return nearby(goal, env, world.character, here) end
    if not move or not fight then return end
    local field = s.field
    local round = phase == "fight" and field.stalled
    if round then
        local c = world.character
        -- 只看命中、实际耗蓝或站位进展，不把续按、换目标和接战时的击退算成进展。
        if fight.hits ~= round.hits
            or fight.phase == "positioning" and math.abs(c.x - round.x) + math.abs(c.y - round.y) >= 24
            or fight.phase == "engaged" and c.mp and round.mp and c.mp < round.mp then
            field.stalled = nil
        else
            round.ids = attempted(world, field, round.ids, fight.target_id)
            if not next(round.ids) then field.stalled = nil end
        end
    end
    local blocked = move.phase == "blocked" or fight.phase == "blocked"
    if s.fallen and move.can_redirect then
        s.fallen, s.direction = nil, nil
        if fight.phase ~= "engaged" then
            return select_next(goal, env, world, shot, here, preferences(s, env), "landed")
        end
    end
    if local_position(goal,env,world,shot,here,move,fight,blocked) then return end
    if phase == "fight" and move.can_redirect and not blocked then
        -- 允许在邻台原地打。落到新平台后若已不能接战，不再为旧窗口横穿整层找站位。
        if s.fighting_from and s.fighting_from ~= here and here ~= s.field.platform
            and fight.phase == "positioning" and s.order.target_scope ~= "edge" then
            s.direction = nil
            s.fighting_from = here
            return select_next(goal, env, world, shot, here, preferences(s, env), "landed")
        end
        if not s.fighting_from or fight.phase == "engaged" or here == s.field.platform then s.fighting_from = here end
        if fight.phase == "engaged" and fight.direction then s.direction = fight.direction == "left" and -1 or 1 end
    end
    -- 补位只借用主区空闲时间。即使正在接战也要复查，不比较密度差或等待改道冷却。
    if s.order.target_scope == "edge" and move.can_redirect then
        if #fields.members(s.graph, world, s.field, s.skipped, s.types) == 0 then
            return select_next(goal, env, world, shot, here, preferences(s, env), "field_empty")
        end
        if not blocked and not fight.can_engage and env.now < s.next_scan then return end
        local options = preferences(s, env)
        options.best_only = true
        options.heat = rotation.read(goal, env)
        local primary = fields.scan(s.graph, world, shot, options)[1]
        if primary then
            return issue(goal, env, primary.eta == 0 and "fight" or "travel", "primary_available", primary)
        end
        if phase == "fight" and not blocked and fight.phase ~= "area_empty" then s.next_scan = env.now + SCAN_INTERVAL end
    end
    if phase == "fight" and not blocked and fight.phase ~= "area_empty" then
        s.empty = false
        if move.can_redirect and s.order.target_scope ~= "edge" and fight.phase == "engaged"
            and env.now >= (s.redirect_at or 0) and env.now >= s.next_scan and not shot.projection_only then
            s.next_scan = env.now + SCAN_INTERVAL
            local facts = redistribute.scene(goal, env, world)
            if facts then
                local options = preferences(s, env)
                options.heat = rotation.read(goal, env)
                local current = fields.refresh(s.graph, world, shot, s.field, options)
                if current and current.eta == 0 then
                    local evidence = rotation.at(options.heat, s.graph, current)
                    current.rate = evidence and evidence.rate
                    current.factor = visits.factor(s.history, here, 0, current.count) or 0
                    local candidates = fields.scan(s.graph, world, shot, options)
                    local shift = redistribute.compare(goal, env, world, current, candidates, facts, "fight")
                    if shift then
                        local why = redistribute.remember(s, env, current, shift)
                        return issue(goal, env, shift.eta == 0 and "fight" or "travel", why, shift)
                    end
                end
            end
        end
        return
    end
    if not move.can_redirect and not blocked and phase ~= "travel" then return end
    -- 关键动作中只记录候选。安全落地后立刻从真实位置重算，决不照搬空中路线。
    local landed = s.deferred and move.can_redirect
    if not blocked and not landed and not fight.can_engage and env.now < s.next_scan then return end
    s.deferred = not move.can_redirect
    s.next_scan = env.now + SCAN_INTERVAL
    local options = preferences(s, env)
    if phase == "fight" then
        if blocked then
            local id = fight.phase == "blocked" and fight.target_id or move.target_id
            if id and id > 0 and not s.skipped[id] then
                s.skipped[id] = env.now + SKIP_SECONDS
                if fight.phase == "blocked" and fight.reason == "attack_stalled" then
                    -- 首次停滞只跳过当前目标；再次停滞才一起让出本轮试过的对象。
                    if field.stalled then
                        for tried in pairs(field.stalled.ids) do s.skipped[tried] = s.skipped[id] end
                    else
                        local c = world.character
                        field.stalled = {ids = {[id] = true}, hits = fight.hits, x = c.x, y = c.y, mp = c.mp}
                    end
                end
                return issue(goal, env, "fight", "attack_stalled", s.field)
            end
        elseif not s.empty then
            s.empty = true
            return
        end
    elseif phase == "travel" then
        if not blocked then return reassess(goal, env, world, shot, here, move, fight, options) end
        if move.phase == "blocked" then visits.finish(s, env, false, true) end
        s.field.expiry = env.now + SKIP_SECONDS
        table.insert(s.excluded, s.field)
    elseif phase == "scout" and not blocked then
        if move.phase == "arrived" then return select_next(goal, env, world, shot, here, options) end
        options.heat = rotation.read(goal, env)
        local destination = rotation.at(options.heat, s.graph, s.field)
        if destination and destination.unsafe then
            return select_next(goal, env, world, shot, here, options, "exposure_risk")
        end
        -- 探路途中发现真实候选就接战或改去那一群；没有则保持当前探路目的地。
        select_field(goal, env, world, shot, options)
        return
    end
    return select_next(goal, env, world, shot, here, options, blocked and "route_blocked" or nil)
end

local function pause(goal, env, reason)
    local s, order = goal.runtime, goal.runtime.order
    if reason ~= "movement_priority" then s.displaced, s.foot = nil, nil end
    if order and order.reason == "band_unreachable" then return end
    s.turret = nil
    if not s.band and order and not order.turret and order.phase ~= "paused" then
        s.resume = {phase = order.phase, reason = order.reason, field = s.field}
    end
    if not order or order.phase ~= "paused" or order.reason ~= reason or not order.coord_entry and s.entry_at then
        issue(goal, env, "paused", reason)
    end
end

local function direct(goal, env)
    if not config.enabled(env.bot_root, "hunt") then return "hunt_disabled" end
    local spec, s = goal.spec, goal.runtime
    local world = env.observe()
    local c = world.character
    local a = band.current(env, spec)
    if a and a.goal_id ~= goal.id then a = nil end
    local changed = (a and a.scope_seq) ~= (s.order and s.order.scope_seq)
    local stale = (goal.recheck_at or goal.rescan) and (s.resume or s.order and s.order.phase ~= "paused")
    if goal.interrupted then
        -- 处理器可能停在任意一次写入之间。保留版本上界和原请求约束，丢弃半成品及旧路线。
        local same = a and s.lease and a.scope_seq == s.lease.scope_seq
        s = {version = s.version, types = s.types, skipped = {}, excluded = {}, visited = {},
            advisory_empty = same and s.advisory_empty,
            scope_at = same and s.scope_at or (a and (env.real_now or env.now)), entry_at = same and s.entry_at or nil}
        goal.runtime, goal.interrupted, goal.recheck_at = s, nil, env.real_now or env.now
    elseif changed or stale then
        -- 换区或停帧后不恢复旧战场、路线和暂停快照。连续慢拍只带走经双确认的避让证据。
        local skip, tried = {}, nil
        if goal.rescan and not goal.recheck_at and not changed then
            skip = s.skipped
            local fact = env.read("agent.hunt.ray_wait")
            local failure = fact and env.workers and fact.session_id == env.workers.combat and fact.value
            if failure and failure.task_id == goal.tasks[2] and failure.goal_id == goal.id
                and failure.hunt_version == s.version and s.order and s.order.phase == "fight"
                and world.monsters_complete and world.mobs then
                tried = attempted(world, s.field, s.slow_tried or {}, failure.target_id)
                if failure.stalled then
                    for id in pairs(tried) do skip[id] = env.now + SKIP_SECONDS end
                end
            end
        end
        -- 同一分区的入区期限仍按原始时钟计算，停帧不能延长它。
        s = {version = s.version, types = s.types, graph = s.graph, spawns = s.spawns,
            scope_at = changed and (env.real_now or env.now) or s.scope_at,
            entry_at = not changed and s.entry_at or nil,
            advisory_empty = not changed and s.advisory_empty,
            blocked_edges = s.blocked_edges, blocked = s.blocked,
            skipped = skip, slow_tried = tried, excluded = {}, visited = {}, scout_at = not changed and s.scout_at or nil,
            slow_empty = not changed and goal.rescan and s.slow_empty}
        goal.runtime = s
    end
    s.lease = a
    a = band.constraint(a)
    s.band = a
    -- 选场和战斗本拍共用同一份有效名单。到期随指令续租发布，不换版重置路线、待命中和改道确认。
    local expired = false
    for id, expiry in pairs(s.skipped) do
        if expiry <= env.now then s.skipped[id], expired = nil, true end
    end
    if expired and s.order and s.order.skip_ids then s.order.skip_ids = skip_ids(s.skipped) end
    if not world.ready or not c or not world.map_id or not world.scene_generation then
        return pause(goal, env, "world_unavailable")
    end
    if world.map_id ~= spec.map_id or world.scene_generation ~= spec.scene_generation then return "map_changed" end
    if c.id ~= spec.character_id then return "character_changed" end
    if not c.hp or not c.max_hp or c.max_hp <= 0 or not c.x or not c.y then return pause(goal, env, "world_unavailable") end
    if c.hp <= 0 then return "character_dead" end
    if c.hp <= spec.hp_floor * c.max_hp then return "hp_floor" end
    local move = s.order and feedback(env, s.order, "movement")
    local fight = s.order and feedback(env, s.order, "combat")
    local routing
    if a then
        -- coord_hold 允许收尾已承诺的跨台动作；停帧后不能再依靠旧路线收尾。
        if a.phase == "hold" then return pause(goal, env, goal.recheck_at and "executor_recheck" or "coord_hold") end
        if a.platforms and not a.zones then return pause(goal, env, "band_unreachable") end
        if s.order and s.order.reason == "band_unreachable" then return end
        local now = env.real_now or env.now
        -- 已有区内目的地的有效路线允许借道；击退离开战场或等待点则重新定位。
        routing = s.order and (s.order.phase == "travel" or s.order.phase == "scout")
            and not s.field.joint and not s.order.leave_rope and (not move or move.phase ~= "blocked" and move.phase ~= "arrived")
        if not routing and (not band.standing(a, c) or not s.order and not c.on_ground) then
            if not s.entry_at and s.order and s.order.phase == "fight" and not c.on_rope then s.displaced = s.foot end
            s.entry_at = s.entry_at or now
        end
        if s.entry_at and now - s.entry_at >= ENTRY_TIMEOUT then return pause(goal, env, "band_unreachable") end
    end
    if goal.recheck_at then return pause(goal, env, "executor_recheck") end
    focus.observe(env.context, s)
    if world.monsters_complete ~= true or not world.mobs then return pause(goal, env, "monsters_incomplete") end
    local loadout, reason = skills.loadout(c, world.inventory_info, spec)
    if not loadout then
        loadout, reason = hunt_effects.fallback(s, world, spec, env.character, hunt_effects.path(env), reason)
    end
    if not loadout then
        -- 读不到不等于卸下或换装。上次核实的编号只用于识别同一武器缺样，绝不据此出手。
        if reason == "weapon_unknown" or reason == "skill_range_unverified" then
            local inv = world.inventory_info
            if not inv or inv.status ~= "ok" or not inv.checksums_valid or not inv.equipped then
                return pause(goal, env, reason)
            end
            if not c.attack_profile and goal.verified_weapon then
                for _, item in ipairs(inv.equipped) do
                    if item.slot == -11 and item.item_id == goal.verified_weapon then
                        -- 离地后原版可能不再发布站姿框。只保留正在执行的这一跳，不以旧框重选攻击。
                        if c.on_ground == false and not c.on_rope and fight and fight.phase == "jump_throw"
                            and fight.jump_id and move and move.jump_id == fight.jump_id then return end
                        return pause(goal, env, reason)
                    end
                end
            end
        end
        if skills.stop_reason(env.bot_root, reason) then return reason end
        return pause(goal, env, reason)
    end
    -- 选场优先从单攻能打到的位置接战，只有另一项能覆盖时再换范围。
    local shot = loadout.single or loadout.area
    goal.verified_weapon = shot.weapon_id
    if loadout.single then shot.alternate = loadout.area end
    if not s.graph then
        local scene = env.scene()
        local data = scene and scene.terrain
        if not data or data.status ~= "available" then return pause(goal, env, "terrain_unavailable") end
        s.graph = movement_graph.build(data, world.map_id)
        if not s.graph then return pause(goal, env, "terrain_unavailable") end
        s.spawns = {}
        for _, spawn in ipairs(data.monster_spawns or {}) do
            if not s.types or s.types[spawn.template_id] then s.spawns[#s.spawns + 1] = spawn end
        end
    end
    if move and move.blocked_edges ~= s.blocked_edges then
        s.blocked_edges, s.blocked = move.blocked_edges, {}
        for edge in (s.blocked_edges or ""):gmatch("[^,]+") do s.blocked[edge] = true end
    end
    local here = c.on_ground and terrain.platform_at(s.graph, c.x, c.y, s.graph.model.stand_height)
    visits.observe(s, env, world, here, move, fight, shot, spec.hp_floor)
    if not c.on_ground then
        -- 绳上没有落点或长时间未接地时，没有可用的地面起点供再次选路。
        if move and move.phase == "blocked" then
            if s.entry_at then return pause(goal, env, "band_unreachable") end
            return move.reason or "route_blocked"
        end
        if s.entry_at and s.order and not s.order.coord_entry then return pause(goal, env, "movement_priority") end
        if s.order and s.order.phase == "travel" and not s.field.joint and not s.order.turret
            and move and fight and env.now >= s.next_scan then
            -- 暂以最近脚下平台估算优先级，落地前不提交转向。
            move.can_redirect = false
            s.deferred, s.next_scan = true, env.now + SCAN_INTERVAL
            reassess(goal, env, world, shot, nil, move, fight, preferences(s, env))
        end
        -- 战斗在等接地，移动在等站位；已承诺的跳跃、绳路或待核落点的门不会回报此状态。
        local dangling = c.on_rope and s.order and s.order.phase == "fight"
            and move and move.phase == "holding" and move.reason == "awaiting_position"
            and fight and fight.phase == "waiting_position" and fight.reason == "movement_priority"
        if not s.order or s.order.phase == "paused" or s.order.phase == "wait" or dangling then
            if c.on_rope then
                s.resume = nil
                issue(goal, env, "scout", s.entry_at and "coord_entry" or "scouting",
                    {x = c.x, y = c.y, leave_rope = true})
            else
                pause(goal, env, "movement_priority")
            end
        end
        return
    end
    if not here then return pause(goal, env, "terrain_unavailable") end
    if a and a.zones and (s.checked_from ~= here or s.checked_edges ~= s.blocked_edges) then
        if not fields.reachable(s.graph, c, preferences(s, env)) then return pause(goal, env, "band_unreachable") end
        s.checked_from, s.checked_edges = here, s.blocked_edges
    end
    if s.entry_at then
        if band.standing(a, c) then
            local point = s.field
            if routing and point.retreat and here == point.platform and (point.x - c.x) * point.retreat > 0 then
                local now = env.real_now or env.now
                s.inside_at = s.inside_at or now
                if now - s.inside_at < REENTRY_WINDOW and fields.clear_entry(s.graph, world,
                    rotation.read(goal, env), point) then return end
            end
            s.entry_at, s.displaced, s.inside_at = nil, nil, nil
            s.foot = {platform = here, x = c.x}
            return nearby(goal, env, c, here)
        end
        if routing and (not s.field.retreat or here == s.field.platform and
            fields.clear_entry(s.graph, world, rotation.read(goal, env), s.field)) then return end
        local options = preferences(s, env)
        local point = fields.entry(s.graph, world, options)
        if not point then return pause(goal, env, "band_unreachable") end
        if s.displaced and s.displaced.platform == here and point.platform == here and options.speed
            and (env.real_now or env.now) - s.entry_at < REENTRY_WINDOW then
            options.heat = rotation.read(goal, env)
            point = fields.reentry(s.graph, world, options, point, s.displaced.x, REENTRY_WINDOW) or point
        end
        s.displaced = nil
        return issue(goal, env, "scout", "coord_entry", point)
    end
    if a then s.foot = band.standing(a, c) and {platform = here, x = c.x} or nil end
    if goal.rescan then
        -- 两侧都处理过上一轮，但旧反馈已经过期。只有当拍场景可以决定站位、选怪和转场。
        -- 不能退回反复等待过期的 area_empty；保留先清附近和空区二次确认。
        local local_area = nearby_field(c, here, a)
        if #fields.members(s.graph, world, local_area, s.skipped, s.types) > 0 then
            s.slow_empty, s.advisory_empty = nil, nil
            return issue(goal, env, "fight", "nearby", local_area)
        end
        if not s.slow_empty then
            issue(goal, env, "fight", "nearby", local_area)
            s.slow_empty = true
            return
        end
        select_next(goal, env, world, shot, here, preferences(s, env))
        return
    end
    s.slow_empty = nil
    -- 驻守仍然使用本轮任务对。硬分区、慢拍重扫及起跳收尾不交给炮位策略。
    if not a and shot.effects[1].geometry.melee_guard and not shot.alternate
        and (not s.lease and not s.focus or s.order and (s.order.phase == "fight" or s.order.reason == "turret_adjust")) then
        local phase, reason, field = turret.step(s, env, world, shot, here, move, fight, preferences(s, env), SCAN_INTERVAL)
        if phase == "keep" then return end
        if phase then
            s.resume, s.fallen = nil, nil
            return issue(goal, env, phase, reason, field)
        end
    else
        s.turret = nil
    end
    if s.order and s.order.turret then return nearby(goal, env, c, here) end
    decide(goal, env, world, shot, here, move, fight)
end

function M.update(goal, env)
    local reason = direct(goal, env)
    if reason then return {status = "failed", reason = reason} end
    local s = goal.runtime
    s.order.eta_ms = s.order.phase == "travel" and s.arrival and s.arrival > env.now
        and math.ceil((s.arrival - env.now) * 1000) or nil
    local ok, why = env.publish(orders.TOPIC, s.order, protocol.STATE_TTL_MS)
    if ok == false then return {status = "failed", reason = why or "directive_unavailable"} end
    if s.advisory_record then
        local record = s.advisory_record
        s.advisory_record = nil
        record.version = s.order.version
        env.event("hunt.advisory", record, {level = "normal", ttl_ms = protocol.RESULT_TTL_MS})
    end
    -- 主控已有采样心跳时才附送短期诊断；不预占正式指令的位置，也不另读配置。
    if s.verdict then
        local record = s.verdict
        s.verdict = nil
        local scene = env.read("agent.hunt.scene")
        if scene and scene.session_id == env.controller and scene.value.request_id == record.request_id then
            record.scope_seq = s.order.scope_seq
            env.publish("agent.hunt.verdict", record, 1500)
        end
    end
end

return M
