-- 短期投入仅解释当前一份战场观察，不是预约、任务、命中或接战确认。
local skills = require("lib.combat.skills")
local effects = require("lib.combat.hunt_effects")
local protocol = require("lib.agent.protocol")
local filter = require("lib.combat.mob_filter")
local range = require("lib.hunt_range")
local opportunity = require("lib.hunt.opportunity")
local M = {}

-- Link 已检查请求与目标归属；落盘之后仍要检查当前活动、地图内平台和能力界限。
function M.decode(text, source, limit)
    if not text or source.activity ~= "hunt" then return end
    local request, goal, version, phase, platform, left, right, eta, damage, heal =
        text:match("^([%w_:%-]+),([%w_:%-]+),(%d+),(%a+),(%d+),(%-?%d+),(%-?%d+),(%d+),(%d+),([01])$")
    if not request or #request > 128 or #goal > 128 then return end
    version, platform, left, right = tonumber(version), tonumber(platform), tonumber(left), tonumber(right)
    eta, damage, heal = tonumber(eta), tonumber(damage), tonumber(heal)
    if
        version < 1
        or version > 2147483647
        or platform < 1
        or platform > limit
        or left < -32768
        or right > 32767
        or right < left
        or right - left > 400
        or damage > 15
        or damage + heal == 0
        or not (
            phase == "travel" and eta > 0 and eta <= 60000
            or phase == "arrived" and eta == 0 and platform == source.platform
        )
    then
        return
    end
    return {
        request_id = request,
        goal_id = goal,
        version = version,
        phase = phase,
        platform = platform,
        left = left,
        right = right,
        eta_ms = eta,
        damage = damage,
        heal = heal,
    }
end

-- 只用本端去重、能可靠归层的存活怪。空间相交不等于同怪，不能拿另一端的对象号配对。
local function local_mobs(world, seen)
    local layers, used = {}, {}
    for _, mob in ipairs(world.mobs) do
        local key = seen[mob.object_id]
        if
            key
            and not used[mob.object_id]
            and mob.active
            and mob.can_fly == false
            and mob.x
            and mob.y
            and (not mob.hp_percent or mob.hp_percent > 0)
        then
            local layer = tonumber(key:match("^(%d+):"))
            if layer and layer > 0 then
                local list = layers[layer] or {}
                layers[layer], used[mob.object_id] = list, true
                list[#list + 1] = mob
            end
        end
    end
    for _, list in pairs(layers) do
        table.sort(list, function(a, b) return a.x < b.x end)
    end
    return layers
end

-- 一次实际可选攻击的几何覆盖上限；备用技能和左右方向取最大而非相加。
local function damage_at(ctx, order, request, world, mobs, stance, query)
    local loadout = skills.loadout(world.character, world.inventory_info, request)
    local types, invalid = filter.parse(request.mob_ids)
    if invalid then return 0 end
    local skipped = {}
    for id in (order.skip_ids or ""):gmatch("%d+") do
        skipped[tonumber(id)] = true
    end
    local targets = {}
    for _, mob in ipairs(mobs) do
        if mob.x >= order.region_left and mob.x <= order.region_right
            and mob.y >= order.region_top and mob.y <= order.region_bottom
            and not skipped[mob.object_id] and (not types or types[mob.template_id]) then
            targets[#targets + 1] = mob
        end
    end
    local maximum = 0
    for _, shot in pairs(loadout or {}) do
        if not order.target_scope and shot.effects[1].geometry.melee_guard then shot.free_aim = true end
        for _, side in ipairs({ "left", "right" }) do
            local n = 0
            for _, mob in ipairs(targets) do
                -- 正常转场由 fields.scan/refresh 确认仍有可达接战点。怪可走出旧落点的射程，
                -- 仍在原窗口且路线有效时保留一次单目标投入，不按整群数量承诺命中。
                if order.phase == "travel" and order.count and order.count > 0 then
                    maximum = math.max(maximum, 1)
                end
                local status, why = range.evaluate(shot, stance, mob, side, query, world)
                -- 在途只报落点几何上限，不能在当前位置代查目标位置的弹道。
                if
                    status == "inside"
                    or order.phase == "travel"
                        and (why == "terrain_clearance_unknown" or why == "projectile_stance_unknown")
                then
                    n = n + 1
                    if n >= math.min(15, shot.mob_count) then break end
                end
            end
            maximum = math.max(maximum, n)
        end
    end
    -- 在途不能拿当前队友位置预测落地名额；不把窗口之外的附带命中扩成跨区投入。
    if order.phase == "fight" and order.target_scope ~= "edge" and maximum < #targets then
        local attack = ctx.state.field_attack
        if ctx.game.character.action_idle then
            maximum = math.max(maximum, effects.capacity(ctx, ctx.state.agent_manager.condition, request, targets))
        elseif ctx.game.character.action_idle == false and attack and attack.mixed_at
            and ctx.tick.time >= attack.mixed_at and ctx.tick.time - attack.mixed_at < protocol.STATE_TTL_MS / 1000 then
            -- 此次攻击已提交，忙碌不等于没有投入。只数本端同模板且仍在本区的候选，不预测下一发。
            local recent, count = {}, 0
            for id, template in attack.mixed_targets:gmatch("(%d+):(%d+)") do
                recent[tonumber(id)] = tonumber(template)
            end
            for _, mob in ipairs(targets) do
                if recent[mob.object_id] == mob.template_id then count = count + 1 end
            end
            maximum = math.max(maximum, count)
        end
    end
    return maximum
end

-- 只报告能覆盖整段目标平台的治疗能力。攻击目标可能离施法点很远。
local function heal_covers(cap, stance, order, platform, eta)
    if not cap or cap.mp_discount_ms and cap.mp_discount_ms <= eta then return false end
    local box = cap.action.effects[1].geometry
    if order.region_left <= stance.x + box.min_x or order.region_right >= stance.x + box.max_x then return false end
    local segments, found = platform.segments, false
    for i = 1, #segments, 4 do
        if segments[i] <= order.region_right and segments[i + 1] >= order.region_left then
            if
                math.min(segments[i + 2], segments[i + 3]) - 12 <= stance.y + box.min_y
                or math.max(segments[i + 2], segments[i + 3]) + 12 >= stance.y + box.max_y
            then
                return false
            end
            found = true
        end
    end
    return found
end

local function local_intent(ctx, world, sample, own, layers)
    local state, c = ctx.state, world.character
    local order, manager = state.field_order, state.agent_manager
    if
        not order
        or not manager
        or not sample.eligible
        or state.support_activity ~= "hunt"
        or not own.complete
        or not order.platform
        or order.platform < 1
        or not order.region_left
        or order.request_id ~= sample.request_id
        or order.goal_id ~= sample.goal_id
        or order.map_id ~= world.map_id
        or order.scene_generation ~= world.scene_generation
    then
        return
    end
    local request = manager.active_request
    if not request or request.request_id ~= order.request_id or not c.skills_complete then return end
    local native = ctx.game.character
    if native.buffs_status ~= "ok" then return end
    for _, buff in ipairs(native.buffs) do
        if buff.stat == "SEAL" or buff.stat == "STUN" or buff.stat == "MONSTER_RIDING" then return end
    end
    local travel = order.phase == "travel"
    if travel then
        if not order.eta_ms or order.eta_ms > 60000 or not order.x or not order.y then return end
    elseif order.phase ~= "fight" or own.platform ~= order.platform then
        return
    end
    local stance = travel and { x = order.x, y = order.y, magic_origin_is_caster = c.magic_origin_is_caster } or c
    local damage =
        damage_at(ctx, order, request, world, layers[order.platform] or {}, stance, not travel and ctx.game.attack_terrain)
    local cap = opportunity.outgoing(ctx, manager.condition, request)
    local eta = travel and order.eta_ms or 0
    local heal = heal_covers(cap, stance, order, state.field_graph.platforms[order.platform], eta) and 1 or 0
    if damage + heal == 0 then return end
    return {
        request_id = order.request_id,
        goal_id = order.goal_id,
        version = order.version,
        phase = travel and "travel" or "arrived",
        platform = order.platform,
        left = math.ceil(order.region_left),
        right = math.floor(order.region_right),
        eta_ms = eta,
        damage = damage,
        heal = heal,
    }
end

-- 按右界排序，优先给较早结束的区间匹配最左侧未覆盖目标。每只至多匹配一次。
local function match(window, mobs, spans)
    table.sort(spans, function(a, b) return a.right < b.right end)
    local used, covered, count = {}, 0, 0
    for _, mob in ipairs(mobs) do
        if mob.x >= window.left and mob.x <= window.right then
            count = count + 1
            for _, plan in ipairs(spans) do
                if mob.x >= plan.left and mob.x <= plan.right and (used[plan] or 0) < plan.damage then
                    used[plan] = (used[plan] or 0) + 1
                    covered = covered + 1
                    break
                end
            end
        end
    end
    return covered, count
end

-- 仅给出同屏覆盖的乐观上限，不能证明怪物将死，更不能据此把同伴赶走。
function M.assess(window, sources, self_id, mobs, injured, wall, horizon)
    local pending, arrived, healing, spans = 0, 0, {}, {}
    local own
    for id, source in pairs(sources) do
        local plan = source.intent
        if
            plan
            and plan.platform == window.platform
            and plan.left <= window.right
            and plan.right >= window.left
            and source.expires_ms > wall
        then
            -- 对比同一预计接战时刻，而非把远处同时赶来的两人都当成零投入。ETA 不证明已落地。
            local age = id == self_id and 0 or math.max(0, wall - source.observed_ms)
            if plan.eta_ms - age <= horizon + 2500 then
                if id == self_id then
                    own = plan
                else
                    if plan.phase == "arrived" then
                        arrived = arrived + 1
                    else
                        pending = pending + 1
                    end
                    if plan.damage > 0 then spans[#spans + 1] = plan end
                    if plan.heal > 0 then healing[#healing + 1] = plan end
                end
            end
        end
    end
    local covered, count = match(window, mobs, spans)
    local added, need, open = 0, 0, false
    if own and own.damage > 0 and count > covered then
        spans[#spans + 1] = own
        added = match(window, mobs, spans) - covered
    end
    for _, x in ipairs(injured) do
        if x >= window.left and x <= window.right then
            need = need + 1
            local available = false
            for _, plan in ipairs(healing) do
                if x >= plan.left and x <= plan.right then
                    available = true
                    break
                end
            end
            if not available then open = true end
        end
    end
    return {
        arrived = arrived,
        travel = pending,
        targets = count,
        covered = covered,
        remaining = count - covered,
        own_damage = own and own.damage or 0,
        additional_damage = added,
        injured = need,
        other_heal = #healing,
        damage_open = count > covered,
        heal_open = open,
    }
end

function M.project(ctx, world, sample, own, report, battle, seen)
    local layers = local_mobs(world, seen)
    local self_id = tostring(sample.character_id)
    local local_plan = local_intent(ctx, world, sample, own, layers)
    battle.sources[self_id].intent = local_plan
    if not own.complete or not battle.sources[self_id].located then return local_plan end
    local injured = {}
    for id, source in pairs(battle.sources) do
        local member = id == self_id and world.character or report.peers and report.peers[id]
        if
            member
            and member.hp
            and member.max_hp
            and member.hp > 0
            and member.hp < member.max_hp
            and source.platform > 0
        then
            local list = injured[source.platform] or {}
            injured[source.platform] = list
            list[#list + 1] = member.x
        end
    end
    for id, source in pairs(battle.sources) do
        local plan = source.intent
        if plan then
            local age = id == self_id and 0 or math.max(0, battle.checked_ms - source.observed_ms)
            source.demand = M.assess(
                plan,
                battle.sources,
                self_id,
                layers[plan.platform] or {},
                injured[plan.platform] or {},
                battle.checked_ms,
                math.max(0, plan.eta_ms - age)
            )
        end
    end
    return local_plan
end

return M
