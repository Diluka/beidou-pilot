-- 比较一个短步行窗口内的位置，不把预测当作出手指令。原执行体在落地后分别重选技能与受益人。
local choose = require("lib.agent.arbitration").choose
local directive = require("lib.combat.directive")
local mob_filter = require("lib.combat.mob_filter")
local band = require("lib.hunt.band")
local fields = require("lib.hunt.fields")
local rotation = require("lib.hunt.rotation")
local range = require("lib.hunt_range")
local terrain = require("lib.terrain")
local M = {}

-- 只比较当前脚下连续平地；不借支援越区、压怪、穿墙或在半空改向。
local function safe(graph, c, here, x, world, options)
    local lo, hi = math.min(x, c.x), math.max(x, c.x)
    local p = graph.platforms[here]
    if
        lo - 12 < p.left
        or hi + 12 > p.right
        or not band.inside(options.band, x - 12, c.y)
        or not band.inside(options.band, x + 12, c.y)
    then
        return false
    end
    local index, match = terrain.platform_at(graph, x, c.y, 12, true)
    if index ~= here or match.ambiguous then return false end
    local covered = lo
    for i = 1, #p.segments, 4 do
        local seg = p.segments
        if seg[i] <= hi and seg[i + 1] >= lo then
            if seg[i] > covered or seg[i + 2] ~= c.y or seg[i + 3] ~= c.y then return false end
            covered = math.max(covered, seg[i + 1])
        end
    end
    if covered < hi then return false end
    for i = 1, #graph.walls, 3 do
        local walls = graph.walls
        if
            lo - 12 <= walls[i]
            and walls[i] <= hi + 12
            and walls[i + 1] <= c.y
            and walls[i + 2] >= c.y - graph.model.stand_height
        then
            return false
        end
    end
    for _, mob in ipairs(world.mobs) do
        local r = mob.attack_rect
        if
            mob.active ~= false
            and (
                not r
                or r.left <= hi + 12
                    and r.right >= lo - 12
                    and r.top <= c.y
                    and r.bottom >= c.y - graph.model.stand_height
            )
        then
            return false
        end
    end
    local evidence = rotation.at(options.heat, graph, { x = x, y = c.y })
    return not (evidence and evidence.unsafe)
end

local function inside(o, x, y, margin)
    return x - margin > o.min_x and x + margin < o.max_x and y > o.min_y and y < o.max_y
end

function M.valid(graph, world, here, options, peers, field, shot)
    local c = world.character
    if field.platform ~= here or c.hp < field.hp then return false end
    local selected = M.compare(graph, world, shot, here, options, peers, world.now, field)
    return selected and selected.peer == field.peer and selected.kind == field.kind and selected.skill == field.skill
end

-- 与选场相同：自由狩猎允许替选，分区只接受本窗口候选和许可的挡路怪。
-- range 会记录可能的改投，不能把预测状态写回实际技能。
local function probe(attack, graph, options, members)
    local effect = attack.effects[1]
    if not effect or not effect.geometry.melee_guard then return attack end
    local projectile = { effects = attack.effects, free_aim = not options.band }
    if options.band then
        directive.interchangeable(projectile, members)
        mob_filter.projectiles(projectile, graph, options.types, nil, options.band)
    end
    return projectile, true
end

-- 每个点分别求可打到的对象，并保留人数上限；不同朝向、单攻和群攻不能相加。
local function attack_at(point, shot, members, world, graph, options)
    local targets = {}
    for _, mob in ipairs(members) do
        if math.abs(mob.x - point.x) <= 200 and math.abs(mob.y - point.y) <= 120 then targets[#targets + 1] = mob end
    end
    local best, selected = { kind = "damage", max_targets = 0, targets = {} }
    for _, attack in ipairs({ shot, shot.alternate }) do
        local candidate, physical = probe(attack, graph, options, targets)
        for _, side in ipairs({ "left", "right" }) do
            local hits = {}
            for _, mob in ipairs(targets) do
                local status, why = range.evaluate(candidate, point, mob, side, nil, world, world.mobs)
                -- 仅投射带与挥击检查均通过的物理投射可暂计上限，保留未核实的状态。
                if
                    status == "inside"
                    or physical and (why == "projectile_stance_unknown" or why == "terrain_clearance_unknown")
                then
                    hits[#hits + 1] = { object_id = mob.object_id, status = status, unknown = why }
                    if #hits >= (attack.mob_count or 1) then break end
                end
            end
            if #hits > best.max_targets then
                best = { kind = "damage", max_targets = #hits, targets = hits, uncertain = hits[1].unknown }
                selected = attack
            end
        end
    end
    return best, selected
end

local function candidates(graph, world, shot, here, options, peers, members, reach)
    local c = world.character
    local points, seen = { c.x }, { [c.x] = true }
    local function add(x)
        x = math.floor(x + 0.5)
        if not seen[x] and #points < 8 and math.abs(x - c.x) > 12 and math.abs(x - c.x) <= reach then
            points[#points + 1], seen[x] = x, true
        end
    end
    -- 选作用框内最近可停点，不追逐队友脚点。为后两处怪群保留位置。
    for _, peer in ipairs(peers) do
        for _, o in ipairs(peer.offers) do
            if #points < 6 and not inside(o, c.x, c.y, 0) and c.y > o.min_y and c.y < o.max_y then
                add(c.x <= o.min_x and o.min_x + 20 or o.max_x - 20)
            end
        end
    end
    local left, right
    for _, mob in ipairs(members) do
        if mob.x < c.x then
            if not left or left.x < mob.x then left = mob end
        elseif not right or right.x > mob.x then
            right = mob
        end
    end
    local attack = probe(shot.alternate or shot, graph, options, members)
    for _, mob in ipairs({ left or false, right or false }) do
        if mob then
            local point =
                range.approach(attack, c, mob, graph.platforms[here], world, world.mobs, reach, band.room(options.band))
            if point then add(point.x) end
        end
    end
    return points
end

-- 无可比的支援或战场样本时完全沿用原选场。途中只对比实际脚点与原目标，不能换人续追。
function M.compare(graph, world, shot, here, options, peers, now, field)
    local c, speed = world.character, options.speed
    if
        not peers
        or #peers == 0
        or not speed
        or speed <= 0
        or not c.on_ground
        or c.on_rope
        or not world.monsters_complete
        or #world.mobs > 64
        or not band.standing(options.band, c)
    then
        return
    end
    local reach = math.floor(speed * 1.5)
    if field and math.abs(field.x - c.x) > reach then return end
    local window = fields.window(
        { platform = here, left = c.x - 200 - reach, right = c.x + 200 + reach, top = c.y - 120, bottom = c.y + 120 },
        options.band
    )
    local members = fields.members(graph, world, window, options.skip_ids, options.types)
    local points = field and { c.x, field.x } or candidates(graph, world, shot, here, options, peers, members, reach)
    local frame = { actor_id = c.id, active = true, now = now, current = { stay = true } }
    local actions, rejected = {}, 0
    for i, x in ipairs(points) do
        local travel = math.ceil(math.abs(x - c.x) * 1000 / speed)
        local point = i == 1 and c or { x = x, y = c.y, magic_origin_is_caster = c.magic_origin_is_caster }
        local damage, attack = attack_at(point, shot, members, world, graph, options)
        local effects = { damage }
        local cost = { travel_ms = travel, mp = attack and attack.mp_cost or 0 }
        local action = {
            id = i == 1 and "stay" or tostring(i),
            frame = frame,
            slots = i == 1 and { "skill" } or { "move", "skill" },
            x = x,
            y = c.y,
            prediction = { effects = effects, cost = cost, recheck = i ~= 1 or damage.uncertain ~= nil },
            safe = i == 1 or safe(graph, c, here, x, world, options),
            feasible = true,
            permitted = true,
            damage = damage.max_targets,
            attack = attack and attack.skill_id,
        }
        -- 一处站位可以先支援再接战，但不把所有可用辅助叠成同一发。只计一个额外机会。
        for _, peer in ipairs(peers) do
            if peer.active and peer.platform == here and math.abs(peer.x - x) <= 200 and attack then
                action.overlap = true
            end
            for _, o in ipairs(peer.offers) do
                if
                    not action.peer
                    and inside(o, x, c.y, i == 1 and 0 or 12)
                    and o.remaining_ms > travel
                    and (not attack or (cost.mp or 0) + (o.mp or 0) <= c.mp)
                then
                    action.peer, action.kind, action.skill = peer.id, o.kind, o.skill_id
                    effects[2] = {
                        kind = o.kind,
                        targets = {
                            {
                                kind = "party",
                                id = peer.id,
                                status = "inside",
                                max_gain = 1,
                            },
                        },
                    }
                    cost.mp = (cost.mp or 0) + (o.mp or 0)
                end
            end
        end
        -- 同层近邻的目标可能重复；只在等覆盖等时的选择中偏向另一群。
        if i ~= 1 then action.id = (action.overlap and "shared:" or "clear:") .. i end
        if not action.safe then rejected = rejected + 1 end
        actions[i] = action
    end
    local plan = choose(frame, actions)
    local best = plan.selected[1]
    local current = plan.rows.stay
    local audit = {
        points = #points,
        rejected = rejected,
        here = here,
        x = c.x,
        y = c.y,
        stay = actions[1].damage,
        reason = current.basis or current.reason,
        overlap = actions[1].overlap or false,
    }
    if best then
        audit.goal_x, audit.attack, audit.targets = best.x, best.attack, best.damage
        audit.peer, audit.support, audit.skill = best.peer, best.kind, best.skill
        audit.travel_ms = best.prediction.cost.travel_ms
        audit.reason = best.id == "stay" and "continue" or current.basis or "opportunity"
        if best.id ~= "stay" then return best, audit end
    end
    return nil, audit
end

return M
