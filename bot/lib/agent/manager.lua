-- Agent 主控。
--
-- 职责：
--  1. 通过 context.plugins 启动并监督 scheduler / movement / combat 执行体会话；
--  2. 统一消费宿主邮箱与游戏内指令，把可映射的命令转换成 Goal 请求；
--  3. 把 Goal 终态回写成邮箱回执/移动结果；
--  4. 发布 state.json，供 Web 内部状态模块判断机器人在线。
--
-- 只做接线和协议翻译，不自己写游戏输入。
local protocol = require("lib.agent.protocol")
local pool = require("lib.agent.goal_pool")
local config = require("lib.config")
local defaults = require("defaults")
local io_module = require("lib.io")
local receipts = require("lib.receipts")
local chat = require("lib.agent.chat")
local follow = require("lib.agent.follow")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local skills = require("lib.combat.skills")
local maintenance = require("lib.agent.maintenance")
local outfit = require("lib.agent.outfit")
local condition = require("lib.agent.condition")
local growth = require("lib.agent.profession")
local rewards = require("lib.agent.rewards")
local dialog_recovery = require("lib.agent.dialog_recovery")
local handoff = require("lib.agent.handoff")
local hunt_order = require("lib.agent.hunt_order")
local coordination = require("lib.agent.coordination")
local kpq = require("lib.agent.kpq")
local lpq = require("lib.agent.lpq")
local directives, hunt_effects, sampling

local M = {}

local REQUEST_TOPIC = "agent.goal.request"
local CANCEL_TOPIC = "agent.goal.cancel"
local STATUS_TOPIC = "agent.goal.status"
local REQUEST_TTL_MS = 3000

local SESSIONS = {
    {id = "agent:scheduler", entry = "agent_scheduler.lua", marker = "lib.agent.scheduler"},
    {id = "agent:movement", entry = "agent_movement.lua", marker = "lib.movement.executor"},
    {id = "agent:combat", entry = "agent_combat.lua", marker = "lib.combat.executor"},
}
local SESSION_VERIFY_DELAY = 0.5
local SESSION_RESTART_DELAY = 1.5
local SESSION_MAX_FAULTS = 8

local function now_of(context)
    local time = context.tick and context.tick.time
    return type(time) == "number" and time or 0
end

local function read_source(context, entry, scheduler)
    local root = context.plugin_root
    if type(root) ~= "string" or root == "" then root = "/opt/beidou-pilot/bot/" end
    if root:sub(-1) ~= "/" then root = root .. "/" end
    local file = io.open(root .. entry, "r")
    if not file then return nil, "source_unavailable" end
    local source = file:read("*a")
    file:close()
    if type(source) ~= "string" or source == "" then return nil, "source_invalid" end
    -- 无论主控是否限时，托管会话都不能比本次主控活得更久。
    source = source .. string.format('\nreturn require("lib.agent.protocol").bounded(main, %q, %q)\n',
        context.tick.script_id, scheduler)
    return source
end

local function hex8(value)
    local text = string.format("%x", value & 0xffffffff)
    return string.rep("0", 8 - #text) .. text
end

local function fnv1a(text, seed)
    local hash = seed & 0xffffffff
    for index = 1, #text do
        hash = ((hash ~ text:byte(index)) * 16777619) & 0xffffffff
    end
    return hash
end

-- Runtime 的取消协议只接受 32 位十六进制脚本 id；重启用序号生成新 id。
local function session_id_for(entry_id, sequence)
    local text = entry_id .. ":" .. tostring(sequence)
    return hex8(fnv1a(text, 2166136261))
        .. hex8(fnv1a(text, 2166136261 ~ 0x9e3779b9))
        .. hex8(fnv1a(text, 2166136261 ~ 0x85ebca6b))
        .. hex8(fnv1a(text, 2166136261 ~ 0xc2b2ae35))
end

local function publish_session_event(context, spec, session_id, reason)
    context.events.publish("agent.session", {
        id = spec.id,
        entry = spec.entry,
        session_id = tostring(session_id or ""),
        reason = tostring(reason or ""),
    }, {level = "normal", ttl_ms = 2000})
end

-- 同步启动失败和启动后退出共用连续故障上限；前者仍按原间隔退避。
local function session_fault(context, spec, entry, now, start_error)
    if start_error then
        entry.next_at = now + SESSION_RESTART_DELAY
        publish_session_event(context, spec, nil, start_error)
    end
    entry.faults = entry.faults + 1
    if entry.faults >= SESSION_MAX_FAULTS then
        entry.disabled_at = now
        publish_session_event(context, spec, nil, "disabled")
    end
end

local function step_sessions(context, state, now)
    for _, spec in ipairs(SESSIONS) do
        local entry = state.sessions[spec.id]
        if not entry then
            entry = {faults = 0, sequence = 0}
            state.sessions[spec.id] = entry
            state.order[#state.order + 1] = spec.id
        end
        if entry.disabled_at then goto continue end
        local status
        if entry.session_id then
            status = context.tick.session_status(entry.session_id)
        end
        if status and status.status == "running" then
            entry.faults = 0
            goto continue
        end
        if entry.session_id and status and status.status == "starting" then goto continue end
        if entry.session_id and not status and now < (entry.next_at or 0) then
            goto continue
        end
        if entry.session_id then
            entry.session_id, entry.stopping = nil, nil
            session_fault(context, spec, entry, now)
            if entry.disabled_at then goto continue end
        end
        if now < (entry.next_at or 0) then goto continue end
        -- Runtime 按创建顺序调用。执行会话必须在所属调度器之后入队，不能抢在续订之前运行。
        local scheduler
        if spec.id ~= "agent:scheduler" then
            scheduler = state.sessions["agent:scheduler"].session_id
            if not scheduler then goto continue end
        end
        local source, reason = read_source(context, spec.entry, scheduler)
        if not source then
            session_fault(context, spec, entry, now, reason)
            goto continue
        end
        entry.sequence = entry.sequence + 1
        -- 交还操作权后主控会在同一运行实例续启；不能复用历史插件会话 ID。
        local id = session_id_for((context.tick.script_id or "") .. spec.id, entry.sequence)
        entry.stopping = nil
        local ok, started, start_reason = pcall(
            context.plugins.start, id, source, context.plugin_package_root)
        if not ok or not started then
            session_fault(context, spec, entry, now, tostring(start_reason or started or "start_failed"))
            goto continue
        end
        entry.session_id = started
        entry.next_at = now + SESSION_VERIFY_DELAY
        publish_session_event(context, spec, started, "started")
        ::continue::
    end
end

local function bot_root(context)
    local root = context.state and context.state.bot_root
    return type(root) == "string" and root ~= "" and root or "/work/bot"
end

local function resolve_npc(context, name)
    local scene = context.game and context.game.scene
    local npcs = scene and scene.npcs
    if type(npcs) ~= "table" then return nil, "npcs_unavailable" end
    for _, npc in ipairs(npcs) do
        if (npc.name == name or (npc.template_id and npc.template_id == tonumber(name))) and npc.object_id then
            if type(npc.x) ~= "number" or type(npc.y) ~= "number" then
                return nil, "target_position_unknown"
            end
            return {x = npc.x, y = npc.y}
        end
    end
    return nil, "target_not_found"
end

local function platform_entries(graph)
    local entries = {}
    for index = 1, #(graph.platforms or {}) do
        local platform = graph.platforms[index]
        if type(platform) == "table" and type(platform.left) == "number" and type(platform.right) == "number" then
            -- platform.segments 是扁平 (left, right, y1, y2) 四元组；取第一段高度做展示/区域参考。
            local y = platform.segments and (platform.segments[4] or platform.segments[3] or platform.segments[2])
            entries[#entries + 1] = {
                kind = "platform",
                index = index,
                left = platform.left,
                right = platform.right,
                y = y,
                center = (platform.left + platform.right) / 2,
                label = string.format("平台 %d（x %.0f..%.0f）", index, platform.left, platform.right),
            }
        end
    end
    return entries
end

local function json_string(value)
    return '"' .. value:gsub('[%z\1-\31\\"]', function(char)
        local escapes = {['\\'] = '\\\\', ['"'] = '\\"', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t'}
        return escapes[char] or string.format("\\u%04x", char:byte())
    end) .. '"'
end

local function platform_height_at(platform, x)
    local segments = platform and platform.segments
    if type(segments) ~= "table" then return nil end
    for i = 1, #segments, 4 do
        local left, right, y1, y2 = segments[i], segments[i + 1], segments[i + 2], segments[i + 3]
        if left and right and x >= left and x <= right then
            if left == right then return y1 end
            return y1 + (x - left) * (y2 - y1) / (right - left)
        end
    end
    return nil
end

-- 一次受理只开启狩猎；页面进度必须来自当前请求正在执行的版本。
local function hunt_progress(context, state)
    local hunt = state.hunt
    if not hunt or hunt.phase == "stopped" or state.suspended then return hunt end
    local execution = hunt.execution_id or hunt.request_id
    if state.rewards.window_blocked or state.recovery then
        hunt.phase, hunt.reason, hunt.target_id, hunt.tactic = "paused", "window_blocked", 0, nil
        return hunt
    end
    hunt.tactic = nil
    local fact = context.shared.read(hunt_order.TOPIC)
    local order = fact and fact.value
    local scheduler = state.sessions["agent:scheduler"]
    if not order or order.request_id ~= execution
        or fact.session_id and (not scheduler or fact.session_id ~= scheduler.session_id) then
        local current = scheduler and scheduler.session_id and context.tick.session_status(scheduler.session_id)
        local report = current and current.status == "running" and current.accepted_return_reason
        local age = type(report) == "table" and report.reported_at and now_of(context) - report.reported_at
        if age and age >= 0 and age < REQUEST_TTL_MS / 1000 and report.request_id == execution
            and report.state == "active" and report.hunt_version then
            hunt.phase, hunt.reason, hunt.version = "observing", "slow_updates", report.hunt_version
        elseif hunt.phase ~= "starting" or (hunt.version or 0) > 0 then
            hunt.phase, hunt.reason = "paused", "progress_stale"
        end
        hunt.platform, hunt.x, hunt.y, hunt.target_id, hunt.count = nil, nil, nil, 0, 0
        return hunt
    end
    hunt.phase, hunt.reason, hunt.version = order.phase, order.reason, order.version
    hunt.platform, hunt.x, hunt.y = order.platform, order.x, order.y
    hunt.count, hunt.target_id = order.count or 0, 0
    local feedback = context.shared.read(protocol.state_topic("combat"))
    local combat = feedback and feedback.value
    if combat and combat.request_id == execution and combat.hunt_version == order.version
        and combat.task_id == order.combat_id then
        hunt.attacks, hunt.hits = combat.attacks, combat.hits
        hunt.skill_id, hunt.target_id = combat.skill_id, combat.target_id
        hunt.tactic = combat.tactic
        hunt.count = combat.count or hunt.count
    end
    return hunt
end

local function write_targets(context, state, world, graph)
    -- 仅复用同一静态场景的站位；角色、怪物、NPC、队友和技能仍从本拍取。
    local previous = graph == state.observed_graph and state.targets
    local targets = {
        map_id = world.map_id,
        scene_generation = world.scene_generation,
        platforms = previous and previous.platforms or platform_entries(graph),
        npcs = {},
        players = {},
        mobs = {},
        mob_types = {},
        portals = previous and previous.portals or {},
        skills = {},
    }
    local scene = context.game and context.game.scene
    if type(scene) == "table" and type(scene.npcs) == "table" then
        for _, npc in ipairs(scene.npcs) do
            if type(npc.x) == "number" and type(npc.y) == "number" then
                targets.npcs[#targets.npcs + 1] = {
                    kind = "npc",
                    name = tostring(npc.name or npc.template_id or ""),
                    template_id = npc.template_id,
                    object_id = npc.object_id,
                    x = npc.x,
                    y = npc.y,
                    label = "NPC " .. tostring(npc.name or npc.template_id or "?"),
                }
            end
        end
    end
    if type(scene) == "table" and type(scene.players) == "table" then
        for _, player in ipairs(scene.players) do
            if type(player.x) == "number" and type(player.y) == "number" then
                targets.players[#targets.players + 1] = {
                    kind = "player",
                    name = tostring(player.name or player.character_id or player.id or ""),
                    character_id = player.character_id or player.id,
                    x = player.x,
                    y = player.y,
                    label = "玩家 " .. tostring(player.name or player.character_id or "?"),
                }
            end
        end
    end
    local loadout, hunt_reason = skills.loadout(world.character, world.inventory_info, {}, targets.skills)
    -- 快捷战斗和独立导航仍只用单体预览。仅有群攻时，不能把它的可用性冒充为单体可用。
    local shot, reason = loadout and loadout.single
    if not shot then shot, reason = skills.choose(world.character, world.inventory_info) end
    table.sort(targets.skills, function(left, right) return left.id < right.id end)
    local runtime_scene = context.scene
    if not previous and type(runtime_scene) == "table" and type(runtime_scene.terrain) == "table"
        and type(runtime_scene.terrain.portals) == "table" then
        for _, portal in ipairs(runtime_scene.terrain.portals) do
            if type(portal.x) == "number" and type(portal.y) == "number" then
                -- 原始 portal 坐标是触发点，不保证在平台上；能落脚时改发 portal_stands 的站位点。
                local stands = type(terrain.portal_stands) == "function"
                    and terrain.portal_stands(graph, portal.x, portal.y) or {}
                local stand = stands[1]
                local stand_x, stand_y, stand_index = portal.x, portal.y, nil
                if stand then
                    stand_x, stand_index = stand.x, stand.index
                    stand_y = platform_height_at(graph.platforms and graph.platforms[stand_index], stand_x)
                        or portal.y
                else
                    -- 触发点可能悬在平台上空：放宽垂直窗口找最近可站立平台，落在平台上再作为目标。
                    local index = terrain.platform_at(graph, portal.x, portal.y, 200)
                    local platform = index and graph.platforms and graph.platforms[index]
                    if platform then
                        stand_index = index
                        local inset = math.min(3, (platform.right - platform.left) / 2)
                        stand_x = math.max(platform.left + inset, math.min(portal.x, platform.right - inset))
                        stand_y = platform_height_at(platform, stand_x)
                    end
                end
                if stand_index and stand_y then
                    local name = portal.name ~= nil and tostring(portal.name) or "#" .. tostring(portal.index)
                    local target = portal.target_name ~= nil and tostring(portal.target_name)
                        or (portal.target_map_id ~= nil and ("地图 " .. tostring(portal.target_map_id)) or "")
                    targets.portals[#targets.portals + 1] = {
                        kind = "portal",
                        index = tonumber(portal.index) and math.floor(tonumber(portal.index)) or nil,
                        name = name,
                        x = stand_x,
                        y = stand_y,
                        target_name = portal.target_name,
                        target_map_id = tonumber(portal.target_map_id),
                        label = target ~= "" and ("传送门 " .. name .. " → " .. target) or ("传送门 " .. name),
                    }
                end
            end
        end
    end
    -- 刷怪点仅补足可选类型；当前数量只统计本图不同的存活实例。
    local types, seen = {}, {}
    local function mob_type(mob)
        local id = math.tointeger(mob.template_id)
        if not id or id <= 0 or id > 2147483647 then return end
        local entry = types[id]
        if not entry then
            entry = {template_id = id, count = 0}
            types[id] = entry
            targets.mob_types[#targets.mob_types + 1] = entry
        end
        if not entry.name and type(mob.name) == "string" and mob.name ~= "" then entry.name = mob.name end
        return entry
    end
    local data = runtime_scene and runtime_scene.terrain
    if data and (not data.map_id or data.map_id == world.map_id) then
        for _, spawn in ipairs(data.monster_spawns or {}) do mob_type(spawn) end
    end
    if type(world.mobs) == "table" then
        for _, mob in ipairs(world.mobs) do
            local object_id = math.tointeger(mob.object_id)
            if object_id and object_id > 0 and not seen[object_id] and mob.active ~= false
                and (not mob.hp_percent or mob.hp_percent > 0) and type(mob.x) == "number" and type(mob.y) == "number" then
                seen[object_id] = true
                local entry = mob_type(mob)
                if entry then entry.count = entry.count + 1 end
                targets.mobs[#targets.mobs + 1] = {
                    kind = "mob",
                    object_id = object_id,
                    template_id = entry and entry.template_id,
                    x = mob.x,
                    y = mob.y,
                    hp_percent = tonumber(mob.hp_percent),
                    label = string.format("怪物 %d（x %.0f, y %.0f）", object_id, mob.x, mob.y),
                }
            end
        end
    end
    table.sort(targets.mob_types, function(a, b) return a.template_id < b.template_id end)
    local path = bot_root(context) .. "/targets.json"
    local file = io.open(path .. ".tmp", "w")
    if not file then return false end
    -- 只用于宿主选择列表，JSON 形状由本模块自己保证；失败不影响游戏动作。
    file:write('{"hunt_supported":true,"hunt_loadout_supported":true,"mob_filter_supported":true,"session_id":',
        json_string(context.tick.script_id or ""),
        ',"character_id":', tostring(world.character and world.character.id or 0), ',"map_id":', tostring(world.map_id),
        ',"scene_generation":', tostring(world.scene_generation), ',"platforms":[')
    for index, entry in ipairs(targets.platforms) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"platform","index":', tostring(entry.index),
            ',"left":', tostring(entry.left), ',"right":', tostring(entry.right),
            ',"y":', tostring(entry.y or 0), ',"center":', tostring(entry.center),
            ',"label":', json_string(entry.label), '}')
    end
    file:write('],"npcs":[')
    for index, entry in ipairs(targets.npcs) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"npc","name":', json_string(entry.name),
            ',"x":', tostring(entry.x), ',"y":', tostring(entry.y),
            ',"label":', json_string(entry.label), '}')
    end
    file:write('],"players":[')
    for index, entry in ipairs(targets.players) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"player","name":', json_string(entry.name))
        if entry.character_id then file:write(',"character_id":', ("%d"):format(entry.character_id)) end
        file:write(',"x":', tostring(entry.x), ',"y":', tostring(entry.y),
            ',"label":', json_string(entry.label), '}')
    end
    file:write(']')
    local character = world.character
    if world.monsters_complete and character and character.x and character.y then
        file:write(',"character_x":', tostring(character.x), ',"character_y":', tostring(character.y))
    end
    file:write(',"mob_types":[')
    for index, entry in ipairs(targets.mob_types) do
        if index > 1 then file:write(",") end
        file:write(io_module.encode(entry))
    end
    file:write('],"mobs":[')
    for index, entry in ipairs(targets.mobs) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"mob","object_id":', tostring(entry.object_id),
            ',"x":', tostring(entry.x), ',"y":', tostring(entry.y))
        if entry.template_id then file:write(',"template_id":', tostring(entry.template_id)) end
        if entry.hp_percent ~= nil then
            file:write(',"hp_percent":', tostring(entry.hp_percent))
        end
        file:write(',"label":', json_string(entry.label), '}')
    end
    file:write('],"portals":[')
    for index, entry in ipairs(targets.portals) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"portal"')
        if entry.index ~= nil then file:write(',"index":', string.format("%d", entry.index)) end
        file:write(',"name":', json_string(entry.name), ',"x":', tostring(entry.x),
            ',"y":', tostring(entry.y))
        if entry.target_map_id ~= nil then
            file:write(',"target_map_id":', tostring(entry.target_map_id))
        end
        if type(entry.target_name) == "string" then
            file:write(',"target_name":', json_string(entry.target_name))
        end
        file:write(',"label":', json_string(entry.label), '}')
    end
    file:write('],"skills":[')
    for index, entry in ipairs(targets.skills) do
        if index > 1 then file:write(",") end
        file:write('{"id":', string.format("%d", entry.id), ',"name":', json_string(entry.name),
            ',"level":', tostring(entry.level), ',"kind":', json_string(entry.kind))
        if entry.master_level ~= nil then
            file:write(',"master_level":', tostring(entry.master_level))
        end
        if entry.unavailable_reason then
            file:write(',"unavailable_reason":', json_string(entry.unavailable_reason))
        end
        file:write('}')
    end
    file:write(']')
    if shot then
        file:write(',"auto_skill_id":', tostring(shot.skill_id or 0))
    else
        file:write(',"combat_unavailable":', json_string(reason))
    end
    if loadout and loadout.area then
        file:write(',"auto_area_skill_id":', tostring(loadout.area.skill_id))
    end
    if not loadout and hunt_reason then file:write(',"hunt_unavailable":', json_string(hunt_reason)) end
    local request = state.active_request
    if state.hunt then
        local hunt = hunt_progress(context, state)
        local fact = state.sampling and context.shared.read("agent.hunt.combat")
        local recent = fact and fact.session_id == context.tick.script_id and fact.value
        if hunt.phase ~= "stopped" and not state.suspended and recent and recent.run_id == state.sampling.id
            and recent.request_id == (hunt.execution_id or hunt.request_id) then
            hunt.recent_combat = recent
        end
        file:write(',"hunt":', io_module.encode(hunt))
        hunt.recent_combat = nil -- 不经交接恢复上轮的观测。
    end
    if state.follow_report then file:write(',"follow":', io_module.encode(state.follow_report)) end
    if request and (request.kind == "combat" or (request.kind == "navigate" and request.avoid_damage == 1)) then
        local fact = context.shared.read(protocol.state_topic("combat"))
        local combat = fact and fact.value
        if combat and combat.request_id == request.request_id then
            local key = request.kind == "combat" and "combat" or "escort"
            file:write(',"', key, '":{"request_id":', json_string(request.request_id),
                ',"phase":', json_string(combat.phase), ',"reason":', json_string(combat.reason or ""),
                ',"skill_id":', tostring(combat.skill_id), ',"target_id":', tostring(combat.target_id),
                ',"attacks":', tostring(combat.attacks), ',"hits":', tostring(combat.hits))
            if request.mob_ids then file:write(',"mob_ids":', json_string(request.mob_ids)) end
            file:write('}')
        end
    end
    file:write('}\n')
    file:close()
    local renamed = os.rename(path .. ".tmp", path)
    if not renamed then
        -- Wine 下 os.rename 不覆盖已存在目标；先删旧文件再重试一次。
        os.remove(path)
        renamed = os.rename(path .. ".tmp", path)
    end
    if not renamed then return false end
    state.targets, state.observed_graph = targets, graph
    state.targets_at = now_of(context)
    state.targets_map, state.targets_generation = world.map_id, world.scene_generation
    return true
end

local function update_targets(context, state, world)
    if type(world) ~= "table" or world.ready ~= true then return end
    local same_scene = state.targets_map == world.map_id and state.targets_generation == world.scene_generation
    if same_scene and state.targets_at and now_of(context) - state.targets_at < 1 then return end
    local scene = context.scene
    local navigation = scene and scene.terrain and scene.terrain.navigation
    if type(navigation) ~= "table" then return end
    local graph = same_scene and state.observed_graph or terrain.build(navigation)
    if not graph then return end
    write_targets(context, state, world, graph)
end

local function find_target(state, move_kind, target)
    local targets = state.targets
    if type(targets) ~= "table" then return nil, "targets_unavailable" end
    if move_kind == "platform" then
        local index = tonumber(target)
        for _, entry in ipairs(targets.platforms or {}) do
            if entry.index == index then return entry end
        end
        return nil, "platform_not_found"
    end
    if move_kind == "portal" then
        if type(targets.portals) ~= "table" then return nil, "targets_unavailable" end
        local numeric = tonumber(target)
        for _, entry in ipairs(targets.portals) do
            if entry.name == target or (numeric ~= nil and entry.index == numeric) then
                return {kind = "portal", x = entry.x, y = entry.y, name = entry.name}
            end
        end
        return nil, "target_not_found"
    end
    local list = move_kind == "npc" and targets.npcs or move_kind == "player" and targets.players or nil
    if type(list) ~= "table" then return nil, "invalid_move_kind" end
    for _, entry in ipairs(list) do
        if entry.name == target or (entry.character_id and ("%d"):format(entry.character_id) == target) then return entry end
    end
    return nil, "target_not_found"
end

local function resolve_move(context, state, command)
    local move_kind = command.move_kind
    if move_kind == "map" then return nil, "cross_map_move_unavailable" end
    local world = context.game.world
    if not world.ready or not world.map_id then return nil, "world_unavailable" end
    if state.targets_map ~= world.map_id or state.targets_generation ~= world.scene_generation then
        return nil, "targets_unavailable"
    end
    return find_target(state, move_kind, command.target)
end

local function publish_request(context, state, request)
    state.active_request = request
    request.published_at = request.published_at or now_of(context)
    context.shared.publish(REQUEST_TOPIC, request, REQUEST_TTL_MS, "role")
end

local function reply_command(context, command)
    if command.sender then chat.receipt(context, command) else receipts.offer(context, command) end
end

local function reject_command(context, command, reason)
    command._ok, command._reason = false, tostring(reason or "rejected")
    reply_command(context, command)
    return false
end

local function accept_command(context, command)
    command._ok = true
    reply_command(context, command)
    return true
end

local function move_request(context, state, command, world)
    -- 移动需要先解析本图参照物，其余指令可以在处理完之后再写快照。
    context.tick.profile_mark("terrain")
    if state.targets_at ~= now_of(context) then state.targets_at = nil end
    update_targets(context, state, world)
    context.tick.profile_mark("poll")
    if not state.targets_at then return nil, "targets_unavailable" end
    local target, reason = resolve_move(context, state, command)
    if not target then return nil, reason end
    local request_id = command.id
    local request = {
        request_id = request_id,
        kind = "navigate",
        -- movement 只需要 point/platform；NPC/玩家在选择阶段已解析为坐标。
        target_kind = target.kind == "platform" and "platform" or "point",
        tolerance = target.kind == "platform" and 12 or 24,
        command_id = request_id,
        version = protocol.VERSION,
    }
    if target.kind == "platform" then
        request.platform = target.index
    else
        request.x, request.y = target.x, target.y
    end
    if tonumber(command.avoid_damage) == 1 then
        request.avoid_damage = 1
        request.map_id = state.targets_map
        for _, field in ipairs({"region_left", "region_top", "region_right", "region_bottom"}) do
            request[field] = tonumber(command[field])
        end
        request.skill_id = tonumber(command.skill_id)
        request.proximity_range = tonumber(command.proximity_range)
    end
    return request
end

local function combat_request(command, now, world)
    local mode = command.mode or "area_continuous"
    local request_id = command.id
    local epoch = now * 1000
    local request = {
        request_id = request_id,
        kind = "combat",
        character_id = world.character.id,
        mode = mode,
        mob_ids = command.mob_ids,
        selection_epoch = epoch,
        command_id = request_id,
        version = protocol.VERSION,
    }
    for _, field in ipairs({"region_left", "region_top", "region_right", "region_bottom"}) do
        request[field] = tonumber(command[field])
    end
    if type(command.object_ids) == "string" and command.object_ids ~= "" then
        request.object_ids = command.object_ids
    end
    request.skill_id = tonumber(command.skill_id)
    request.proximity_range = tonumber(command.proximity_range)
    if request.skill_id and request.proximity_range then request.range_policy = "proximity" end
    request.map_id = world.map_id
    local directive, reason = directives.resolve({}, request, world)
    if not directive then return nil, reason end
    if #directives.candidates(world, directive) == 0 then
        return nil, world.monsters_complete and "target_not_found" or "monsters_incomplete"
    end
    if not request.range_policy then
        local shot, why = skills.choose(world.character, world.inventory_info, request.skill_id)
        if not shot then
            command.unverified = skills.pending_weapon(world.character, world.inventory_info, nil, why)
                or skills.observation_pending(why) and why
            if not command.unverified then return nil, why end
        end
    end
    return request
end

local function finish_hunt(state, reason)
    state.hunt.phase, state.hunt.reason = "stopped", reason
    state.hunt.target_id, state.hunt.tactic = 0, nil
    state.targets_at = nil
    if state.active_request and state.active_request.kind == "hunt" then state.active_request = nil end
end

-- 目标由主控持有。暂停只交还执行权，不把当时的路径、目标怪或动作留给下一段。
local function ongoing(request)
    return request and (request.kind == "hunt" or request.kind == "follow" or request.mode == "area_continuous")
end

-- Web 与 pilot 按同一契约读取进度。未有可执行指令的阶段也要携带版本和计数。
local function hunt_segment(request, phase, reason)
    return {request_id = request.intent_id or request.request_id, execution_id = request.request_id,
        phase = phase, reason = reason, version = 0, map_id = request.map_id, target_id = 0, count = 0,
        attacks = 0, hits = 0, skill_id = request.skill_id or request.area_skill_id or 0,
        avoid_damage = request.avoid_damage, mob_ids = request.mob_ids}
end

local function suspend(state, request, reason)
    local wait = pool.offer(state.pool, "primary", pool.NORMAL, reason)
    wait.owner, wait.running = "continuation", false
    wait.request = request
    wait.supply = wait.supply or reason == "supply" or reason == "hunt_return" or reason == "restart"
    wait.revive = reason == "character_dead"
    state.suspended, state.active_request, state.targets_at = wait, nil, nil
    if request.kind == "follow" then
        if state.follow then follow.withdraw(state.follow) end
        state.follow = nil
        state.follow_report = {request_id = request.request_id, target = request.target, target_id = request.target_id,
            phase = "paused", reason = reason}
        return
    end
    if request.kind == "combat" then
        state.pending_moves[request.request_id] = nil
        return
    end
    state.hunt = hunt_segment(request, "paused", reason)
end

local function withdraw(context, state, reason)
    local wait = state.suspended
    if not wait then return end
    pool.remove(state.pool, wait.id)
    pool.remove(state.pool, "upkeep")
    pool.remove(state.pool, "settlement")
    pool.remove(state.pool, "return_trip")
    state.suspended = nil
    local request = wait.request
    if not reason then return request end
    if request.kind == "hunt" then finish_hunt(state, reason)
    elseif request.kind == "follow" then follow.stop(context, state, reason, request)
    else state.pending_moves[request.request_id] = {command_id = request.command_id, result_reason = reason} end
end

local function cancel_goal(context, state, request)
    if not request then return end
    state.cancel_seq = state.cancel_seq + 1
    context.shared.publish(CANCEL_TOPIC, {
        cancel_id = "cancel-" .. state.cancel_seq,
        request_id = request.request_id,
        version = protocol.VERSION,
    }, REQUEST_TTL_MS, "role")
end

local function discard_previous(state, job, reason)
    local previous = job.previous
    if previous and previous.kind ~= "hunt" and previous.kind ~= "follow" then
        state.pending_moves[previous.request_id] = {command_id = previous.command_id, result_reason = reason}
    end
    job.previous = nil
end

-- 停手优先于按地图接管。时空裂缝没有逐步检查点，换主控不能再验一次题或交一次票。
local function mark_party_quest(context, state, stopped)
    if not state.pq_guard then return end
    if stopped then
        state.pq_stopped = true
        pool.remove(state.pool, "party_quest")
    end
    if state.pq_marked then return end
    local f = io.open(bot_root(context) .. "/pq.stop", "w")
    if not f then return context.game.log("本局停手记录写入失败") end
    local ok = f:write(context.tick.script_id)
    state.pq_marked = f:close() and ok and true or false
    if not state.pq_marked then context.game.log("本局停手记录写入失败") end
end

local function cancel_active(context, state, reason, preserve_hunt)
    if state.lpq or state.kpq or reason == "cancelled" or reason == "superseded" then
        mark_party_quest(context, state, true)
    end
    if state.lpq then lpq.stop(context, state, reason) end
    if state.kpq or state.kpq_candidate and reason ~= "kpq_entered" then kpq.stop(context, state, reason) end
    if not preserve_hunt then withdraw(context, state, reason or "cancelled") end
    if state.maintenance and state.maintenance.pet.reason == "deferred" and reason ~= "restock" and reason ~= "pet_care" then
        state.maintenance.pet.reason, state.maintenance.report.pet = "cancelled", "cancelled"
    end
    if state.maintenance and state.maintenance.feeding then maintenance.cancel_feed(state.maintenance, context) end
    if state.maintenance and state.maintenance.job and not state.maintenance.job.interrupt then
        local job = state.maintenance.job
        if job.kind == "supply" then
            io_module.event(context, "agent/supply", {status = reason or "cancelled", request_id = job.id})
        elseif job.kind == "follow_travel" and job.previous then
            follow.stop(context, state, reason, job.previous)
        elseif job.id and job.kind ~= "gacha" then
            state.pending_moves[job.id] = {result_reason = reason or "cancelled"}
        end
        discard_previous(state, job, reason or "cancelled")
        maintenance.cancel(state.maintenance, context, reason)
    end
    local request = state.active_request
    if not request then return end
    if state.follow then
        cancel_goal(context, state, state.follow.leg)
        follow.stop(context, state, reason)
    else
        cancel_goal(context, state, request)
    end
    for request_id, pending in pairs(state.pending_moves) do
        pending.result_reason = tostring(reason or "cancelled")
    end
    if request.kind == "hunt" then finish_hunt(state, reason or "cancelled") end
    state.active_request = nil
end

local function publish_hunt(context, state, request, resume)
    request.intent_id = request.intent_id or request.request_id
    if resume then
        state.leg = (state.leg or 0) + 1
        request.request_id = context.tick.script_id .. "-hunt-" .. state.leg
        request.scene_generation, request.published_at = context.game.world.scene_generation, nil
    end
    state.hunt = hunt_segment(request, "starting")
    state.targets_at = nil
    publish_request(context, state, request)
end

local function hunt_request(context, state, command, world)
    if not world.scene_generation then return nil, "world_unavailable" end
    local c = world.character
    if not c.hp or not c.max_hp or c.max_hp <= 0 then return nil, "world_unavailable" end
    if c.hp <= 0 then return nil, "character_dead" end
    local request = {
        kind = "hunt", request_id = command.id, version = protocol.VERSION,
        map_id = world.map_id, scene_generation = world.scene_generation, character_id = c.id,
        mob_ids = command.mob_ids,
        skill_id = tonumber(command.skill_id), area_skill_id = tonumber(command.area_skill_id),
        avoid_damage = command.avoid_damage ~= "0",
    }
    -- 只校验本次请求，不把自动选中的技能固化到 Goal；补给和交接后仍用原始偏好重新选择。
    local loadout, why = hunt_effects.loadout(state, world, request, context.game.character, context.condition_catalog)
    if not loadout then
        command.unverified = skills.pending_weapon(c, world.inventory_info, nil, why) or skills.observation_pending(why) and why
        if command.unverified then return request end
        local stop = skills.stop_reason(bot_root(context), why)
        if stop or (request.skill_id or request.area_skill_id) and not skills.temporary[why] then
            return nil, stop or why
        end
    end
    return request
end

local function matches_stop(state, command, status, latest)
    local waiting = latest or state.pending_command
    if waiting then
        return waiting.id == command.if_request_id and (waiting.kind == "hunt" or waiting.kind == "move"
            or waiting.kind == "combat")
    end
    if state.kpq or state.lpq then return false end
    local intent = state.suspended and state.suspended.request or state.active_request
    if intent and intent.kind == "hunt" then return state.hunt.request_id == command.if_request_id end
    if state.suspended then return intent.command_id == command.if_request_id end
    if state.profession.refuge then return false end
    local worker, request = state.maintenance, state.active_request
    if worker and worker.handoff then return false end
    if worker and worker.job then
        -- 只认地图移动本身，不认补给等任务暂存的 previous 或内部路线子段。
        local job = worker.job
        return job.kind == "move" and job.id == command.if_request_id and not job.previous
            and (not request or request.maintenance and request.command_id == job.id)
    end
    if not request or request.maintenance then return false end
    -- 移动和战斗在补给后换调度号，但操作服务仍在等待原命令的回执。
    if request.command_id ~= command.if_request_id then return false end
    local pending = state.pending_moves[request.request_id]
    return (request.kind == "navigate" or request.kind == "combat") and pending and pending.result_reason == nil
        and not (status and (status.state == "done" or status.state == "failed" or status.state == "cancelled"))
end

local function stopping(command)
    return command and (command.kind == "stop" or command.kind == "stay")
end

local function handle_cancel(context, state, command, withdrawn)
    local target = command.if_request_id
    if withdrawn then
        -- 同拍的换目标再撤销等价于连续两拍；不派发中间目标，也不恢复被它替换的任务。
        cancel_active(context, state, "superseded")
        reject_command(context, withdrawn, "cancelled")
    elseif target and state.pending_command then
        reject_command(context, state.pending_command, "cancelled")
    elseif target and state.suspended then
        cancel_active(context, state, "cancelled")
    elseif target then
        -- 定向停止只收尾匹配的请求，不撤销并行喂食，也不改写其他尚未落盘的终态。
        local request = state.active_request
        cancel_goal(context, state, request)
        if state.maintenance and state.maintenance.job then
            maintenance.cancel(state.maintenance, context)
            state.pending_moves[target] = {result_reason = "cancelled"}
        elseif request.kind == "hunt" then
            finish_hunt(state, "cancelled")
        else
            state.pending_moves[request.request_id].result_reason = "cancelled"
        end
        state.active_request = nil
    else
        cancel_active(context, state, "cancelled")
        if state.lpq_entry then state.lpq_entry.cancelled = true end
    end
    if state.maintenance then state.maintenance.suppress = true end
    if state.profession.refuge then
        state.profession.refuge, state.profession.landing = nil, nil
        state.profession.resume_at = now_of(context) + defaults.idle_refuge_delay
    end
    state.idle_epoch = command.id -- 已在待机途中再次停止，也要撤销移动并重新计时。
    accept_command(context, command)
end

local function hunt_executor_missing(state)
    for _, spec in ipairs(SESSIONS) do
        local entry = state.sessions[spec.id]
        if entry and entry.disabled_at then return true end
    end
    return false
end

local function supervise(context, state, world, now)
    step_sessions(context, state, now)
    -- 监督晚于本拍收件和维护续启；一旦熔断，立即撤回本拍授权并刷新快照。
    local request = state.active_request
    if request and request.kind == "hunt" and hunt_executor_missing(state) then
        cancel_goal(context, state, request)
        finish_hunt(state, "executor_missing")
        update_targets(context, state, world)
    end
end

-- 同一规则用于新指令、运行中的目标和交接时暂存的目标。维护子段由原 job 判断授权。
local function disabled_reason(root, command, state)
    local kind = command.kind
    if kind == "hunt" or kind == "combat" or tonumber(command.avoid_damage) == 1 then
        if not config.enabled(root, "hunt") then return "hunt_disabled" end
        if kind == "hunt" and hunt_executor_missing(state) then return "executor_missing" end
    elseif kind == "revive" and not config.enabled(root, "revive") then
        return "revive_disabled"
    elseif kind == "supply" and not config.enabled(root, "restock") then
        return "restock_disabled"
    elseif kind == "follow" and not config.enabled(root, "party") then
        return "party_disabled"
    end
    if kind == "move" and command.move_kind == "map" and not config.enabled(root, "travel") then
        return "travel_disabled"
    end
end

local function handle_command(context, state, command, now, request)
    if command.kind == "revive" then
        local actor, plan = context.game.character, state.condition
        if actor.id ~= plan.actor or not context.game.world.ready or actor.hp == nil then
            return reject_command(context, command, "character_unavailable")
        end
        if actor.hp ~= 0 then return reject_command(context, command, "character_alive") end
        if plan.failed and not plan.revive_retryable then return reject_command(context, command, plan.failed) end
        if plan.death and plan.death.command then return reject_command(context, command, "revive_busy") end
        plan.death = plan.death or {kind = "revive", priority = 0, character_id = actor.id}
        plan.failed, plan.revive_retryable = nil, nil
        plan.death.command = command -- 等同一笔自动或手动复活的实际结果，再写回执。
        return
    end
    if command.kind == "status" then return accept_command(context, command) end
    if command.kind == "kpq" then
        cancel_active(context, state, "superseded")
        kpq.begin(context, state, nil, true)
        return accept_command(context, command)
    end
    if command.kind == "lpq" then
        cancel_active(context, state, "superseded")
        lpq.begin(context, state, request)
        return accept_command(context, command)
    end
    if command.kind == "follow" then
        local request = {kind = "follow", request_id = command.id, character_id = context.game.character.id,
            target = command.target, sender = command.sender}
        if state.kpq and kpq.at_exit(context) then
            -- 内拉可能已打开，换目标不重开对话。
            state.kpq.after_exit = request
            return accept_command(context, command)
        end
        local worker = state.maintenance
        local job = worker and worker.job
        if job and job.kind == "pet" and job.login_pet then
            -- 召唤先完成，只替换之后要跟随的对象，不撤掉原宠避险或未结算的回执。
            withdraw(context, state, "superseded")
            suspend(state, request, "pet")
            job.previous = request
        else
            local previous = job and job.previous or state.active_request
            request.login_pet = previous and previous.login_pet
            cancel_active(context, state, "superseded")
            if request.login_pet then worker.pet.reason, worker.report.pet = "deferred", "deferred" end
            follow.start(context, state, request)
        end
        return accept_command(context, command)
    end
    if command.kind == "gacha" then
        cancel_active(context, state, "superseded")
        state.profession.refuge, state.profession.landing = nil, nil
        -- 在客户端服务结束等待前停止发起下一张，已经发出的单券仍按实际结果结算。
        state.maintenance.job = {kind = "gacha", id = command.id, count = command.count, pool = command.pool,
            drawn = 0, expires_ms = command.created_ms + 28 * 60 * 1000}
        return accept_command(context, command)
    end
    if command.kind == "supply" or (command.kind == "move" and command.move_kind == "map") then
        local worker = state.maintenance
        if command.kind == "supply" then
            local job = worker.job
            if command.sender and not chat.request(context, "supply", command) then
                return reject_command(context, command, "supply_slot_unavailable")
            end
            -- 同店接管保留在途订单，不继承原目标的返程。已返程或正在询价则按新请求重算路线。
            if job and job.kind == "supply" and not job.returning and not worker.query then
                if job.id then
                    io_module.event(context, "agent/supply", {status = "superseded", request_id = job.id})
                end
                discard_previous(state, job, "superseded")
                withdraw(context, state, "superseded")
                job.origin, job.return_fare, job.quoted_here, job.direct_town = nil, nil, nil, nil
                job.id, job.manual_only, job.auto = command.id, nil, false
                return accept_command(context, command)
            end
        end
        cancel_active(context, state, "superseded")
        state.profession.refuge, state.profession.landing = nil, nil
        maintenance.start(worker, command.kind, command.id, tonumber(command.target))
        return accept_command(context, command)
    end
    cancel_active(context, state, "superseded")
    if request.kind == "hunt" then
        publish_hunt(context, state, request)
    else
        publish_request(context, state, request)
        state.pending_moves[command.id] = {command = command, started_at = now}
    end
    accept_command(context, command)
end

-- 选出最新指令前先核对身份和可见目标。缺图时只暂存，恢复后用新观察重新解析。
local function prepare_command(context, state, command, now, world, ready)
    if command.session_id and command.session_id ~= context.tick.script_id
        and (command.session_id ~= context.handoff_from or not command.character_id or command.ttl == 0) then
        return nil, "session_changed"
    end
    if command.character_id and tonumber(command.character_id) ~= state.condition.actor
        or ready and world.character.id ~= state.condition.actor then return nil, "character_changed" end
    local root, kind = bot_root(context), command.kind
    if command.sender and not config.enabled(root, "chat") then return nil, "chat_disabled" end
    local reason = disabled_reason(root, command, state)
    if reason then return nil, reason end
    if kind == "status" or kind == "revive" or kind == "stay" or kind == "stop" then return end
    if state.condition.dead then return nil, "character_dead" end
    if state.pq_guard then
        reason = kpq.exit_reason(context, command, state.pq_guard)
        if reason then return nil, reason end
    end
    if kind == "follow" then
        reason = follow.validate(context, command.target)
        if ready or reason ~= "character_unavailable" then return nil, reason end
        command.unverified = "world_unavailable"
    elseif kind == "gacha" then
        if not state.maintenance then return nil, "agent_maintenance_unavailable" end
        if not ready then return nil, "world_unavailable" end
        if state.pq_guard then return nil, state.pq_guard end
        if state.recovery or state.rewards.window_blocked then return nil, "window_blocked" end
        if not command.created_ms or os.time() * 1000 >= command.created_ms + 30000 then return nil, "expired" end
        local pending, err = require("lib.profession.growth_receipt").load(root .. "/agent-gacha.receipt.lua")
        if pending or err then return nil, "gacha_unconfirmed" end
    elseif kind == "supply" or command.move_kind == "map" then
        if not state.maintenance then return nil, "agent_maintenance_unavailable" end
        if kind == "supply" and not maintenance.can_supply(state.maintenance) then
            return nil, "supply_catalog_unavailable"
        end
    elseif not ready then
        -- 只有本图移动、狩猎、战斗和副本报名还需要现场验证。
        command.unverified = "world_unavailable"
    else
        command.unverified = nil
        if command.map_id and tonumber(command.map_id) ~= world.map_id then return nil, "map_changed" end
        if command.scene_generation and tonumber(command.scene_generation) ~= world.scene_generation then
            return nil, "scene_changed"
        end
        if kind == "move" then return move_request(context, state, command, world) end
        if kind == "hunt" then return hunt_request(context, state, command, world) end
        if kind == "combat" then return combat_request(command, now, world) end
        if kind == "kpq" then return nil, kpq.signup(context, state) end
        if kind == "lpq" then return lpq.signup(context, state) end
    end
end

local function poll_commands(context, state, now, status, world)
    local commands, resumed = io_module.poll(context, now, state.resume_id)
    state.resume_id = nil
    if resumed then state.pending_command, context.state.pending_command_id = resumed, resumed.id end
    chat.poll(context, state, commands)
    local ready = world.ready and world.character and world.character.id and world.map_id
    local worker = state.maintenance
    local job = worker and worker.job
    local shopping = job and job.kind == "supply" and (worker.shop_identity or maintenance.trading(worker) or job.interrupt
        or worker.receipt and worker.receipt.operation.kind:match("^shop_"))
    local blocked = not ready or state.rewards.window_blocked or state.recovery
    local pending = state.pending_command
    local targeted = {}
    local latest, request
    for _, command in ipairs(commands) do
        local candidate, invalid
        -- 报名只对当前大厅的原队生效。不能等窗口或交易解除后替另一支队伍重新报名。
        if command._ok and command.kind == "gacha" and rewards.window_open(context.game) then
            invalid = "window_blocked"
        elseif command._ok and command.kind == "lpq" and (rewards.window_open(context.game) or blocked or shopping or job and job.interrupt) then
            invalid = "busy"
        elseif command._ok then
            candidate, invalid = prepare_command(context, state, command, now, world, ready)
        end
        if not command._ok then
            if not command._skip_receipt then receipts.offer(context, command) end
        elseif invalid then
            reject_command(context, command, command.if_request_id and "target_changed" or invalid)
        elseif command.if_request_id then
            targeted[#targeted + 1] = command
        elseif command.kind == "status" or command.kind == "revive" then
            handle_command(context, state, command, now)
        elseif command.created_ms and state.last_command_ms and command.created_ms < state.last_command_ms then
            reject_command(context, command, "superseded")
        elseif command.unverified and (pending and not pending.unverified or latest and not latest.unverified
            or state.active_request or state.suspended or job) then
            reject_command(context, command, command.unverified)
        elseif latest and latest.unverified and not command.unverified then
            reject_command(context, latest, latest.unverified)
            latest, request = command, candidate
        elseif not latest or (command.created_ms or 0) >= (latest.created_ms or 0) then
            if latest then reject_command(context, latest, "superseded") end
            latest, request = command, candidate
        else
            reject_command(context, command, "superseded")
        end
    end
    -- 过场或交接期间请求和撤销会一起到达，槽位顺序不代表投递顺序。
    local cancel, withdrawn
    for _, command in ipairs(targeted) do
        if not matches_stop(state, command, status, latest) then
            reject_command(context, command, "target_changed")
        elseif not cancel or (command.created_ms or 0) >= (cancel.created_ms or 0) then
            if cancel then reject_command(context, cancel, "superseded") end
            cancel = command
        else
            reject_command(context, command, "superseded")
        end
    end
    if cancel then withdrawn, latest = latest, cancel end
    if not latest then
        if not pending or blocked or shopping then return end
        latest = pending
        local reason
        request, reason = prepare_command(context, state, latest, now, world, ready)
        if reason then
            state.pending_command, context.state.pending_command_id = nil, nil
            context.state.force_publish = true
            return reject_command(context, latest, reason)
        end
    elseif pending and (withdrawn or not cancel) then
        reject_command(context, pending, "superseded")
    end
    local stop = stopping(latest)
    if shopping and latest.kind ~= "supply" and not job.interrupt then
        -- 交易仍由原会话核对；只撤后续订单和原目标，不能中途撤槽或遗失收据。
        job.interrupt = stop and "cancelled" or "superseded"
        discard_previous(state, job, job.interrupt)
    end
    local paused_goal = ready and state.recovery and state.recovery.can_close and not state.rewards.window_blocked
        and (latest.kind == "follow" or latest.kind == "hunt")
    if withdrawn then state.last_command_ms = withdrawn.created_ms
    elseif not cancel then state.last_command_ms = latest.created_ms end
    -- 停止作业按 done 确认放键。先停掉后续动作，原生交易核单撤槽后才能确认待命。
    local wait_trade = stop and not latest.sender and worker and maintenance.trading(worker)
    if wait_trade or not stop and (blocked and not paused_goal or job and job.interrupt) then
        cancel_active(context, state, stop and "cancelled" or "superseded")
        state.profession.refuge, state.profession.landing = nil, nil
        state.pending_command, context.state.pending_command_id = latest, latest.id
        context.state.force_publish = true
    else
        if stop then handle_cancel(context, state, latest, withdrawn)
        else handle_command(context, state, latest, now, request) end
        state.pending_command, context.state.pending_command_id = nil, nil
        if pending then context.state.force_publish = true end
    end
end

local function read_status(context, state)
    local fact = context.shared.read(STATUS_TOPIC)
    local value = fact and type(fact.value) == "table" and fact.value or nil
    local request = state.active_request
    if state.follow then request = state.follow.leg end
    if not request then return value end
    local scheduler = state.sessions["agent:scheduler"]
    local id = scheduler and scheduler.session_id
    if value and value.request_id == request.request_id and (not fact.session_id or fact.session_id == id) then
        return value
    end
    -- 只读本主控当前调度会话已提交的终态，不能用超限回调的 return_reason 或旧请求收尾。
    local session = id and context.tick.session_status(id)
    local result = session and session.accepted_return_reason
    if type(result) == "table" and result.request_id == request.request_id
        and (result.state == "done" or result.state == "cancelled" or result.state == "failed") then return result end
end

local function finish_pending(context, state, status)
    if type(status) ~= "table" or type(status.request_id) ~= "string" then return end
    if state.active_request and state.active_request.kind == "hunt" and state.active_request.request_id == status.request_id
        and (status.state == "failed" or status.state == "cancelled" or status.state == "done") then
        finish_hunt(state, status.reason or status.state)
        return
    end
    local pending = state.pending_moves[status.request_id]
    if not pending then return end
    local goal_state = status.state
    local reason = status.reason
    if pending.result_reason == nil then
        if goal_state == "done" then
            pending.result_reason = false
        elseif goal_state == "failed" or goal_state == "cancelled" then
            pending.result_reason = tostring(reason or goal_state)
        else
            return
        end
    end
    if not io_module.move_result(context, pending.command_id or status.request_id, pending.result_reason or nil) then return end
    state.pending_moves[status.request_id] = nil
    if state.active_request and state.active_request.request_id == status.request_id then
        state.active_request = nil
    end
end

local function publish_active_request(context, state)
    -- 显式待命覆盖旧请求；不能把主控掉线、事实过期或单独运行的调度器当作待命。
    -- 等待路线、用卷和商店交接期间不是待机，不能再启动避险移动。
    local worker = state.maintenance
    if worker and worker.job then maintenance.reconcile(worker, context, state.suspended) end
    if state.kpq or state.lpq then
        local goal = pool.offer(state.pool, "party_quest", pool.URGENT)
        goal.running, goal.kind = true, state.kpq and "kpq" or "lpq"
        goal.request = {map_id = context.game.world.map_id}
    end
    if not state.suspended and ongoing(state.active_request) then
        local goal = pool.offer(state.pool, "primary", pool.NORMAL)
        goal.request, goal.running = state.active_request, true
    elseif not state.suspended then
        pool.remove(state.pool, "primary")
    end
    local refuge = config.enabled(bot_root(context), "refuge")
    local request = state.profession.refuge or state.active_request
    if not request and refuge and worker and worker.pet_window and maintenance.allowed(worker) then
        request = worker.pet_window.request
    end
    if (state.rewards.window_blocked or state.recovery) and not (state.recovery and state.recovery.executor)
        or state.kpq or state.lpq or state.pending_command
        or state.suspended and not request then
        request = {kind = "maintenance"}
    elseif not request then
        request = refuge and not state.pq_guard and not (worker and worker.job)
            and {kind = "idle", epoch = state.idle_epoch or context.tick.script_id} or {kind = "maintenance"}
    end
    if request.kind == "follow" then request = state.follow.leg or {kind = "maintenance"} end
    -- 任务正文可能接近共享值上限，监督身份另发；只有同一主控可以更新这张表。
    local sessions = state.sessions
    local scheduler, movement, combat = sessions["agent:scheduler"], sessions["agent:movement"], sessions["agent:combat"]
    if scheduler and scheduler.session_id then
        local intent = state.suspended and state.suspended.request or state.active_request
        context.shared.publish(protocol.WORKERS_TOPIC, {scheduler = scheduler.session_id, condition_catalog = context.condition_catalog,
            intent_id = ongoing(intent) and (intent.intent_id or intent.command_id or intent.request_id) or nil,
            movement = movement and movement.session_id, combat = combat and combat.session_id}, REQUEST_TTL_MS, "role")
    end
    context.shared.publish(REQUEST_TOPIC, request, REQUEST_TTL_MS, "role")
end

local function handle_maintenance(context, state, result)
    if not result then return end
    local worker = state.maintenance
    if result.kind == "move" then
        local child = result.request
        state.leg = (state.leg or 0) + 1
        child.command_id = worker.job.id or "supply"
        child.maintenance = true
        child.request_id = context.tick.script_id .. "-leg-" .. state.leg
        child.kind, child.version = "navigate", protocol.VERSION
        publish_request(context, state, child)
    elseif result.kind == "start_supply" or result.kind == "start_care"
        or result.kind == "start_wear" or result.kind == "start_pet" then
        local previous = state.active_request
        if ongoing(previous) then
            suspend(state, previous, result.kind == "start_supply" and "supply" or "pet_care")
        elseif previous then
            state.pending_moves[previous.request_id] = nil
            cancel_active(context, state, result.kind == "start_supply" and "restock" or "pet_care")
        end
        if result.kind == "start_wear" or result.kind == "start_pet" then
            worker.job, worker.pet_window = result.job, result.window
        elseif result.kind == "start_care" then
            worker.job = {kind = "potion", auto = true, request = result.request}
        else
            maintenance.start(worker, "supply", nil, nil, previous and context.game.world.map_id)
            worker.job.manual_only = result.manual_only
        end
        if not state.suspended or previous and previous.kind == "follow" and worker.job.login_pet then
            worker.job.previous = previous
        end
    elseif result.kind == "finish" then
        state.active_request = nil
        if result.id then
            local pending = {result_reason = false}
            if not result.ok or result.status == "partial_safe" then pending.result_reason = result.status end
            state.pending_moves[result.id] = pending
        end
        local previous = result.previous
        if state.suspended then
            -- 本次维护的结果只影响下一步选择，不能决定长期目标的生死。
            local wait = state.suspended
            wait.uncertain, wait.no_teleport = result.blocked, result.no_teleport
            wait.waiting_equip = result.waiting_equip
            wait.blocked, wait.checked = nil, nil
            wait.retry_at = not result.ok and now_of(context) + 5 or nil
            if wait.request.kind == "hunt" then state.hunt.reason = result.status end
            state.targets_at = nil
        elseif previous and previous.kind == "follow" then
            if result.ok and previous.character_id == context.game.character.id then
                follow.start(context, state, previous)
            else
                follow.stop(context, state, result.status or "character_changed", previous)
                chat.follow_failed(context, previous, result.status or "character_changed")
            end
        elseif previous and previous.kind == "hunt" then
            local world, actor = context.game.world, context.game.character
            if result.ok and previous.map_id == world.map_id and previous.character_id == actor.id
                and actor.hp and actor.hp > 0 then
                publish_hunt(context, state, previous, true)
            end
        elseif previous then
            if result.ok and previous.mode ~= "objects" then
                -- 外部回执仍属于原命令，调度器必须看到新的请求，不能吃到旧取消回执。
                state.leg = (state.leg or 0) + 1
                previous.request_id = context.tick.script_id .. "-resume-" .. state.leg
                previous.published_at = nil
                state.pending_moves[previous.request_id] = {command_id = previous.command_id}
                publish_request(context, state, previous)
            else
                state.pending_moves[previous.request_id] = {command_id = previous.command_id,
                    result_reason = result.ok and "target_changed" or result.status}
            end
        end
    end
end

function M.new()
    return {
        sessions = {},
        pool = pool.new(),
        order = {},
        pending_moves = {},
        active_request = nil,
        cancel_seq = 0,
    }
end

-- 已有采样轮次仍交回原模块处理停用和收尾。
local function sample(context, state, world, paused, ending)
    if not sampling or (not state.sampling and not (state.active_request and state.active_request.kind == "hunt")) then
        return
    end
    context.tick.profile_mark("metrics")
    sampling.step(context, state, world, paused, ending)
end

function M.step(context, state)
    if type(context) ~= "table" or type(context.state) ~= "table" then return false, "invalid_context" end
    context.state.bot_root = context.state.bot_root or "/work/bot"
    local mark = context.tick.profile_mark
    -- 在认领邮箱和恢复交接之前按配置预载，避免在 .processing 与业务回执之间首次读模块。
    if not directives and config.enabled(context.state.bot_root, "hunt") then
        mark("hunt")
        directives, hunt_effects = require("lib.combat.directive"), require("lib.combat.hunt_effects")
    end
    if not sampling and config.enabled(context.state.bot_root, "metrics") then
        mark("metrics")
        sampling = require("lib.hunt.sampling")
    end
    mark("world")
    local now = now_of(context)
    local world = world_module.observe(context)
    mark("resident")
    local idle = context.handoff_idle
    if not state.profession then
        local plan = growth.start(context, world)
        state.profession = plan
        state.rewards = rewards.start(context, world)
        if idle == "teleport" and context.stopped_follow then
            chat.follow_failed(context, context.stopped_follow, "teleport_handoff_failed")
        end
        -- 交接空档的停止不会再启动旧动作，但原移动、战斗命令还在等待各自的终态。
        local cancelled = state.rewards.cancelled
        if cancelled and cancelled.kind ~= "hunt" and cancelled.kind ~= "follow" then
            state.pending_moves[cancelled.request_id] = {command_id = cancelled.command_id, result_reason = "cancelled"}
        end
        if state.rewards.resume then plan = state.rewards end
        if plan.resume and not idle then
            state.active_request = plan.resume
            if plan.suspended then
                suspend(state, plan.resume, "resume")
                local wait = state.suspended
                wait.supply, wait.revive, wait.no_teleport = plan.suspended.supply, plan.suspended.revive, plan.suspended.no_teleport
            elseif plan.resume.kind == "hunt" then
                state.hunt = plan.hunt
            elseif plan.resume.kind == "follow" then
                follow.start(context, state, plan.resume)
            else
                state.pending_moves[plan.resume.request_id] = {started_at = now, command_id = plan.resume.command_id}
            end
        end
    end
    if context.agent_maintenance and not state.maintenance then
        state.maintenance = maintenance.new(context)
        local receipt = state.maintenance.receipt
        -- 直接自动后继只收一次。先挂起，再由本拍收件、交易核销、库存与返程判断能否重新执行。
        local restart = context.restart_hunt
        if restart and not idle and not receipt and restart.management == config.revision(bot_root(context)) then
            suspend(state, {
                kind = "hunt", version = protocol.VERSION, request_id = restart.request_id,
                character_id = restart.character_id, map_id = restart.map_id,
                skill_id = restart.skill_id, area_skill_id = restart.area_skill_id,
                mob_ids = restart.mob_ids, avoid_damage = restart.avoid_damage,
            }, "restart")
        end
        -- previous 只作为同一轮主控跨 GUI 交接的载体，不能让单次维护持有目标的生命周期。
        local resumed = state.maintenance.job
        if resumed and ongoing(resumed.previous) and not idle then
            suspend(state, resumed.previous, resumed.kind)
            if not resumed.login_pet and resumed.kind ~= "follow_travel" then resumed.previous = nil end
        end
        local intake = idle == "shop_close" and context.handoff_intake
        if receipt and receipt.operation.kind == "shop_close" and context.handoff_from
            and receipt.previous_session == context.handoff_from and receipt.character_id == world.character.id then
            intake = receipt.resume
        end
        if intake and context.handoff_from then
            state.resume_id, state.pending_command = intake.pending_id, intake.pending_chat
            state.last_command_ms = intake.last_command_ms
            context.state.pending_command_id = intake.pending_chat and intake.pending_chat.id
            intake.pending_id, intake.pending_chat, intake.last_command_ms = nil, nil, nil
        end
        state.maintenance.report.handoff_idle = idle
        local reason = state.rewards.pet_reason or state.profession.pet_reason
        if reason then state.maintenance.pet.done, state.maintenance.pet.reason = true, reason end
    end
    local worker, actor = state.maintenance, world.character
    local root = bot_root(context)
    local active = state.active_request
    local disabled = active and disabled_reason(root, active, state)
    if state.follow and state.follow.leg and state.follow.leg.target_kind == "crossing"
        and not config.enabled(root, "travel") then disabled = "travel_disabled" end
    if disabled and state.follow then chat.follow_failed(context, active, disabled) end
    if disabled then cancel_active(context, state, disabled) end
    local job = worker and worker.job
    if job and job.previous and not state.suspended then
        local previous = job.previous
        local reason = disabled_reason(root, previous, state)
        if reason then
            if job.kind == "follow_travel" then
                chat.follow_failed(context, previous, reason)
                follow.stop(context, state, reason, previous)
            end
            job.previous = nil
            if previous.command_id then
                state.pending_moves[previous.request_id] = {command_id = previous.command_id, result_reason = reason}
            end
        end
    end
    if worker and worker.child and not maintenance.allowed(worker) then
        cancel_goal(context, state, worker.child)
        state.active_request = nil
    end
    if state.suspended then
        local intent = state.suspended.request
        local reason = disabled_reason(root, intent, state)
        if world.ready and actor and actor.id and actor.id ~= intent.character_id then reason = "character_changed" end
        if state.suspended.revive and not config.enabled(root, "return_trip") then reason = "character_dead" end
        if reason then
            if intent.kind == "follow" then chat.follow_failed(context, intent, reason) end
            if job then job.previous = nil end
            withdraw(context, state, reason)
        end
    end
    if state.profession.refuge and (not config.enabled(root, "refuge") or not config.enabled(root, "advance")) then
        state.profession.refuge, state.profession.landing = nil, nil
    end
    state.condition = state.condition or condition.new(context, worker, state.profession.character_id)
    local plan = state.condition
    local status = read_status(context, state)
    local dead = world.ready and actor and actor.id == plan.actor and actor.hp == 0
    if not plan.dead and dead then
        -- 调度器可能先看到了死亡。维护暂时占槽时，原狩猎同样需要等待复活。
        if status and not (status.state == "failed" and status.reason == "character_dead") then
            finish_pending(context, state, status)
        end
        local previous = state.suspended and state.suspended.request or state.active_request
        local recover = not idle and previous and previous.kind == "hunt" and config.enabled(root, "revive")
            and config.enabled(root, "return_trip")
        if recover and state.active_request == previous then state.active_request = nil end
        cancel_active(context, state, "character_dead", recover)
        state.profession.refuge, state.profession.landing = nil, nil
        plan.dead = true
        condition.withdraw(plan, context)
        plan.pending, plan.item_pool = nil, pool.new()
        if recover then
            suspend(state, previous, "character_dead")
            state.suspended.checked = nil
        end
    end
    -- 死亡后才开启复活时，只允许新建未派发过的请求，不重试结果不明的事务或找回旧目标。
    if dead and not plan.death and (not plan.failed or plan.failed == "revive_disabled")
        and config.enabled(root, "revive") then
        plan.failed = nil
        plan.death = {kind = "revive", priority = 0, character_id = actor.id}
    end
    local reward, window = state.rewards, state.rewards.check_window
    -- 传送失败没有恢复收据；两种故障待命都要防止残窗或迟到的脚本中心被当成空闲现场。
    local shop = context.game.shop
    local foreign_shop = shop and shop.open and not (worker and (worker.shop_identity or worker.receipt))
    if window or reward.window_blocked or foreign_shop or not worker and not state.kpq and not state.lpq and rewards.window_open(context.game)
        or (idle and not state.active_request and not job) then
        if window and reward.resume and state.active_request == reward.resume and world.ready and actor
            and (world.map_id ~= window.map or world.scene_generation ~= window.generation
            or actor.id ~= reward.character_id) then
            cancel_active(context, state, "reward_scene_changed")
        end
        local dialog_blocked = not worker and rewards.window_open(context.game)
        if not plan.dead and (not world.ready or not actor or foreign_shop or dialog_blocked) then
            reward.window_blocked = true
            context.state.rewards_report = {status = "waiting", reason = "window_blocked", handoff_idle = idle,
                last = reward.history and reward.history.last}
        elseif window or reward.window_blocked then
            reward.check_window, reward.window_blocked, state.targets_at = nil, nil, nil
        end
    end
    -- 对话期间可能换图。跟随会重新找人，跨图子段自行核实落点；本图点位和战斗目标不能沿用。
    if state.recovery and active and active == state.active_request and active.kind ~= "follow" and not active.maintenance
        and world.ready and world.scene_generation ~= (active.scene_generation or state.recovery.origin) then
        cancel_active(context, state, "scene_changed")
    end
    -- 在旧地图的狩猎终态或跟随找人逻辑之前暂存目标；随后照常收件，新命令可当拍撤销。
    local entered, previous_worker = kpq.entered(context, state, world)
    local tower = lpq.entered(context, state, world)
    state.pq_guard = state.kpq_inside and "kpq_exit_forbidden" or state.lpq_inside and "lpq_exit_forbidden" or nil
    if world.ready and world.map_id then
        if not state.pq_checked then
            state.pq_checked = true
            local f = io.open(root .. "/pq.stop", "r")
            if f then
                local owner = f:read(33)
                f:close()
                if owner and #owner == 32 and context.tick.session_status(owner) then
                    state.pq_stopped, state.pq_marked = true, true
                else
                    os.remove(root .. "/pq.stop")
                end
            end
        end
        if not state.pq_guard then
            if state.pq_marked then os.remove(root .. "/pq.stop") end
            state.pq_stopped, state.pq_marked = nil, nil
        elseif state.pq_stopped then
            mark_party_quest(context, state, true)
        end
    end
    -- 入池不需要先拿到执行槽。在途工作流仍有自己的目标，依赖它的关卡只排队。
    local candidate
    if (entered or tower) and not state.pq_stopped then
        local prior = worker and worker.job and maintenance.reconcile(worker, context, state.suspended)
        local blocked = plan.dead and "character_dead" or reward.window_blocked and "window_blocked"
            or worker and worker.feeding and "feeding"
            or active and active.kind ~= "hunt" and active.kind ~= "follow" and "activity_busy"
        if not state.pool.goals.party_quest then
            -- 场外候选已不能派发，不能让旧图的优先级挡住本关。出场后由各需求重新观察。
            for _, goal in pairs(state.pool.goals) do
                if not goal.running and not goal.blocked then goal.blocked = state.pq_guard end
            end
            context.state.force_publish = true
        end
        candidate = pool.offer(state.pool, "party_quest", pool.URGENT, blocked, prior and prior.id)
        candidate.kind, candidate.request = tower and "lpq" or "kpq", {map_id = world.map_id}
    elseif not state.kpq and not state.lpq and world.ready then
        pool.remove(state.pool, "party_quest")
    end
    if candidate and pool.first(state.pool) == candidate then
        local previous = state.active_request
        cancel_active(context, state, tower and "lpq_entered" or "kpq_entered")
        if tower then lpq.begin(context, state, tower)
        else kpq.begin(context, state, previous, false, previous_worker) end
        status = nil
    end
    -- 未接管也要撤下场外路线。先处理旧任务，再照常收件，允许停止或换成本图目标。
    if state.pq_guard then
        state.profession.refuge, state.profession.landing = nil, nil
        if worker and worker.feeding then maintenance.cancel_feed(worker, context) end
        if worker and worker.job then
            local startup = worker.job.startup
            if startup and startup.phase == "pet_wear_set" then
                startup.fill_buy = nil -- 只续穿现物，不带商城或场外路线进副本。
                if worker.child then
                    cancel_goal(context, state, worker.child)
                    worker.child, state.active_request = nil, nil
                end
            else
                cancel_active(context, state, state.pq_guard)
            end
        elseif state.follow and (state.follow.leg and state.follow.leg.target_kind == "crossing"
            or kpq.exit_reason(context, state.active_request, state.pq_guard)) then
            chat.follow_failed(context, state.active_request, state.pq_guard)
            cancel_active(context, state, state.pq_guard)
        end
    end
    -- 先结算旧猎令并收件。停止和替换当拍生效，传送可以直接使用现成的菜单。
    if state.active_request and state.active_request.kind == "hunt" then
        finish_pending(context, state, status)
        status = nil
    end
    mark("poll")
    poll_commands(context, state, now, status, world)
    local in_quest = state.kpq or state.lpq
    if worker and not in_quest then
        worker.travel_menu = worker.job and dialog_recovery.travel_menu(context, state)
        if state.recovery or protocol.dialog_open(context.game.dialog) then
            local purpose, executor = dialog_recovery.request(context, state)
            if purpose or state.recovery then dialog_recovery.step(context, state, world, purpose, executor) end
        end
    end
    if state.recovery and state.recovery.restart then
        -- 让等待中的移动先拿到终态，避免作业占用工作台，反过来挡住重启。
        -- 放键可能跨拍，期间仍用同一个挂起目标接收定向停止和替换。
        if state.active_request and state.active_request.kind == "hunt" then
            suspend(state, state.active_request, "dialog_blocked")
        end
        cancel_active(context, state, "dialog_blocked", state.suspended and state.suspended.request.kind == "hunt")
        if state.pending_command then
            reject_command(context, state.pending_command, "dialog_blocked")
            state.pending_command, context.state.pending_command_id = nil, nil
        end
        for id in pairs(state.pending_moves) do finish_pending(context, state, {request_id = id}) end
        io_module.publish(context, world, now)
        if not handoff.release(context, state.sessions, "dialog_blocked") then return true end
        return {done = true, restart_hunt = handoff.restart_hunt(context, state, world)}, "dialog_blocked"
    end
    -- 只读盘点不必等战斗、移动或组队任务结束；实际换装仍在维护调度内串行执行。
    if worker and not idle and not maintenance.trading(worker) then outfit.observe(worker, context) end
    mark("terrain")
    update_targets(context, state, world)
    mark("resident")
    if state.recovery and not in_quest or idle and (reward.window_blocked or plan.dead) then supervise(context, state, world, now) end
    if reward.window_blocked or state.recovery and not in_quest or state.pending_command and not (worker and worker.job) then
        -- 遗留窗口不占用外部目标。执行体放键、暂停计时，收件后只保留最新意图。
        if state.follow then follow.withdraw(state.follow) end -- 不能沿用阻塞期间过期的找人结果。
        condition.withdraw(plan, context) -- 迟到的窗口也要撤下本会话上一拍的用药或技能输入。
        for id, move in pairs(state.pending_moves) do
            if move.result_reason ~= nil then finish_pending(context, state, {request_id = id}) end
        end
        mark("publish")
        publish_active_request(context, state)
        coordination.step(context, state, world, now, true)
        io_module.publish(context, world, now)
        sample(context, state, world, true)
        if idle or state.recovery then return true end -- 宿主须等三个新会话就绪，不能以领奖进度代替。
        return {rewards = context.state.rewards_report}
    end
    if plan.dead then
        local death = plan.death
        if worker and worker.gear.state.pending then
            -- 同场景死亡不会释放换装事务。先核销原单或转为未决，再开始复活的窗口计时。
            outfit.step(worker, context, world, state.sessions, true)
        elseif death then
            local ok, reason = condition.recover(plan, context, state.sessions, world)
            if ok ~= nil then
                if death.command then
                    if ok then accept_command(context, death.command) else reject_command(context, death.command, reason) end
                end
                if not ok then withdraw(context, state, "character_dead")
                elseif state.suspended then state.suspended.blocked = nil end
            end
        end
        if not plan.death and world.ready and actor and actor.id == plan.actor and actor.hp and actor.hp > 0 then
            plan.dead, plan.failed = nil, nil
            plan.unknown.hp, plan.unknown.mp = nil, nil -- 复活后的缺口属于新一条命。
        end
        for id, move in pairs(state.pending_moves) do
            if move.result_reason then finish_pending(context, state, {request_id = id}) end
        end
        mark("publish")
        publish_active_request(context, state)
        coordination.step(context, state, world, now)
        io_module.publish(context, world, now)
        sample(context, state, world, true, "character_dead")
        return true
    end
    if worker and worker.handoff then
        -- 在交出收件权前写完旧请求的终态；邮箱只带编号，原件仍在认领槽。
        for id, move in pairs(state.pending_moves) do
            if move.result_reason ~= nil then finish_pending(context, state, {request_id = id}) end
        end
        if worker.job.interrupt then
            local pending = state.pending_command
            worker.job.pending_chat = pending and pending.sender and pending or nil
            worker.job.pending_id = pending and not pending.sender and pending.id or nil
            worker.job.last_command_ms = state.last_command_ms
        end
        mark("publish")
        coordination.step(context, state, world, now)
        sample(context, state, world, true, "maintenance")
        mark("supply")
        if #receipts.pending(context) > 0 or context.state.force_publish then
            io_module.publish(context, world, now)
            if #receipts.pending(context) > 0 then return true end
        end
        local result = maintenance.release(worker, context, state.sessions)
        if result and result.done then
            if state.suspended then result.resume.previous = state.suspended.request end
            if result.operation.kind == "teleport" and result.resume.auto then
                result.restart_hunt = handoff.restart_hunt(context, state, world)
            end
            return result
        end
        handle_maintenance(context, state, result)
        return true
    end
    if worker and worker.job and worker.job.interrupt then
        -- 不推进换装、下一单或自动任务，只结算原单并关店。
        local pending = state.pending_command
        if stopping(pending) and not maintenance.trading(worker) then
            if context.tick.control_release_pending then return true end
            handle_cancel(context, state, pending)
            state.pending_command, context.state.pending_command_id = nil, nil
        end
        local result = maintenance.step(worker, context, status)
        if result and result.kind == "finish" and stopping(state.pending_command) then
            reject_command(context, state.pending_command, result.status)
            state.pending_command, context.state.pending_command_id = nil, nil
        end
        handle_maintenance(context, state, result)
        publish_active_request(context, state)
        io_module.publish(context, world, now)
        return true
    end
    finish_pending(context, state, status)
    if state.follow and kpq.needs_return(context, state.active_request) then
        local request = state.active_request
        cancel_goal(context, state, state.follow.leg)
        follow.withdraw(state.follow)
        state.follow, state.active_request = nil, nil
        kpq.begin(context, state, request, false)
    end
    if state.kpq or state.lpq then
        local run, quest = state.kpq or state.lpq, state.kpq and kpq or lpq
        if state.lpq then mark_party_quest(context, state, false) end
        local previous, after_exit = run.previous, run.after_exit
        if not state.recovery then condition.step(plan, context, state, world) end
        -- 即使等关窗，副本也要继续续租、核对身份和授权。只有当前执行者仍被挡住才继续。
        local reason = quest.step(context, state, read_source, session_id_for)
        local d = context.game.dialog
        local blocked = not reason and run.blocked_dialog and d and d.dialog_address == run.blocked_dialog
        if worker and (blocked or state.recovery) then
            condition.withdraw(plan, context)
            dialog_recovery.step(context, state, world, blocked and (state.kpq and "kpq" or "lpq"))
        end
        if reason then
            mark_party_quest(context, state, true)
            quest.stop(context, state, reason)
            if after_exit then
                local returned = world.map_id == 103000000
                    and (reason == "home" or reason == "left_early" or reason == "returned")
                local why = disabled_reason(root, after_exit, state)
                handle_maintenance(context, state, {kind = "finish", ok = returned and not why,
                    status = why or reason, previous = after_exit})
            elseif reason == "home" and previous and not disabled_reason(root, previous, state) then
                handle_maintenance(context, state, {kind = "finish", ok = true, previous = previous})
            end
        end
        supervise(context, state, world, now)
        mark("publish")
        publish_active_request(context, state)
        coordination.step(context, state, world, now, true)
        io_module.publish(context, world, now)
        sample(context, state, world, true)
        return true
    end
    local autonomous = not idle and not state.pq_guard
    if state.follow and not state.profession.refuge then
        mark("follow")
        local previous = state.follow.leg
        local reason, trip = follow.step(context, state, world, status)
        if reason then
            chat.follow_failed(context, state.active_request, reason)
            cancel_active(context, state, reason)
        elseif trip then
            -- 沿用地图移动的用卷、放键与传送交接；只暂存跟随意图，不恢复旧路线。
            worker.job = {kind = "follow_travel", target = trip.legs[1].to, previous = state.active_request}
            worker.plan = trip
            suspend(state, state.active_request, "follow_travel")
        elseif previous and not state.follow.leg then
            cancel_goal(context, state, previous)
        end
        mark("resident")
    end
    local caring = not (worker and maintenance.trading(worker)) and condition.step(plan, context, state, world)
    local wait = state.suspended
    -- 移动子段自己放键并确认已派发的门户。临时说明页不能取消整个补给目标。
    local paused, handoff, service = caring, nil, "advance"
    local crossing = state.follow and (state.follow.trip ~= nil or state.follow.leg and state.follow.leg.target_kind == "crossing")
    if worker and worker.job and not paused then
        -- 已领取的行程、已提交的输入由原工作流核销。优先级只用于分配尚未承诺的窗口。
        mark("supply")
        local child = worker.child
        if not idle and not maintenance.trading(worker) then paused = outfit.step(worker, context, world, state.sessions) end
        local result
        if not paused then result = maintenance.step(worker, context, status, state.sessions["agent:scheduler"]) end
        if child and worker.child ~= child then state.active_request = nil end
        handle_maintenance(context, state, result)
        mark("resident")
    elseif idle then
        rewards.offer(context, state, world)
    elseif autonomous and not paused and not crossing then
        -- 所有可并存的独占需求先登记，再选择本拍可执行的一项。未就绪的候选不挡住队尾。
        -- 挂起期间仍属同一个持续目标，不能把它算成待命并清空本轮缺口记录。
        local request, op = state.active_request or wait and wait.request
        local busy = wait ~= nil or request and not ongoing(request)
        growth.offer(context, state, world)
        rewards.offer(context, state, world)
        local ready = world.ready and actor and actor.id
        if worker and ready then
            mark("supply")
            op = maintenance.offer(worker, context, world, request, busy or state.profession.refuge)
            if wait then maintenance.reconcile(worker, context, wait) end
            paused = outfit.step(worker, context, world, state.sessions, busy or state.profession.refuge)
            if wait and wait.waiting_equip and worker.report.equipment == "confirmed" then
                wait.waiting_equip, wait.uncertain = nil, nil
            end
            mark("resident")
        end
        local goal = not paused and not (worker and worker.feeding) and pool.first(state.pool)
        if goal and goal.priority ~= 0 and (not ready or wait and wait.uncertain) then goal = nil end
        if goal and goal.owner == "continuation" then
            if actor.id == wait.request.character_id and actor.hp and actor.hp > 0 and not wait.blocked then
                if goal ~= wait then
                    maintenance.resume_step(worker, wait, goal)
                elseif worker or world.map_id == wait.request.map_id then
                    local saved = withdraw(context, state)
                    if saved.kind == "follow" then follow.start(context, state, saved)
                    elseif saved.kind == "hunt" then publish_hunt(context, state, saved, true)
                    else handle_maintenance(context, state, {kind = "finish", ok = true, previous = saved}) end
                end
            end
        elseif goal and goal.owner == "growth" then
            paused, handoff = growth.step(context, state, world, goal.id)
        elseif goal and not state.profession.refuge then
            if goal.owner == "rewards" then
                service = "reward"
                paused, handoff = rewards.step(context, state, world, goal.id)
            elseif worker and goal.id ~= "equip" then
                handle_maintenance(context, state, maintenance.dispatch(worker, context, request, goal, op))
            end
        end
    end
    for request_id, pending in pairs(state.pending_moves) do
        if pending.result_reason ~= nil then
            finish_pending(context, state, {request_id = request_id})
        end
    end
    if handoff and state.follow then
        follow.stop(context, state, service .. "_handoff")
        state.active_request = nil
    end
    if (not paused or caring) and not (worker and worker.handoff) then supervise(context, state, world, now) end
    mark("publish")
    publish_active_request(context, state)
    coordination.step(context, state, world, now, paused, handoff)
    io_module.publish(context, world, now, paused or handoff)
    sample(context, state, world, paused or state.profession.refuge ~= nil, handoff and service .. "_handoff")
    if handoff then return handoff, service .. "_handoff" end
    if caring then return true end
    if paused then return {profession = context.state.profession_report, rewards = context.state.rewards_report} end
    return true
end

return M
