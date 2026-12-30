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
        session_id = true, character_id = true, move_kind = true,
        avoid_damage = true, mode = true, object_ids = true, mob_ids = true,
        skill_id = true, area_skill_id = true, map_id = true,
        proximity_range = true, hp_floor = true,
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
        and fields.kind ~= "combat" and fields.kind ~= "kpq" then
        return fields, "unknown_kind"
    end
    if fields.area_skill_id and fields.kind ~= "hunt" then return fields, "unknown_field" end
    if fields.kind == "kpq" and fields.target then return fields, "unknown_field" end
    if (fields.map_id or fields.mob_ids) and fields.kind ~= "hunt" and fields.kind ~= "combat" then
        return fields, "unknown_field"
    end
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
        elseif fields.move_kind ~= "npc" and fields.move_kind ~= "point" and fields.move_kind ~= "player"
            and fields.move_kind ~= "portal" then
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
        or fields.skill_id or fields.proximity_range or fields.hp_floor or fields.region_left
        or ((fields.session_id or fields.character_id)
        and fields.kind ~= "revive" and fields.kind ~= "supply" and fields.kind ~= "stop" and fields.kind ~= "stay") then
        return fields, "unknown_field"
    end
    local ttl = fields.ttl and tonumber(fields.ttl)
    if ttl == nil or ttl ~= ttl or ttl < 0 or ttl == math.huge or ttl == -math.huge then
        return fields, "invalid_ttl"
    end
    -- 来源白名单：host 为宿主适配器（当前 Web 控制台与 tools/botctl 共用），cli 为
    -- 命令库 CLI，web/chat 为后续独立适配器预留；来源只用于审计与回执定位。
    if fields.source ~= "host" and fields.source ~= "cli"
        and fields.source ~= "web" and fields.source ~= "chat" then
        return fields, "invalid_source"
    end
    local created = tonumber(fields.created_ms)
    if ttl > 0 and (not created or created ~= created or created < 0 or created == math.huge) then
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
    return true
end

function M.poll(ctx, now)
    local root = root_for(ctx)
    local commands = {}
    for slot = 1, 8 do
        local path = root .. "/queue/slot" .. slot .. ".cmd"
        local claimed = root .. "/queue/slot" .. slot .. ".processing"
        local processing = exists(claimed)
        local interrupted = processing and not inflight[claimed]
        local acquired = false
        if not processing and exists(path) then acquired = os.rename(path, claimed) and true or false end
        if acquired or interrupted then
            local fields, parse_error = parse_command(claimed)
            local id = fields and fields.id
            if id and id:match("^[%w_-]+$") then
                local command = fields
                command._path = claimed
                if recent_ids[id] or exists(root .. "/queue/done/" .. id)
                    or exists(root .. "/queue/rejected/" .. id) then
                    command._ok, command._reason, command._skip_receipt = false, "duplicate_id", true
                    os.remove(claimed)
                elseif interrupted then
                    command._ok, command._reason = false, "interrupted"
                    remember(id)
                elseif parse_error then
                    command._ok, command._reason = false, parse_error
                    remember(id)
                elseif command.ttl > 0 and os.time() * 1000 - command.created_ms >= command.ttl * 1000 then
                    command._ok, command._reason = false, "expired"
                    remember(id)
                else
                    command._ok = true
                    remember(id)
                end
                if not command._skip_receipt then inflight[claimed] = true end
                commands[#commands + 1] = command
            else
                os.remove(claimed)
            end
        end
    end
    return commands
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

function M.publish(ctx, world, now, mode)
    local bot = ctx.state and ctx.state.bot or {}
    local wall = mode == "agent" and ctx.state and support.wall(ctx.state, now, os.time())
    local force = ctx.state and (ctx.state.force_publish or ctx.state.opportunity_live
        and ctx.state.opportunity_live.management ~= ctx.state.management)
    if not force and last_publish ~= nil and now - last_publish < 1 then
        if mode == "agent" and ctx.state and ctx.state.opportunity_live then
            require("lib.hunt.opportunity").recheck(ctx)
        end
        if mode == "agent" and ctx.state and ctx.state.field_live then
            require("lib.hunt.field_view").recheck(ctx)
        end
        return true
    end

    local character = world.character or {}
    local status = {
        schema = 1, ts_ms = os.time() * 1000,
        session_id = ctx.tick and ctx.tick.script_id or JSON_NULL,
        version = "bot-0.1.0", mode = mode or "unknown",
        map_id = world.map_id or JSON_NULL, scene_generation = world.scene_generation or JSON_NULL,
        x = character.x or JSON_NULL, y = character.y or JSON_NULL,
        hp = character.hp or JSON_NULL, max_hp = character.max_hp or JSON_NULL,
        mp = character.mp or JSON_NULL, max_mp = character.max_mp or JSON_NULL,
        target = bot.target or JSON_NULL, last_command = bot.last_command or JSON_NULL,
        last_error = bot.last_error or JSON_NULL,
        maintenance = ctx.state and ctx.state.maintenance,
        management = ctx.state and ctx.state.management,
        condition = ctx.state and ctx.state.condition_report,
        profession = ctx.state and ctx.state.profession_report,
        rewards = ctx.state and ctx.state.rewards_report,
        dialog_recovery = ctx.state and ctx.state.dialog_recovery,
        kpq = ctx.state and ctx.state.kpq,
        coordination = ctx.state and coordination_snapshot(ctx.state.coordination),
        uptime_s = now - (ctx.state and ctx.state.started_at or now),
    }
    local root = root_for(ctx)
    if mode == "agent" and ctx.state then
        status.chat_actor = {
            name = character.name, level = character.level, job = character.job,
            enabled = ctx.state.chat_enabled == true,
        }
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
    end
    if mode == "agent" and status.coordination and ctx.state.support_activity then
        local sample = ctx.state.coordination
        status.support = support.local_state(ctx, world, sample)
        if status.support then status.support.states = M.array(status.support.states) end
        status.teammates = support.receive(ctx, world, sample, root, now, wall, status.support)
        -- 只在真正发布的这一拍采样。共享的空间格也使用本模块的编码器，故在装载完成后取模块。
        if status.support and ctx.state.field_graph then
            local field = require("lib.hunt.battlefield")
            status.battlefield, status.battle, status.intent = field.observe(ctx, world, sample, root, status.teammates,
                ctx.state.field_graph, wall)
            if status.battlefield then
                status.battlefield.rows = M.array(status.battlefield.rows)
                for _, source in pairs(status.battle.sources) do source.rows = M.array(source.rows) end
            end
        else
            ctx.state.field_previous = nil
        end
        if ctx.state.agent_manager then
            require("lib.hunt.opportunity").publish(ctx, world, sample, status.teammates, status.battle, wall)
        end
    end
    if mode == "agent" and ctx.state and ctx.state.agent_manager then
        require("lib.hunt.field_view").publish(ctx, world, ctx.state.coordination, status.battle)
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
        local state = ctx.state
        if state then
            state.rename_retry_count = (state.rename_retry_count or 0) + 1
            if not state.rename_retry_reported_at or now - state.rename_retry_reported_at >= 60 then
                local ok = append_event(root, {ts_ms = os.time() * 1000, type = "io/rename_retry",
                    data = {path = "state.json", count = state.rename_retry_count}})
                if ok then state.rename_retry_count, state.rename_retry_reported_at = 0, now end
            end
        end
    end
    if ctx.state then
        -- os.time is second-resolution: a three-second difference is only a
        -- coarse publication-gap candidate, never proof of a slow resume.
        local wall = os.time()
        local previous = ctx.state.last_publish_wall
        if previous and wall - previous >= 3
            and (not ctx.state.slow_reported_at or wall - ctx.state.slow_reported_at >= 60) then
            local tick = ctx.tick or {}
            local action = ctx.state.travel and "travel" or ctx.state.hunt_action
                or mode or "unknown"
            local ok = append_event(root, {ts_ms = wall * 1000, type = "tick/slow", data = {
                reason = "unknown", kind = "state_publish_gap", wall_gap_seconds = wall - previous,
                session_id = tick.script_id or JSON_NULL, index = tick.index or JSON_NULL,
                delta = tick.delta or JSON_NULL, budget_ms = JSON_NULL, action = action,
            }})
            if ok then ctx.state.slow_reported_at = wall end
        end
        ctx.state.last_publish_wall = wall
    end
    last_publish = now
    if ctx.state then ctx.state.force_publish = nil end

    local remaining = {}
    for _, command in ipairs(receipts_out.drain(ctx)) do
        local receipt_ok, receipt_error = receipt(ctx, command)
        if not receipt_ok then
            remaining[#remaining + 1] = command
            bot.last_error = receipt_error
            append_event(root, {ts_ms = os.time() * 1000, type = "error", data = {reason = receipt_error, id = command.id}})
        end
    end
    receipts_out.restore(ctx, remaining)
    return true
end

function M.move_result(ctx, id, reason)
    local destination = root_for(ctx) .. "/queue/move-results/" .. id
    local temporary = destination .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then return false end
    local written = file:write(reason and "rejected=" .. reason .. "\n" or "ok\n")
    local closed = file:close()
    return written and closed and os.rename(temporary, destination)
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
