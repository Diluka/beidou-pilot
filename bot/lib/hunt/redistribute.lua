-- 比较本次能补上的工作量，仍由原 Hunt 发出唯一一份指令。没有共享事实就走原选场。
local fields = require("lib.hunt.fields")
local view = require("lib.hunt.field_view")
local commitment = require("lib.hunt.commitment")
local opportunity = require("lib.hunt.opportunity")
local trip = require("lib.movement.round_trip")
local terrain = require("lib.terrain")
local protocol = require("lib.agent.protocol")
local M = {}
local TRAVEL_PRICE_MS = 2000

-- 只记刚离开的区域用来解释重选，既不保存旧路线，也不将它加入候选。
local function overlaps(a, b) return a.platform == b.platform and a.left <= b.right and b.left <= a.right end

function M.scene(goal, env, world)
    local s = goal.runtime
    if
        not env.controller
        or not world.monsters_complete
        or #world.mobs > 64
        or not world.character.on_ground
        or world.character.on_rope
        or not env.character
    then
        return
    end
    local facts = view.read(goal, env, world)
    if not facts then
        -- 半秒重扫可能落在两份有效报告之间。空档不使用旧战场，也不抹掉待确认的候选；
        -- 明确撤回或当前报告未通过核验时仍清空。改道必须由 compare 用新序号重新报价。
        if s.shift_probe and env.read(view.TOPIC) then s.shift_probe = nil end
        return
    end
    facts.offers = opportunity.read(goal, env, world)
    return facts
end

-- 用实际可见目标而非各自的窗口中心比较远近。已在接战的优先留下；同一组重叠者
-- 只让当前距离最远的一人先比较转场，其他人等局面变化再评估，不分配任何长期职责。
local function relief(field, facts, c, eta, mobs)
    local function distance(actor, plan)
        local best = math.huge
        for _, mob in ipairs(mobs) do
            if plan.left <= mob.x and mob.x <= plan.right then
                best = math.min(best, math.abs(actor.x - mob.x) + math.abs(actor.y - mob.y))
            end
        end
        return best
    end
    local nearest, owner = math.huge, nil
    local mine = distance(c, field)
    for id, p in pairs(facts.peers) do
        local plan = p.intent
        if
            plan
            and plan.damage > 0
            and overlaps(field, plan)
            and plan.eta_ms - (facts.wall - p.observed_ms) <= eta + 2500
        then
            local d = distance(p, plan)
            if d < math.huge then
                if eta == 0 and plan.phase == "travel" then return end
                if (eta == 0) == (plan.phase == "arrived") and (d > mine or d == mine and tonumber(id) > c.id) then
                    return
                end
                if d < nearest or d == nearest and tonumber(id) < owner then
                    nearest, owner = d, tonumber(id)
                end
            end
        end
    end
    return owner
end

local function value(s, env, world, field, facts, density)
    local platform = terrain.platform_at(s.graph, field.x, field.y, s.graph.model.stand_height)
    if not platform then return end
    local route, reason = trip.estimate(s.graph, env.character, platform, field.x, s.blocked)
    local quoted = route and route.total_ms
    if not quoted and not density then return end
    local out = math.max(route and route.out_ms or 0, math.ceil(field.eta * 1000))
    local mobs, used, airborne = {}, {}, 0
    for _, m in ipairs(world.mobs) do
        if field.ids[m.object_id] and not used[m.object_id] then
            -- 空中和未知层不因同层报告被错误扣减。
            if m.can_fly == false then
                mobs[#mobs + 1] = m
            elseif density then
                airborne = airborne + 1
            else
                return
            end
            used[m.object_id] = true
        end
    end
    table.sort(mobs, function(a, b) return a.x < b.x end)
    local demand = commitment.assess(field, facts.peers, tostring(world.character.id), mobs, {}, facts.wall, out)
    demand.remaining = demand.remaining + airborne
    if not quoted then return nil, reason, demand end
    -- 几何覆盖不意味着即将清完。赶得上的持续接战与增益机会合计至多一次，不修改覆盖统计。
    local focus = field.assist_seconds and field.assist_seconds * 1000 > out
    local support = focus and 1 or 0
    for _, peer in ipairs(facts.offers or {}) do
        for _, offer in ipairs(peer.offers) do
            if
                offer.remaining_ms > out
                and field.x > offer.min_x + 12
                and field.x < offer.max_x - 12
                and field.y > offer.min_y
                and field.y < offer.max_y
            then
                support = 1
            end
        end
    end
    -- 沿用选场每个目标两秒的比较尺度。支援机会至多计一次；明确折返成本替代固定换层罚分。
    return {
        field = field,
        mobs = mobs,
        out = out,
        back = route.back_ms,
        covered = demand.covered,
        remaining = demand.remaining,
        focus = focus,
        support = support,
        score = 2000 * (demand.remaining * (field.factor or 1) + support) - out - route.back_ms,
    }
end

local function log(goal, env, base, other, reason, mode)
    local s = goal.runtime
    local record = {
        request_id = goal.spec.request_id,
        version = s.version,
        reason = reason,
        platform = base.field.platform,
        left = base.field.left,
        remaining = base.remaining,
        covered = base.covered,
        support = base.support,
        out_ms = base.out,
        back_ms = base.back,
    }
    if other then
        record.to, record.to_left = other.field.platform, other.field.left
        record.new_remaining, record.new_covered, record.new_support = other.remaining, other.covered, other.support
        record.new_out_ms, record.new_back_ms, record.gain_ms = other.out, other.back, other.score - base.score
    end
    env.event("hunt.contribution", record, { level = "normal", ttl_ms = protocol.RESULT_TTL_MS })
    record.at, record.goal_id, record.mode = env.real_now, goal.id, mode
    s.verdict = record
end

-- 每个挑战者都与原场从同一落脚点重新算去程和回程，不惩罚已经走过的路。
-- 缺少共享事实时只使用本地工作量；归层或运动参数不足时保留原选场，不把未知当零成本。
function M.redirect(goal, env, world, current, candidate, facts, confirmed)
    local s = goal.runtime
    local local_view = facts or { peers = {}, wall = 0 }
    local other, reason, partial = value(s, env, world, candidate, local_view, true)
    if reason == "no_return_path" or reason == "no_path" then return false end
    if other and other.remaining == 0 and other.support == 0 then return false end
    local base = facts and facts.travel or value(s, env, world, current, local_view, true)
    if not other or not base then
        -- 报价缺样不能抹掉另一端已经覆盖的目标。仅从新区原分扣除重复工作，不借此鼓励离开。
        local demand = other or partial
        return not demand or demand.covered == 0
            or demand.remaining > 0 and candidate.score - 2 * demand.covered * (candidate.factor or 1) >= current.score + 4
    end
    local worth = other.score > base.score + TRAVEL_PRICE_MS
    log(goal, env, base, other, worth and (confirmed and "redistribute" or "confirm_backlog") or "keep_cost", "travel")
    return worth
end

-- 首选时只在原本就要换场的窗口改变比较；中途改向还要两份独立证据并付中断成本。
function M.compare(goal, env, world, baseline, candidates, facts, mode)
    local s = goal.runtime
    local base = value(s, env, world, baseline, facts)
    local probe = s.shift_probe
    s.shift_probe = nil
    if not base then return end
    if facts.quotes then facts.quotes[baseline] = base end
    if mode == "travel" then
        facts.travel = base
        if base.covered > 0 then facts.compared = true end
    end
    local owner = relief(baseline, facts, world.character, base.out, base.mobs)
    local moving = mode ~= "select"
    if base.focus or moving and (base.covered == 0 or not owner or base.support > 0) then
        log(goal, env, base, nil, base.support > 0 and "support_here" or "keep_work", mode)
        return
    end
    local best, checked = nil, 0
    for _, field in ipairs(candidates) do
        if not fields.same(baseline, field) and not (baseline.rate and field.rate and field.rate < baseline.rate) then
            local other = value(s, env, world, field, facts)
            if facts.quotes then facts.quotes[field] = other end
            if other and other.remaining + other.support > 0 and (not best or other.score > best.score) then
                best = other
            end
            checked = checked + 1
            if checked == 4 then break end
        end
    end
    local price = mode == "fight" and 4000 or moving and TRAVEL_PRICE_MS or 0
    if not best or best.score <= base.score + price or not moving and base.covered == 0 and best.support == 0
        or not moving and baseline.eta == 0 and best.focus and best.field.eta > 0 then
        log(goal, env, base, best, "keep_cost", mode)
        return
    end
    if moving then
        local witness = facts.peers[tostring(owner)]
        if not witness then return end
        if
            not probe
            or probe.owner ~= owner
            or probe.session ~= witness.session_id
            or probe.version ~= s.version
            or env.real_now - probe.at >= 2.5
            or not fields.same(probe.field, best.field)
        then
            s.shift_probe = {
                owner = owner,
                session = witness.session_id,
                sequence = witness.sequence,
                at = env.real_now,
                field = best.field,
                version = s.version,
            }
            log(goal, env, base, best, "confirm_backlog", mode)
            return
        end
        if witness.sequence <= probe.sequence or env.real_now - probe.at < 0.5 then
            s.shift_probe = probe
            return
        end
    end
    log(goal, env, base, best, "redistribute", mode)
    return best.field
end

function M.remember(s, env, origin, selected)
    local from = s.departure
    local returning = from and env.real_now < from.until_time and overlaps(from, selected)
    if origin and origin.left and not overlaps(origin, selected) then
        s.departure = { platform = origin.platform, left = origin.left, right = origin.right, until_time = env.real_now
            + 30 }
    end
    s.shift_probe = nil
    s.redirect_at = env.now + 2
    selected.selection_basis = returning and "return_demand" or "marginal_gain"
    return selected.selection_basis
end

return M
