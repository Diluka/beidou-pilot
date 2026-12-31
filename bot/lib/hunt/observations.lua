-- 只投影这一拍的本端观察；不借用主控为状态面板保留的旧目标或累计数。
local band = require("lib.hunt.band")
local cells = require("lib.hunt.cells")
local geometry_info = require("lib.hunt.geometry")
local orders = require("lib.agent.hunt_order")
local protocol = require("lib.agent.protocol")
local terrain = require("lib.terrain")
local M = {}

local phases = {fight = "fight", travel = "travel", scout = "travel", wait = "wait", paused = "paused"}

local function owned(ctx, entry, topic)
    if not entry or not entry.session_id or entry.stopping then return end
    local fact = ctx.shared.read(topic)
    if fact and fact.session_id == entry.session_id and type(fact.value) == "table" then return fact.value end
end

local function execution(ctx, manager, sample)
    local request, scheduler = manager.active_request, manager.sessions["agent:scheduler"]
    local goal = owned(ctx, scheduler, "agent.goal.status")
    if not goal or goal.state ~= "active" or goal.request_id ~= request.request_id then return end
    local order = owned(ctx, scheduler, orders.TOPIC)
    local coord = manager.coord
    if not order or not order.goal_id or order.goal_id ~= goal.goal_id or order.request_id ~= request.request_id
        or order.map_id ~= request.map_id or order.scene_generation ~= request.scene_generation
        or order.scope_seq ~= (coord and coord.live and coord.scope_seq)
        or not order.version or order.version < 1 or not phases[order.phase] then return end
    sample.phase = phases[order.phase]
    sample.order_version = order.version
    local entry = manager.sessions["agent:combat"]
    local combat = owned(ctx, entry, protocol.state_topic("combat"))
    if not combat or combat.phase == "stopped" or combat.request_id ~= request.request_id
        or combat.goal_id ~= order.goal_id or combat.hunt_version ~= order.version or combat.scope_seq ~= order.scope_seq
        or combat.map_id ~= order.map_id or combat.scene_generation ~= order.scene_generation
        or not combat.task_id or combat.task_id ~= order.combat_id then return end
    sample.combat_task = entry.session_id .. ":" .. combat.task_id
    sample.attacks = combat.attacks
    -- 0 also represents no skill while waiting. It is a basic attack only on an engaged target.
    if combat.skill_id and (combat.skill_id > 0 or combat.skill_id == 0 and combat.phase == "engaged"
        and combat.target_id and combat.target_id > 0) then sample.skill = combat.skill_id end
    if combat.phase == "engaged" and combat.target_id and combat.target_id > 0 then return combat end
end

local function inventory(inv, sample)
    if not inv or inv.status ~= "ok" or inv.checksums_valid ~= true or inv.unavailable and #inv.unavailable > 0 then
        return
    end
    local equipment = {}
    for _, item in ipairs(inv.equipped or {}) do
        if not item.slot or not item.item_id or item.item_id <= 0 then return end
        if item.slot == -11 then sample.weapon = item.item_id end
        equipment[#equipment + 1] = ("%d:%d"):format(item.slot, item.item_id)
    end
    if inv.equipped then
        table.sort(equipment)
        sample.equipment = geometry_info.digest(equipment)
    end
    if not inv.items or not inv.capacities or not inv.capacities["2"] then return end
    -- 沿用背包查询的药品和食物、弹药分类。任一栈数量未知就舍弃该类总数。
    local ammo, potions = 0, 0
    for _, item in ipairs(inv.items) do
        if not item.inventory_type then return end
        if item.inventory_type == 2 then
            if not item.item_id or item.item_id <= 0 then return end
            local family, n = item.item_id // 10000, item.quantity
            if n and n < 0 then n = nil end
            if family == 206 or family == 207 or family == 233 then
                ammo = ammo and n and ammo + n
            elseif family >= 200 and family <= 202 or family == 205 then
                potions = potions and n and potions + n
            end
        end
    end
    sample.ammo, sample.potions = ammo, potions
end

-- platform_at 最坏会走遍所有平台及其段。超出预算就不做批量定位，不截取半张地图。
local MAX_ROWS, MAX_OBJECTS, MAX_CHECKS = 256, 512, 65536
local function visible(world, graph, cost, grid)
    local mobs = world.mobs
    if world.monsters_complete ~= true or not mobs or #mobs > MAX_OBJECTS or #mobs * cost > MAX_CHECKS then return end
    local seen, groups, rows = {}, {}, {}
    local counts = grid and {}
    for _, mob in ipairs(mobs) do
        if mob.active ~= false and (not mob.hp_percent or mob.hp_percent > 0) then
            local id, template = mob.object_id, mob.template_id
            if mob.active ~= true or not id or id <= 0 or not template or template <= 0 then return end
            if not seen[id] then
                seen[id] = true
                local index, tied
                if graph and mob.can_fly ~= true then index, tied = cells.platform_at(graph, mob.x, mob.y, 12) end
                index = index or 0
                if counts and mob.can_fly ~= true then
                    local cell = cells.at(grid, index, mob.x)
                    if cell then
                        counts[cell.id] = (counts[cell.id] or 0) + 1
                    elseif tied or not mob.x or not mob.y then
                        counts = nil -- 无坐标或楼层有歧义，不能报全图零。
                    end
                end
                local group = groups[index] or {}
                groups[index] = group
                local row = group[template]
                if not row then
                    if #rows == MAX_ROWS then return end
                    row = {index, template, 0}
                    group[template], rows[#rows + 1] = row, row
                end
                row[3] = row[3] + 1
            end
        end
    end
    return rows, counts
end

-- Only keep one baseline of remote positions. A packet has no attack coordinates;
-- the reducer requires the same player in the same cell at both ends of the interval.
local function remote(ctx, world, graph, cost, grid, party)
    local players = ctx.game.scene.players
    if #players * cost > MAX_CHECKS then return end
    local source = ctx.game.remote_attacks
    if not source or source.status ~= "ok" or source.map_id ~= world.map_id
        or source.scene_generation ~= world.scene_generation then return end
    local positions = {}
    for _, player in ipairs(players) do
        local id = player.character_id
        if id ~= party.character_id then
            local platform = cells.platform_at(graph, player.x, player.y, 12)
            local cell = cells.at(grid, platform, player.x)
            if cell then positions[id] = {cell = cell.id, relation = cells.relation(party, id)} end
        end
    end
    return {positions = positions, source = source}
end

local function platforms(ctx, graph, cost)
    local static = ctx.scene and ctx.scene.terrain
    local spawns = static and static.monster_spawns
    if not spawns or #spawns > MAX_OBJECTS or #spawns * cost > MAX_CHECKS then return end
    local rows = {}
    for index, p in ipairs(graph.platforms) do
        rows[index] = {index, p.left, p.right, p.segments[4], 0}
    end
    for _, spawn in ipairs(spawns) do
        local index = graph.foothold_platform[spawn.foothold]
            or terrain.platform_at(graph, spawn.x, spawn.y, graph.model.stand_height)
        if index then rows[index][5] = rows[index][5] + 1 end
    end
    return rows
end

function M.capture(ctx, manager, world, graph, paused, geometry)
    local character, request = ctx.game.character, manager.active_request
    local party, coord = band.party(character), manager.coord
    local location = ctx.chat.info()
    local live, applied = coord and coord.live, coord and coord.applied
    local sample = {
        phase = paused and "paused" or "unknown", mode = "unknown",
        party_id = party.party_id, party_generation = party.party_generation,
        channel = location and location.channel, map_name = location and location.map_name,
        level = character.level, job = character.job, x = character.x, y = character.y, rope = character.on_rope,
        hp = character.hp, mp = character.mp, exp = character.experience,
        mesos = character.mesos_checksum_valid == true and character.mesos or nil,
    }
    if request.hp_floor and character.hp and character.max_hp and character.max_hp > 0 then
        sample.hp_margin = math.floor(math.max(0, character.hp - request.hp_floor * character.max_hp))
    end
    if party.party_status == "none" then
        sample.mode = "solo"
    elseif party.party_status == "joined" then
        sample.mode = "party"
        local roster = party.party_member_ids
        table.sort(roster)
        sample.party_members = roster
        sample.roster = geometry_info.digest({table.concat(roster, ",")})
        if not live then sample.policy = "free" end
        -- 主控已在本拍核实租期。续订不改变分区；未收到执行体确认的首次分配不算采纳。
        local participants
        if live then participants = select(2, band.position(live, party)) end
        if live and live.phase == "active" and live.request_id == request.request_id and live.map_id == world.map_id
            and live.scene_generation == world.scene_generation and participants
            and applied and applied.epoch == live.epoch and applied.generation == live.generation
            and (applied.result == "active" or applied.result == "positioning") then
            sample.mode, sample.scope = "coordinated", live.epoch .. ":" .. live.generation
            sample.policy = live.platforms and "experience" or "fixed"
            sample.participant_count = participants
            sample.zone = live.platforms
            sample.positioning = applied.result == "positioning"
        end
    end
    if character.skills_complete and character.skills then
        local skills = {}
        for id, row in pairs(character.skills) do skills[#skills + 1] = ("%s:%d"):format(id, row.level) end
        table.sort(skills)
        skills[#skills + 1] = ("%d:%d"):format(request.skill_id or 0, request.area_skill_id or 0)
        sample.skill_profile = geometry_info.digest(skills)
    end
    local aim = not paused and execution(ctx, manager, sample)
    local skill = sample.skill and character.skills and character.skills[tostring(sample.skill)]
    sample.skill_name = skill and skill.name
    inventory(world.inventory_info, sample)
    local fact = ctx.shared.read("agent.hunt.rewards")
    local reward = fact and fact.value
    if type(reward) == "table" and fact.session_id == "resident-map-heat" and fact.scope == "scene"
        and reward.controller == ctx.tick.script_id and reward.request_id == request.request_id
        and reward.character_id == character.id and reward.map_id == world.map_id
        and reward.scene_generation == world.scene_generation and reward.observed_at
        and reward.observed_at <= ctx.tick.time and ctx.tick.time - reward.observed_at < 0.9 then
        sample.reward_exp, sample.reward_seq = reward.reward_exp, reward.reward_seq
    end

    local cost = 0
    if graph and #graph.platforms > MAX_ROWS then graph = nil end
    if graph then
        for _, p in ipairs(graph.platforms) do cost = cost + 1 + #p.segments // 4 end
        if character.on_ground == true and not character.on_rope and cost <= MAX_CHECKS then
            sample.platform = cells.platform_at(graph, character.x, character.y, graph.model.stand_height)
        end
        sample.terrain_version = geometry_info.version(graph.navigation)
        if geometry then
            sample.platforms = platforms(ctx, graph, cost)
            if sample.platforms and sample.terrain_version then sample.edges = geometry_info.edges(graph) end
        end
    end
    local grid = sample.terrain_version and cells.grid(graph)
    local counts
    sample.mobs, counts = visible(world, graph, cost, grid)
    if not grid then return sample, nil, aim end
    local context = cells.context(character, ctx.game.scene)
    local actor = cells.at(grid, sample.platform, character.x)
    local frame = {context = context, grid = grid, counts = counts, actor = actor and actor.id}
    if sample.mode == "coordinated" then frame.scope_seq = coord.scope_seq end
    if context.other_players == "seen" then frame.remote = remote(ctx, world, graph, cost, grid, party) end
    return sample, frame, aim
end

return M
