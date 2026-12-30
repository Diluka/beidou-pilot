-- 主控只向本角色的狩猎调度分享本拍的机会。没有施法承诺，真正行动仍由状态管理器重查。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local config = require("lib.config")
local defaults = require("defaults")
local effects = require("lib.skill_effects")
local states = require("lib.observation.effects").states
local capabilities = require("lib.combat.capabilities")
local skills = require("lib.agent.condition_skills")
local M = {TOPIC = "agent.hunt.opportunity"}
local HEAL, BLESS = 2301002, 2301004

local function discount(active)
    if active["buff:INFINITY"] then return "INFINITY" end
    local concentrate = active["buff:CONCENTRATE"]
    return concentrate and concentrate.value
end

-- 只核对本次要评估的本人技能：战场投入看群疗，短移站位看祝福。
local function ready(ctx, plan, request, id)
    local c, now = ctx.game.character, ctx.tick.time
    local learned = c.skills_complete and c.skills and (c.skills[tostring(id)] or c.skills[id])
    if not learned or not learned.level or learned.level <= 0 or not plan.catalog
        or not config.enabled(ctx.state.bot_root, "buffs") or plan.unknown[id] or now < (plan.cooldown[id] or 0)
        or plan.pending or plan.receiving or plan.exclusive or not states(c) then return end
    local floor = math.max(request.hp_floor, defaults.pot_hp / 100)
    local cap = capabilities.inspect(ctx.game, id, plan.catalog, nil, floor)
    local first = cap.dispatchable and cap.action.effects[1]
    if first and first.target == "self_and_party" and first.geometry then return cap, floor end
end

function M.outgoing(ctx, plan, request)
    local heal = ready(ctx, plan, request, HEAL)
    return heal
end

local function blessing(ctx, plan, request)
    local bless, floor = ready(ctx, plan, request, BLESS)
    if not bless then return end
    local c, active = ctx.game.character, {}
    for _, buff in ipairs(c.buffs) do active[buff.stat] = buff end
    for _, option in ipairs(skills.candidates(c, plan.catalog, active, ctx.game.inventory, floor)) do
        if option.id == BLESS then
            for stat in pairs(option.effects) do
                for _, unknown in pairs(plan.unknown) do
                    if unknown.effects and unknown.effects[stat] then return end
                end
            end
            return bless
        end
    end
end

-- 祝福是一次群体动作。任意可见成员强度不明或会被降档，整份快照不据此引导靠近。
local function improvement(cap, current)
    if not current then return end
    local gain = false
    for _, effect in ipairs(cap.action.effects) do
        local old, value = current["buff:" .. effect.stat], effect.strength.value
        if old and (not old.value or old.value > value) then return end
        if not old or old.value < value then gain = true end
    end
    return gain
end

local function snapshot(ctx, world, sample, report, battle, wall)
    local state, now = ctx.state, ctx.tick.time
    local manager = state.agent_manager
    local request, plan = manager.active_request, manager.condition
    if not report.peers or not sample.eligible or not sample.goal_id or state.support_activity ~= "hunt"
        or not request or request.kind ~= "hunt" or request.request_id ~= sample.request_id
        or request.character_id ~= sample.character_id or plan.actor ~= sample.character_id
        or request.map_id ~= world.map_id or request.scene_generation ~= world.scene_generation then return end
    local ttl = math.floor((state.support_deadline - now) * 1000)
    local fact = {request_id = sample.request_id, goal_id = sample.goal_id, character_id = sample.character_id,
        map_id = world.map_id, scene_generation = world.scene_generation, party_id = sample.party_id,
        party_generation = sample.party_generation, at = now, wall = wall}
    -- 缺血与求助都不是落点。施法者只在相遇时按双端实际范围评估恢复，不能借此引导走位或转场。
    local bless = blessing(ctx, plan, request)
    if bless and improvement(bless, states(ctx.game.character)) == nil then bless = nil end
    local count, lifetime = 0, 0
    -- shared 只支持 1 KiB 的浅表；一份事实原子替换全部队友，技能成本和等级只传一次。
    for key, peer in pairs(report.peers) do
        local source = battle and battle.sources[key]
        local previous = state.field_water and state.field_water[key]
        -- B1 可单独提供支援；B2 已因回退或撤销而淘汰的来源不能再借 B1 恢复。
        local stale = peer.sequence and not source and previous and (peer.observed_ms < previous.stamp
            or previous.session ~= peer.session_id and peer.observed_ms == previous.stamp
            or previous.session == peer.session_id and (previous.seq >= peer.sequence
                or previous.scene > peer.scene_generation or previous.party > peer.party_generation))
        if not peer.sequence or stale then
            if peer.reason ~= "not_visible" then bless = nil end
        else
            count = count + 1
            local i, id = count, peer.character_id
            local left = math.min(ttl, (source or peer).expires_ms - wall)
            lifetime = math.max(lifetime, left)
            fact["id" .. i], fact["x" .. i], fact["y" .. i], fact["ttl" .. i] = id, peer.x, peer.y, left
            if source and source.platform > 0 then
                fact["layer" .. i] = source.platform
                if source.activity == "hunt" and source.counts[tostring(source.platform)] then fact["active" .. i] = true end
            end
            if bless then
                local target = {kind = "party", present = true, hp = peer.hp, observed_ms = peer.observed_ms}
                local gain = improvement(bless, peer.states)
                if gain == nil then bless = nil
                elseif gain and capabilities.matches(bless.action.effects[1], target) then fact["bless" .. i] = true end
            end
        end
    end
    if lifetime <= 0 then return end
    if bless then
        fact.bless, fact.bless_mp, fact.bless_ms = bless.level, bless.mp, bless.mp_discount_ms
        for _, effect in ipairs(bless.action.effects) do fact[effect.stat] = effect.strength.value end
    end
    if fact.bless_ms then fact.discount = discount(states(ctx.game.character)) end
    return fact, lifetime
end

local function withdraw(ctx)
    if ctx.state.opportunity_live and ctx.shared.publish(M.TOPIC, {withdrawn = true}, 500, "scene") then
        ctx.state.opportunity_live = nil
    end
end

-- 秒间只撤销，不重读投影、不替新报告补作 B2，也不为原快照续期。
function M.recheck(ctx)
    local state, live = ctx.state, ctx.state.opportunity_live
    if live.sources ~= state.support_sources or state.support_activity ~= "hunt" then withdraw(ctx) end
end

function M.publish(ctx, world, sample, report, battle, wall)
    local fact, ttl = snapshot(ctx, world, sample, report, battle, wall)
    local state = ctx.state
    if fact and ctx.shared.publish(M.TOPIC, fact, ttl, "scene") then
        state.opportunity_live = {sources = state.support_sources, management = state.management}
    else
        withdraw(ctx)
    end
end

-- 用现场和报告位置分别推回祝福施法者的可用范围，再取开区间交集。
local function add_blessing(row, x, y, level, remaining, mp)
    if remaining <= 0 then return end
    local box = effects.describe({action = "skill", skill_id = BLESS, level = level}).effects[1].geometry
    local min_x, max_x = math.max(x, row.x) - box.max_x, math.min(x, row.x) - box.min_x
    local min_y, max_y = math.max(y, row.y) - box.max_y, math.min(y, row.y) - box.min_y
    if min_x < max_x and min_y < max_y then
        row.offers[#row.offers + 1] = {kind = "attribute", skill_id = BLESS, min_x = min_x, max_x = max_x,
            min_y = min_y, max_y = max_y, remaining_ms = remaining, mp = mp}
    end
end

function M.read(goal, env, world)
    if not env.controller or not env.players or not env.real_now or not world.ready or not world.character then return end
    local fact = env.read(M.TOPIC)
    if not fact or fact.session_id ~= env.controller or fact.scope ~= "scene" then return end
    local f, spec, c = fact.value, goal.spec, env.character
    local party = band.party(c)
    if f.withdrawn or f.request_id ~= spec.request_id or f.goal_id ~= goal.id or f.character_id ~= spec.character_id
        or f.character_id ~= party.character_id or f.character_id ~= world.character.id
        or f.map_id ~= world.map_id or f.map_id ~= spec.map_id or f.scene_generation ~= world.scene_generation
        or f.scene_generation ~= spec.scene_generation or party.party_status ~= "joined" or f.party_id ~= party.party_id
        or f.party_generation ~= party.party_generation or env.real_now < f.at then return end
    local elapsed = math.max(math.ceil((env.real_now - f.at) * 1000), os.time() * 1000 - f.wall)
    -- 投影间隔内见过离场，重入也须等下一份快照，不能在同一份旧坐标上重新起步。
    local lost = goal.runtime.opportunity_lost
    if not lost or lost.at ~= f.at then
        lost = {at = f.at}
        goal.runtime.opportunity_lost = lost
    end
    local scene = env.players()
    if not scene or not scene.players_complete or not scene.players then lost.all = true end
    if lost.all then return end
    local visible, rows = {}, {}
    for _, p in ipairs(scene.players) do
        if not p.character_id or visible[p.character_id] then lost.all = true; return end
        visible[p.character_id] = p
    end
    -- 主控的技能成本和强度来自实学目录；读取时另查本拍的限制、实学、减免及本人覆盖。
    local active = f.bless and states(c)
    local learned = active and c.skills_complete and c.skills and (c.skills[tostring(BLESS)] or c.skills[BLESS])
    local bless = learned and learned.level == f.bless and c.mp and c.mp >= f.bless_mp
        and c.on_ground and c.on_rope == false and c.action_idle
    if bless then
        for _, buff in ipairs(c.buffs) do
            if buff.stat == "SEAL" or buff.stat == "STUN" or buff.stat == "MONSTER_RIDING" then bless = false end
        end
        if f.discount and discount(active) ~= f.discount then bless = false end
        for stat in pairs(skills.rule(BLESS).effects) do
            local old = active["buff:" .. stat]
            if old and (not old.value or old.value > f[stat]) then bless = false end
        end
    end
    for i = 1, 5 do
        local id = f["id" .. i]
        if not id then break end
        local p, ttl = visible[id], f["ttl" .. i]
        if not p or not p.x or not p.y or cells.relation(party, id) ~= "teammate" then lost[id] = true end
        if not lost[id] and ttl > elapsed then
            local x, y, platform = f["x" .. i], f["y" .. i], f["layer" .. i]
            local graph = goal.runtime.graph
            if platform and (not graph or cells.platform_at(graph, p.x, p.y, graph.model.stand_height) ~= platform) then
                platform = nil
            end
            local row = {id = id, x = p.x, y = p.y, platform = platform, active = platform ~= nil and f["active" .. i] == true,
                offers = {}}
            if bless and f["bless" .. i] then
                add_blessing(row, x, y, f.bless, math.min(ttl, f.bless_ms or ttl) - elapsed, f.bless_mp)
            end
            if row.active or #row.offers > 0 then rows[#rows + 1] = row end
        end
    end
    table.sort(rows, function(a, b) return a.id < b.id end)
    if #rows > 0 then return rows end
end

return M
