local receipts_out = require("lib.receipts")
local support = require("lib.agent.support")
local M = {}
local EVENT_LIMIT = 1024 * 1024

local JSON_NULL, EMPTY_ARRAY = {}, {}
local recent_ids, recent_order, inflight = {}, {}, {}
local last_publish = nil

local function root_for(ctx)
    return ctx.state and ctx.state.bot_root or "/work/bot"
end

local function exists(path)
    local file = io.open(path, "r")
    if not file then return false end
    file:close()
    return true
end

local function escape_string(value)
    return '"' .. value:gsub('[%z\1-\31\\"]', function(char)
        local escapes = {['\\'] = '\\\\', ['"'] = '\\"', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t'}
        return escapes[char] or string.format("\\u%04x", char:byte())
    end) .. '"'
end

local function encode(value)
    if value == JSON_NULL then return "null" end
    if value == EMPTY_ARRAY then return "[]" end
    local kind = type(value)
    if value == nil then return "null" end
    if kind == "boolean" then return value and "true" or "false" end
    if kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return "null" end
        return string.format("%.14g", value)
    end
    if kind == "string" then return escape_string(value) end
    if kind ~= "table" then return "null" end

    local count, max_index, array = 0, 0, true
    for key in pairs(value) do
        count = count + 1
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            array = false
        elseif key > max_index then
            max_index = key
        end
    end
    if count > 0 and array and count == max_index then
        local items = {}
        for i = 1, max_index do items[#items + 1] = encode(value[i]) end
        return "[" .. table.concat(items, ",") .. "]"
    end
    local keys = {}
    for key in pairs(value) do
        if type(key) == "string" then keys[#keys + 1] = key end
    end
    table.sort(keys)
    local items = {}
    for _, key in ipairs(keys) do items[#items + 1] = escape_string(key) .. ":" .. encode(value[key]) end
    return "{" .. table.concat(items, ",") .. "}"
end

M.encode = encode

-- An empty Lua table otherwise encodes as an object. Only mark known lists.
function M.array(items)
    if items and #items == 0 then return EMPTY_ARRAY end
    return items
end

local function event_path(root)
    return root .. "/events.jsonl"
end

local function append_event(root, record)
    local path = event_path(root)
    local line = encode(record) .. "\n"
    if #line > EVENT_LIMIT then return false, "event_too_large" end
    local file = io.open(path, "a+")
    if not file then return false, "events_open_failed" end
    local size = file:seek("end") or 0
    if size + #line > EVENT_LIMIT then
        file:close()
        os.remove(root .. "/events.1.jsonl")
        if exists(path) and not os.rename(path, root .. "/events.1.jsonl") then
            return false, "events_rotate_failed"
        end
        file = io.open(path, "a")
        if not file then return false, "events_open_failed" end
    end
    file:write(line)
    file:close()
    return true
end

local function remember(id)
    if recent_ids[id] then return end
    recent_ids[id] = true
    recent_order[#recent_order + 1] = id
    if #recent_order > 100 then
        recent_ids[table.remove(recent_order, 1)] = nil
    end
end

local function parse_command(path)
    local file = io.open(path, "r")
    if not file then return nil, "read_failed" end
    local fields = {}
    for line in file:lines() do
        if line ~= "" then
            local key, value = line:match("^([%w_]+)=(.*)$")
            if not key then
                file:close()
                return nil, "invalid_line"
            end
            if fields[key] ~= nil then
                file:close()
                return nil, "duplicate_field"
            end
            fields[key] = value
        end
    end
    file:close()

    local COMMAND_FIELDS = {
        id = true, kind = true, target = true, ttl = true, source = true, created_ms = true,
        session_id = true, character_id = true, move_kind = true, if_request_id = true,
        avoid_damage = true, mode = true, object_ids = true, mob_ids = true,
        skill_id = true, area_skill_id = true, map_id = true, scene_generation = true,
        proximity_range = true, hp_floor = true, count = true, pool = true,
        region_left = true, region_top = true, region_right = true, region_bottom = true,
    }
    for key in pairs(fields) do
        if not COMMAND_FIELDS[key] then return fields, "unknown_field" end
    end
    if not fields.id or not fields.id:match("^[%w_-]+$") then return fields, "invalid_id" end
    if not fields.kind then return fields, "missing_kind" end
    if fields.kind ~= "follow" and fields.kind ~= "hunt" and fields.kind ~= "stay"
        and fields.kind ~= "status" and fields.kind ~= "stop"
        and fields.kind ~= "supply" and fields.kind ~= "revive" and fields.kind ~= "move"
        and fields.kind ~= "combat" and fields.kind ~= "kpq" and fields.kind ~= "lpq" and fields.kind ~= "gacha" then
        return fields, "unknown_kind"
    end
    if fields.kind == "gacha" then
        if fields.source ~= "web" or not fields.session_id or not fields.character_id
            or #fields.id ~= 32 or not fields.id:match("^[0-9a-f]+$") then return fields, "command_identity_missing" end
        for _, key in ipairs({"count", "pool"}) do
            local value = fields[key]
            if not value or not value:match("^[1-9]%d*$") or tonumber(value) > (key == "count" and 100 or 10) then
                return fields, "invalid_gacha_" .. key
            end
            fields[key] = tonumber(value)
        end
    elseif fields.count or fields.pool then return fields, "unknown_field" end
    if fields.area_skill_id and fields.kind ~= "hunt" then return fields, "unknown_field" end
    if fields.if_request_id then
        if fields.kind ~= "stop" then return fields, "unknown_field" end
        if #fields.if_request_id ~= 32 or not fields.if_request_id:match("^[0-9a-f]+$") then
            return fields, "invalid_request_id"
        end
        if not fields.session_id or fields.session_id == "" or not fields.character_id then
            return fields, "stop_identity_missing"
        end
    end
    if (fields.kind == "kpq" or fields.kind == "lpq") and fields.target then return fields, "unknown_field" end
    local battle = fields.kind == "hunt" or fields.kind == "combat"
    if fields.mob_ids and not battle then return fields, "unknown_field" end
    if (fields.map_id or fields.scene_generation) and not battle
        and not (fields.kind == "move" and fields.move_kind ~= "map") then
        return fields, "unknown_field"
    end
    if fields.scene_generation and not fields.scene_generation:match("^%d+$") then return fields, "invalid_scene" end
    if fields.map_id or fields.mob_ids then
        if not fields.map_id or not fields.map_id:match("^%d+$") or #fields.map_id > 10
            or tonumber(fields.map_id) > 2147483647 then return fields, "invalid_map_id" end
    end
    if fields.mob_ids then
        if fields.mode == "objects" or fields.object_ids or fields.proximity_range
            or not require("lib.combat.mob_filter").parse(fields.mob_ids) then return fields, "invalid_mob_ids" end
    end
    if fields.kind == "hunt" then
        if fields.move_kind or fields.mode or fields.object_ids or fields.proximity_range
            or fields.region_left or fields.region_top or fields.region_right or fields.region_bottom then
            return fields, "unknown_field"
        end
        for _, key in ipairs({"skill_id", "area_skill_id"}) do
            if fields[key] then
                local skill = math.tointeger(fields[key])
                if not skill or skill <= 0 or skill > 2147483647 then return fields, "invalid_skill" end
            end
        end
        if fields.hp_floor then
            local floor = tonumber(fields.hp_floor)
            if not floor or floor < 0 or floor > 1 then return fields, "invalid_hp_floor" end
        end
        if fields.avoid_damage and fields.avoid_damage ~= "0" and fields.avoid_damage ~= "1" then
            return fields, "invalid_avoid_damage"
        end
    elseif fields.kind == "move" then
        if not fields.session_id or not fields.character_id or not fields.target or fields.target == "" then
            return fields, "move_identity_or_target_missing"
        end
        if fields.move_kind == "map" then
            if not fields.target:match("^%d+$") or #fields.target > 9 then return fields, "invalid_map_id" end
        elseif fields.move_kind == "platform" then
            if not fields.target:match("^%d+$") or #fields.target > 9 then return fields, "invalid_platform" end
        elseif fields.move_kind ~= "npc" and fields.move_kind ~= "player" and fields.move_kind ~= "portal" then
            return fields, "invalid_move_kind"
        end
        if fields.avoid_damage ~= nil and fields.avoid_damage ~= "0" and fields.avoid_damage ~= "1" then
            return fields, "invalid_avoid_damage"
        end
        if fields.avoid_damage == "1" and (fields.region_left or fields.region_top or fields.region_right or fields.region_bottom) then
            for _, region in ipairs({"region_left", "region_top", "region_right", "region_bottom"}) do
                if not fields[region] or not tonumber(fields[region]) then return fields, "invalid_region" end
            end
        end
        if fields.skill_id then
            local skill = math.tointeger(fields.skill_id)
            if not skill or skill < 1 or skill > 2147483647 then return fields, "invalid_skill" end
        end
        if fields.proximity_range and (not fields.skill_id or not tonumber(fields.proximity_range)
            or tonumber(fields.proximity_range) <= 0) then
            return fields, "invalid_proximity_range"
        end
    elseif fields.kind == "combat" then
        if not fields.session_id or not fields.character_id then
            return fields, "combat_identity_missing"
        end
        local mode = fields.mode or "area_continuous"
        if mode ~= "area_continuous" and mode ~= "area_single" and mode ~= "objects" then
            return fields, "invalid_combat_mode"
        end
        if mode == "objects" then
            local object_ids = fields.object_ids
            if type(object_ids) ~= "string" or object_ids == "" then
                return fields, "invalid_object_ids"
            end
            if object_ids:sub(1, 1) == "," or object_ids:sub(-1) == ","
                or object_ids:find(",,", 1, true) then
                return fields, "invalid_object_ids"
            end
            -- 邮箱是扁平标量协议，值只能是字符串；边界上按数值解析，不用正则当解析器。
            local parsed = {}
            for part in object_ids:gmatch("[^,]+") do
                local value = tonumber(part)
                if not value or value % 1 ~= 0 or value <= 0 or value > 4294967295 then
                    return fields, "invalid_object_ids"
                end
                parsed[#parsed + 1] = value
            end
            if #parsed == 0 then return fields, "invalid_object_ids" end
        else
            for _, region in ipairs({"region_left", "region_top", "region_right", "region_bottom"}) do
                if not fields[region] or not tonumber(fields[region]) then return fields, "invalid_region" end
            end
        end
        if fields.skill_id and not tonumber(fields.skill_id) then return fields, "invalid_skill" end
        if fields.proximity_range and not tonumber(fields.proximity_range) then
            return fields, "invalid_proximity_range"
        end
        if fields.hp_floor and not tonumber(fields.hp_floor) then return fields, "invalid_hp_floor" end
    elseif fields.move_kind or fields.avoid_damage or fields.mode or fields.object_ids
        or fields.skill_id or fields.proximity_range or fields.hp_floor or fields.region_left then
        return fields, "unknown_field"
    elseif (fields.kind == "follow" or fields.kind == "status" or fields.kind == "kpq" or fields.kind == "lpq")
        and (fields.source == "web" or fields.session_id or fields.character_id)
        and (not fields.session_id or fields.session_id == "" or not fields.character_id) then
        return fields, "command_identity_missing"
    end
    local ttl = fields.ttl and tonumber(fields.ttl)
    if ttl == nil or ttl ~= ttl or ttl < 0 or ttl == math.huge or ttl == -math.huge then
        return fields, "invalid_ttl"
    end
    -- Web 与 MCP 使用同一服务来源；兼容已在队列中的旧来源。
    if fields.source ~= "host" and fields.source ~= "cli"
        and fields.source ~= "web" and fields.source ~= "chat" then
        return fields, "invalid_source"
    end
    local created = tonumber(fields.created_ms)
    if (ttl > 0 or fields.created_ms) and (not created or created ~= created or created < 0 or created == math.huge) then
        return fields, "invalid_created_ms"
    end
    fields.ttl, fields.created_ms = ttl, created
    return fields
end

local function receipt(ctx, command)
    local root = root_for(ctx)
    local destination = command._ok and root .. "/queue/done/" .. command.id
        or root .. "/queue/rejected/" .. command.id
    if exists(destination) then
        os.remove(command._path)
        inflight[command._path] = nil
        return true
    end
    local temporary = destination .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false, "receipt_write_failed" end
    local content = command._ok and "ok\n" or "rejected=" .. tostring(command._reason or "rejected") .. "\n"
    local written = file:write(content)
    local closed = file:close()
    if not written or not closed then return false, "receipt_write_failed" end
    if not os.rename(temporary, destination) then return false, "receipt_move_failed" end
    os.remove(command._path)
    inflight[command._path] = nil
    if not command._ok and command._reason ~= "cancelled" and command._reason ~= "superseded" then
        M.event(ctx, "agent/command_rejected", {request_id = command.id, kind = command.kind, reason = command._reason})
    end
    return true
end

function M.poll(ctx, now, resume_id)
    local root = root_for(ctx)
    local commands = {}
    local resumed
    local function receive(claimed, interrupted)
        local command, reason = parse_command(claimed)
        local id = command and command.id
        if not id or not id:match("^[%w_-]+$") then os.remove(claimed); return end
        command._path = claimed
        if recent_ids[id] or exists(root .. "/queue/done/" .. id) or exists(root .. "/queue/rejected/" .. id) then
            command._ok, command._reason, command._skip_receipt = false, "duplicate_id", true
            os.remove(claimed)
        else
            if interrupted and id ~= resume_id then
                reason = "interrupted"
            elseif not interrupted and not reason and command.ttl > 0
                and os.time() * 1000 - command.created_ms >= command.ttl * 1000 then
                reason = "expired"
            end
            command._ok, command._reason = not reason, reason
            remember(id)
            inflight[claimed] = true
        end
        if interrupted and id == resume_id and command._ok then
            -- 仅续接本次关店前已认领的原件，不重新计算投递期限。
            command.session_id = ctx.tick.script_id
            resumed = command
        else
            commands[#commands + 1] = command
        end
    end
    -- 宿主可以在 .processing 尚未结算时复用 .cmd。一个备用认领位足以越过唯一等待的指令。
    local spare = root .. "/queue/pending.processing"
    if not inflight[spare] and exists(spare) then receive(spare, true) end
    for slot = 1, 8 do
        local path = root .. "/queue/slot" .. slot
        local claimed = path .. ".processing"
        if not inflight[claimed] and exists(claimed) then receive(claimed, true) end
        if exists(path .. ".cmd") then
            if exists(claimed) then claimed = spare end
            if not exists(claimed) and os.rename(path .. ".cmd", claimed) then receive(claimed, false) end
        end
    end
    return commands, resumed
end

local function coordination_snapshot(sample)
    if not sample then return end
    sample.sample_seq = sample.sample_seq + 1
    local out = {}
    for key, value in pairs(sample) do out[key] = value end
    for _, key in ipairs({"character_id", "request_id", "goal_id", "reason", "applied",
        "party_id", "party_generation", "party_member_ids",
        "terrain_left", "terrain_right", "visible_ids", "players_complete"}) do
        if out[key] == nil then out[key] = JSON_NULL end
    end
    if sample.visible_ids then out.visible_ids = M.array(sample.visible_ids) end
    if sample.applied then
        out.applied = {reason = JSON_NULL, hunt_version = JSON_NULL}
        for key, value in pairs(sample.applied) do out.applied[key] = value end
    end
    return out
end

function M.publish(ctx, world, now, paused)
    local state = ctx.state
    local wall = support.wall(state, now, os.time())
    -- 聊天换目标和自然终止没有邮箱受理回执。主请求变化立即刷新，同一请求换怪仍按秒发布。
    local manager = state.agent_manager
    local job = manager and manager.maintenance and manager.maintenance.job
    local request = manager and manager.active_request
    local request_id = job and job.id or request and request.request_id
    local force = state.force_publish or request_id ~= state.published_request_id
        or state.opportunity_live and state.opportunity_live.management ~= state.management
    if not force and last_publish ~= nil and now - last_publish < 1 then
        if state.opportunity_live then require("lib.hunt.opportunity").recheck(ctx) end
        if state.field_live then require("lib.hunt.field_view").recheck(ctx) end
        return true
    end

    local character = world.character or {}
    local status = {
        schema = 1, ts_ms = os.time() * 1000,
        session_id = ctx.tick and ctx.tick.script_id or JSON_NULL,
        mode = "agent",
        pending_command_id = state.pending_command_id,
        map_id = world.map_id or JSON_NULL, scene_generation = world.scene_generation or JSON_NULL,
        x = character.x or JSON_NULL, y = character.y or JSON_NULL,
        hp = character.hp or JSON_NULL, max_hp = character.max_hp or JSON_NULL,
        mp = character.mp or JSON_NULL, max_mp = character.max_mp or JSON_NULL,
        maintenance = state.maintenance,
        management = state.management,
        condition = state.condition_report,
        profession = state.profession_report,
        rewards = state.rewards_report,
        dialog_recovery = state.dialog_recovery,
        kpq = state.kpq,
        lpq = state.lpq,
        coordination = coordination_snapshot(state.coordination),
        chat_actor = {
            name = character.name, level = character.level, job = character.job,
            enabled = state.chat_enabled == true,
        },
    }
    local root = root_for(ctx)
    if status.chat_actor.enabled then
        local info = ctx.chat and ctx.chat.info and ctx.chat.info()
        if info then
            status.chat_actor.map_name, status.chat_actor.channel = info.map_name, info.channel
        end
        local party = ctx.game and ctx.game.character and ctx.game.character.party
        local sample = status.coordination
        if party and sample and sample.party_status == "joined" and party.id == sample.party_id
            and party.generation == sample.party_generation then
            for _, id in ipairs(sample.party_member_ids) do
                if id == party.leader_id then
                    status.chat_actor.party_role = id == sample.character_id and "leader" or "member"
                    break
                end
            end
        end
    end
    if status.coordination and state.support_activity then
        local sample = state.coordination
        status.support = support.local_state(ctx, world, sample)
        if status.support then status.support.states = M.array(status.support.states) end
        status.teammates = support.receive(ctx, world, sample, root, now, wall, status.support)
        -- 只在真正发布的这一拍采样。共享的空间格也使用本模块的编码器，故在装载完成后取模块。
        if status.support and state.field_graph then
            local field = require("lib.hunt.battlefield")
            status.battlefield, status.battle, status.intent = field.observe(ctx, world, sample, root, status.teammates,
                state.field_graph, wall)
            if status.battlefield then
                status.battlefield.rows = M.array(status.battlefield.rows)
                for _, source in pairs(status.battle.sources) do source.rows = M.array(source.rows) end
            end
        else
            state.field_previous = nil
        end
        if state.agent_manager then
            require("lib.hunt.opportunity").publish(ctx, world, sample, status.teammates, status.battle, wall)
        end
    end
    if state.agent_manager then
        status.activity = require("lib.agent.activity").snapshot(ctx, world, paused)
        require("lib.hunt.field_view").publish(ctx, world, state.coordination, status.battle)
    end
    local temporary = root .. "/state.json.tmp"
    local file = io.open(temporary, "w")
    if not file then return false, "state_open_failed" end
    file:write(encode(status), "\n")
    file:close()
    local destination = root .. "/state.json"
    if not os.rename(temporary, destination) then
        if not exists(destination) or not os.remove(destination) or not os.rename(temporary, destination) then
            return false, "state_rename_failed"
        end
        state.rename_retry_count = (state.rename_retry_count or 0) + 1
        if not state.rename_retry_reported_at or now - state.rename_retry_reported_at >= 60 then
            local ok = append_event(root, {ts_ms = os.time() * 1000, type = "io/rename_retry",
                data = {path = "state.json", count = state.rename_retry_count}})
            if ok then state.rename_retry_count, state.rename_retry_reported_at = 0, now end
        end
    end
    -- 秒级墙钟的发布间隔只能作为慢帧线索，不能证明某次恢复耗时过长。
    local published, previous = os.time(), state.last_publish_wall
    if previous and published - previous >= 3
        and (not state.slow_reported_at or published - state.slow_reported_at >= 60) then
        local tick = ctx.tick or {}
        local ok = append_event(root, {ts_ms = published * 1000, type = "tick/slow", data = {
            reason = "unknown", kind = "state_publish_gap", wall_gap_seconds = published - previous,
            session_id = tick.script_id or JSON_NULL, index = tick.index or JSON_NULL,
            delta = tick.delta or JSON_NULL, budget_ms = JSON_NULL, action = status.mode,
        }})
        if ok then state.slow_reported_at = published end
    end
    state.last_publish_wall = published
    state.published_request_id = request_id
    last_publish = now
    state.force_publish = nil

    local remaining = {}
    for _, command in ipairs(receipts_out.drain(ctx)) do
        local receipt_ok, receipt_error = receipt(ctx, command)
        if not receipt_ok then
            remaining[#remaining + 1] = command
            append_event(root, {ts_ms = os.time() * 1000, type = "error", data = {reason = receipt_error, id = command.id}})
        end
    end
    receipts_out.restore(ctx, remaining)
    return true
end

function M.command_result(ctx, id, content)
    local destination = root_for(ctx) .. "/queue/move-results/" .. id
    local temporary = destination .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false end
    local written = file:write(content, "\n")
    local closed = file:close()
    return written and closed and os.rename(temporary, destination)
end

function M.move_result(ctx, id, reason)
    return M.command_result(ctx, id, reason and "rejected=" .. reason or "ok")
end

function M.event(ctx, kind, data)
    if type(kind) ~= "string" or kind == "" then return false, "invalid_event_type" end
    local root = root_for(ctx)
    local ok, reason = append_event(root, {
        ts_ms = os.time() * 1000, type = kind, data = data or {},
    })
    return ok, reason
end

return M
