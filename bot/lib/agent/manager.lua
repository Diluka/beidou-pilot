-- 新执行模型的默认主控（P4 默认接线首版）。
--
-- 职责：
--  1. 通过 context.plugins 启动并监督 scheduler / movement / combat 执行体会话；
--  2. 消费宿主邮箱里的快捷命令，把可映射的命令转换成 Goal 请求；
--  3. 把 Goal 终态回写成邮箱回执/移动结果；
--  4. 发布 state.json，供 botctl/Web 判断机器人在线。
--
-- 只做接线和协议翻译，不自己写游戏输入；旧 main.lua 保留为手动启动入口。
local protocol = require("lib.agent.protocol")
local io_module = require("lib.io")
local receipts = require("lib.receipts")
local world_module = require("lib.world")
local terrain = require("lib.terrain")
local skill_catalog = require("lib.v17_skill_catalog")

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

local function read_source(context, entry)
    local root = context.plugin_root
    if type(root) ~= "string" or root == "" then root = "/opt/beidou-pilot/bot/" end
    if root:sub(-1) ~= "/" then root = root .. "/" end
    local file = io.open(root .. entry, "r")
    if not file then return nil, "source_unavailable" end
    local source = file:read("*a")
    file:close()
    if type(source) ~= "string" or source == "" then return nil, "source_invalid" end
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
        if entry.session_id and (not status or status.status ~= "starting") then
            entry.session_id = nil
            entry.faults = entry.faults + 1
            if entry.faults >= SESSION_MAX_FAULTS then
                if not entry.disabled_at then
                    entry.disabled_at = now
                    publish_session_event(context, spec, entry.session_id, "disabled")
                end
                goto continue
            end
        end
        if now < (entry.next_at or 0) then goto continue end
        local source, reason = read_source(context, spec.entry)
        if not source then
            entry.next_at = now + SESSION_RESTART_DELAY
            publish_session_event(context, spec, nil, reason or "source_unavailable")
            goto continue
        end
        entry.sequence = entry.sequence + 1
        local id = session_id_for(spec.id, entry.sequence)
        local ok, started, start_reason = pcall(
            context.plugins.start, id, source, context.plugin_package_root)
        if not ok or not started then
            entry.next_at = now + SESSION_RESTART_DELAY
            publish_session_event(context, spec, nil, tostring(start_reason or started or "start_failed"))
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

local function read_targets_point(context, map_id, name)
    local file = io.open(bot_root(context) .. "/targets.conf", "r")
    if not file then return nil, "targets_unavailable" end
    local key = tostring(map_id) .. ":point:" .. tostring(name)
    local position
    for line in file:lines() do
        local id, value = line:match("^([^=]+)=(.*)$")
        if id == key then
            local x, y = value:match("^(%-?%d+),(%-?%d+)$")
            if not x then
                file:close()
                return nil, "invalid_target_position"
            end
            position = {x = tonumber(x), y = tonumber(y)}
            break
        end
    end
    file:close()
    if not position then return nil, "target_not_found" end
    return position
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

local function write_targets(context, state, world, graph)
    local targets = {
        map_id = world.map_id,
        scene_generation = world.scene_generation,
        platforms = platform_entries(graph),
        npcs = {},
        players = {},
        mobs = {},
        portals = {},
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
    if type(world.character) == "table" and type(world.character.skills) == "table" then
        for raw_id, entry in pairs(world.character.skills) do
            local id = tonumber(raw_id)
            local level = type(entry) == "table" and tonumber(entry.level) or tonumber(entry)
            local master = type(entry) == "table" and tonumber(entry.master_level) or nil
            local integer_id = id and math.floor(id)
            local name = integer_id and skill_catalog[integer_id]
            -- 只发布可攻击技能：V17 Skill 记录任一级 damage > 0 才算攻击技能。
            if integer_id and name and level and level > 0 then
                targets.skills[#targets.skills + 1] = {
                    id = integer_id, name = name, level = level, master_level = master,
                }
            end
        end
        table.sort(targets.skills, function(left, right) return left.id < right.id end)
    end
    local runtime_scene = context.scene
    if type(runtime_scene) == "table" and type(runtime_scene.terrain) == "table"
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
    if type(world.mobs) == "table" then
        for _, mob in ipairs(world.mobs) do
            local object_id = tonumber(mob.object_id)
            if object_id and mob.active ~= false and type(mob.x) == "number" and type(mob.y) == "number" then
                targets.mobs[#targets.mobs + 1] = {
                    kind = "mob",
                    object_id = object_id,
                    x = mob.x,
                    y = mob.y,
                    hp_percent = tonumber(mob.hp_percent),
                    label = string.format("怪物 %d（x %.0f, y %.0f）", object_id, mob.x, mob.y),
                }
            end
        end
    end
    local path = bot_root(context) .. "/targets.json"
    local file = io.open(path .. ".tmp", "w")
    if not file then return false end
    -- 只用于宿主选择列表，JSON 形状由本模块自己保证；失败不影响游戏动作。
    file:write('{"map_id":', tostring(world.map_id),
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
        file:write('{"kind":"player","name":', json_string(entry.name),
            ',"x":', tostring(entry.x), ',"y":', tostring(entry.y),
            ',"label":', json_string(entry.label), '}')
    end
    file:write('],"mobs":[')
    for index, entry in ipairs(targets.mobs) do
        if index > 1 then file:write(",") end
        file:write('{"kind":"mob","object_id":', tostring(entry.object_id),
            ',"x":', tostring(entry.x), ',"y":', tostring(entry.y))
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
            ',"level":', tostring(entry.level))
        if entry.master_level ~= nil then
            file:write(',"master_level":', tostring(entry.master_level))
        end
        file:write('}')
    end
    file:write(']}\n')
    file:close()
    local renamed = os.rename(path .. ".tmp", path)
    if not renamed then
        -- Wine 下 os.rename 不覆盖已存在目标；先删旧文件再重试一次。
        os.remove(path)
        renamed = os.rename(path .. ".tmp", path)
    end
    if not renamed then return false end
    state.targets = targets
    state.targets_at = now_of(context)
    state.targets_map, state.targets_generation = world.map_id, world.scene_generation
    return true
end

local function update_targets(context, state)
    local world = world_module.observe(context)
    if type(world) ~= "table" or world.ready ~= true then return end
    if state.targets and state.targets_map == world.map_id
        and state.targets_generation == world.scene_generation
        and now_of(context) - (state.targets_at or 0) < 1 then return end
    local scene = context.scene
    local navigation = scene and scene.terrain and scene.terrain.navigation
    if type(navigation) ~= "table" then return end
    local graph = terrain.build(navigation)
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
        if entry.name == target or tostring(entry.character_id) == target then return entry end
    end
    return nil, "target_not_found"
end

local function resolve_move(context, state, command)
    local move_kind = command.move_kind
    if move_kind == "map" then return nil, "cross_map_move_unavailable" end
    if move_kind == "point" then
        local world = world_module.observe(context)
        if type(world) ~= "table" or world.ready ~= true or type(world.map_id) ~= "number" then
            return nil, "world_unavailable"
        end
        return read_targets_point(context, world.map_id, command.target)
    end
    return find_target(state, move_kind, command.target)
end

local function publish_request(context, state, request)
    state.active_request = request
    request.published_at = request.published_at or now_of(context)
    context.shared.publish(REQUEST_TOPIC, request, REQUEST_TTL_MS, "role")
end

local function reject_command(context, command, reason)
    command._ok, command._reason = false, tostring(reason or "rejected")
    receipts.offer(context, command)
    return false
end

local function accept_command(context, command)
    command._ok = true
    receipts.offer(context, command)
    return true
end

local cancel_active

local function handle_move(context, state, command, now)
    local target, reason = resolve_move(context, state, command)
    if not target then reject_command(context, command, reason) return end
    cancel_active(context, state, "superseded")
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
        for _, field in ipairs({"region_left", "region_top", "region_right", "region_bottom"}) do
            request[field] = tonumber(command[field])
        end
        request.skill_id = tonumber(command.skill_id)
        request.proximity_range = tonumber(command.proximity_range)
        request.hp_floor = tonumber(command.hp_floor)
    end
    publish_request(context, state, request)
    state.pending_moves[request_id] = {command = command, started_at = now}
    accept_command(context, command)
end

-- 快捷战斗的自动接近：选最近可攻击目标，算一个“目标侧 40px、目标平台高度”的落点。
local function combat_approach_target(world, object_ids, region)
    if type(world) ~= "table" or type(world.character) ~= "table" then return nil, "world_unavailable" end
    local character = world.character
    if type(character.x) ~= "number" or type(character.y) ~= "number" then
        return nil, "character_unavailable"
    end
    local wanted
    if type(object_ids) == "string" and object_ids ~= "" then
        wanted = {}
        for part in object_ids:gmatch("[^,]+") do
            local value = tonumber(part)
            if value then wanted[value] = true end
        end
    end
    local best, best_distance
    for _, mob in ipairs(world.mobs or {}) do
        local object_id = tonumber(mob.object_id)
        if object_id and mob.active ~= false and type(mob.x) == "number" and type(mob.y) == "number"
            and (wanted == nil or wanted[object_id]) then
            local inside = region == nil or (mob.x >= region.left and mob.x <= region.right
                and mob.y >= region.top and mob.y <= region.bottom)
            local dx, dy = mob.x - character.x, mob.y - character.y
            local distance = dx * dx + dy * dy
            if inside and distance <= 1200 * 1200 and (not best or distance < best_distance) then
                best, best_distance = mob, distance
            end
        end
    end
    return best
end

local function handle_combat(context, state, command, now)
    local mode = type(command.mode) == "string" and command.mode or "area_continuous"
    if mode ~= "area_continuous" and mode ~= "area_single" and mode ~= "objects" then
        reject_command(context, command, "invalid_combat_mode")
        return
    end
    local world = world_module.observe(context)
    local region = nil
    if command.mode ~= "objects" then
        region = {
            left = tonumber(command.region_left), top = tonumber(command.region_top),
            right = tonumber(command.region_right), bottom = tonumber(command.region_bottom),
        }
        if not region.left or not region.top or not region.right or not region.bottom then
            region = nil
        end
    end
    local target, target_reason = combat_approach_target(world, command.object_ids, region)
    if not target then
        reject_command(context, command, target_reason or "target_not_found")
        return
    end
    cancel_active(context, state, "superseded")
    local request_id = command.id
    local epoch = now_of(context) * 1000
    local request = {
        request_id = request_id,
        kind = "combat",
        mode = mode,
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
    request.hp_floor = tonumber(command.hp_floor)
    if request.skill_id and request.proximity_range then request.range_policy = "proximity" end
    -- 先走到目标侧 40px、与目标同高度；movement 完成朝向后再由 combat 施法。
    local dx = target.x - world.character.x
    local direction = dx >= 0 and 1 or -1
    request.approach_x = target.x - direction * 40
    request.approach_y = target.y
    publish_request(context, state, request)
    state.pending_moves[request_id] = {command = command, started_at = now}
    accept_command(context, command)
end

cancel_active = function(context, state, reason)
    local request = state.active_request
    if not request then return end
    local cancel_id = "cancel-" .. tostring(state.cancel_seq or 0)
    state.cancel_seq = (state.cancel_seq or 0) + 1
    context.shared.publish(CANCEL_TOPIC, {
        cancel_id = cancel_id,
        request_id = request.request_id,
        version = protocol.VERSION,
    }, REQUEST_TTL_MS, "role")
    for request_id, pending in pairs(state.pending_moves) do
        pending.result_reason = tostring(reason or "cancelled")
    end
    state.active_request = nil
end

local function handle_cancel(context, state, command)
    cancel_active(context, state, "cancelled")
    accept_command(context, command)
end

local function handle_command(context, state, command, now)
    if command.kind == "move" then return handle_move(context, state, command, now) end
    if command.kind == "combat" then return handle_combat(context, state, command, now) end
    if command.kind == "stop" or command.kind == "stay" then return handle_cancel(context, state, command) end
    if command.kind == "status" then return accept_command(context, command) end
    reject_command(context, command, "unsupported_in_agent_framework")
end

local function poll_commands(context, state, now)
    local commands = io_module.poll(context, now)
    for _, command in ipairs(commands) do
        if command._ok then
            handle_command(context, state, command, now)
        elseif not command._skip_receipt then
            receipts.offer(context, command)
        end
    end
end

local function read_status(context)
    local fact = context.shared.read(STATUS_TOPIC)
    local value = fact and fact.value
    return type(value) == "table" and value or nil
end

local function finish_pending(context, state, status)
    if type(status) ~= "table" or type(status.request_id) ~= "string" then return end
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
    if not io_module.move_result(context, status.request_id, pending.result_reason or nil) then return end
    state.pending_moves[status.request_id] = nil
    if state.active_request and state.active_request.request_id == status.request_id then
        state.active_request = nil
    end
end

local function publish_active_request(context, state)
    if not state.active_request then return end
    context.shared.publish(REQUEST_TOPIC, state.active_request, REQUEST_TTL_MS, "role")
end

function M.new()
    return {
        sessions = {},
        order = {},
        pending_moves = {},
        active_request = nil,
        cancel_seq = 0,
    }
end

function M.step(context, state)
    if type(context) ~= "table" or type(context.state) ~= "table" then return false, "invalid_context" end
    context.state.bot_root = context.state.bot_root or "/work/bot"
    local now = now_of(context)
    step_sessions(context, state, now)
    update_targets(context, state)
    poll_commands(context, state, now)
    finish_pending(context, state, read_status(context))
    for request_id, pending in pairs(state.pending_moves) do
        if pending.result_reason ~= nil then
            finish_pending(context, state, {request_id = request_id})
        end
    end
    publish_active_request(context, state)
    local world = world_module.observe(context)
    if type(world) == "table" then
        io_module.publish(context, world, now, "agent")
    end
    return true
end

return M
