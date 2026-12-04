-- Internal per-map snapshots. A workbench has one writer and supplies the maps directory.
local M = {}
local FILE_LIMIT, CONTEXT_LIMIT, TEMPLATE_LIMIT, RETAIN_DAYS = 256 * 1024, 3, 8, 14
local MAX_DEPTH = 10 -- root through mob_templates, excluding numeric leaves
local MAX_SAFE_INTEGER = 9007199254740991 -- exact for JSON consumers using doubles
local SAFE_KEY = "[A-Za-z0-9_:%-.]+"

local function number(v)
    return type(v) == "number" and v >= 0 and v < math.huge
end

local function integer(v)
    return type(v) == "number" and v >= -MAX_SAFE_INTEGER and v <= MAX_SAFE_INTEGER and v % 1 == 0
end

local function natural(v)
    return integer(v) and v >= 0
end

local function day_key(key)
    if type(key) ~= "string" or not key:match("^-?[0-9]+$") then return false end
    local v = tonumber(key)
    return integer(v) and string.format("%d", v) == key
end

local function id_key(key)
    return day_key(key) and tonumber(key) >= 0
end

local function context_key(key)
    return type(key) == "string" and key:match("^" .. SAFE_KEY .. "$") ~= nil
end

local function optional(check)
    return function(value) return value == nil or check(value) end
end

local function object(fields)
    return function(value, bounded)
        if type(value) ~= "table" then return false end
        for key in pairs(value) do
            if not fields[key] then return false end
        end
        for key, check in pairs(fields) do
            if not check(value[key], bounded) then return false end
        end
        return true
    end
end

local function dictionary(check_key, check_value, limit)
    return function(value, bounded)
        if type(value) ~= "table" then return false end
        local count = 0
        for key, child in pairs(value) do
            count = count + 1
            if (bounded and limit and count > limit) or not check_key(key) or not check_value(child, bounded) then
                return false
            end
        end
        return true
    end
end

local valid_target = object{
    samples = natural, hp_drop_percent = optional(number), hp_drop_samples = optional(natural),
    mob_templates = dictionary(id_key, natural, TEMPLATE_LIMIT),
}
local valid_bucket = object{
    dwell_s = number, visits = natural, exp_s = number, exp_delta_observed = optional(number),
    exp_samples = natural, unknown_exp_samples = natural, targets = dictionary(id_key, valid_target),
}
local valid_platform = object{days = dictionary(day_key, valid_bucket, RETAIN_DAYS)}
local valid_context = object{platforms = dictionary(id_key, valid_platform)}
local valid_doc = object{
    schema = function(v) return v == 1 end,
    map_id = natural, updated_at_ms = natural, contexts = dictionary(context_key, valid_context, CONTEXT_LIMIT),
}

-- The snapshot JSON subset has only objects with literal ASCII keys and finite
-- numbers. No string values, escape sequences, duplicate keys, or evaluation.
local function decode(text)
    local i = 1
    local function whitespace()
        local _, last = text:find("^[ \t\r\n]*", i)
        i = last + 1
    end
    local function value(depth)
        whitespace()
        if text:sub(i, i) ~= "{" then
            local _, last = text:find("^-?[0-9]+", i)
            if not last or text:sub(i, last):match("^-?0[0-9]") then return nil end
            local _, fraction = text:find("^%.[0-9]+", last + 1)
            local mantissa_end = fraction or last
            local _, exponent = text:find("^[eE][+-]?[0-9]+", mantissa_end + 1)
            last = exponent or mantissa_end
            local parsed = tonumber(text:sub(i, last))
            -- Underflow must not turn a measured nonzero value into a known zero.
            if parsed == 0 and text:sub(i, mantissa_end):find("[1-9]") then return nil end
            i = last + 1
            return parsed
        end
        if depth > MAX_DEPTH then return nil end
        local result = {}
        i = i + 1; whitespace()
        if text:sub(i, i) == "}" then i = i + 1; return result end
        while true do
            local _, last, key = text:find('^"(' .. SAFE_KEY .. ')"', i)
            if not key or result[key] ~= nil then return nil end
            i = last + 1; whitespace()
            if text:sub(i, i) ~= ":" then return nil end
            i = i + 1
            result[key] = value(depth + 1)
            if result[key] == nil then return nil end
            whitespace()
            local separator = text:sub(i, i)
            i = i + 1
            if separator == "}" then return result end
            if separator ~= "," then return nil end
            whitespace()
        end
    end
    local decoded = value(1)
    if decoded == nil then return nil end
    whitespace()
    if i > #text then return decoded end
end

local function keys(entries)
    local list = {}
    for key in pairs(entries) do list[#list + 1] = key end
    return list
end

local function encode(value)
    if type(value) == "number" then
        if math.type(value) == "integer" then return tostring(value) end
        -- Retain floating-point round-trip precision and use the JSON decimal point.
        return (string.format("%.17g", value):gsub(",", "."))
    end
    local sorted, entries = keys(value), {}
    table.sort(sorted)
    for i, key in ipairs(sorted) do
        entries[i] = '"' .. key .. '":' .. encode(value[key])
    end
    return "{" .. table.concat(entries, ",") .. "}"
end

local function read_file(path)
    local file, err, code = io.open(path, "rb")
    if not file then
        if code == 2 then return nil end -- ENOENT, including on Windows
        return nil, "open_failed: " .. tostring(err)
    end
    local data, read_err = file:read(FILE_LIMIT + 1)
    local closed, close_err = file:close()
    if read_err or not closed then return nil, "read_failed: " .. tostring(read_err or close_err) end
    return data or "" -- EOF without a byte is an invalid snapshot, not a missing file
end

local function recovery_reason(backup)
    local content, err = read_file(backup)
    if err then return err end
    if content then return "recovery_required: " .. backup end
end

function M.load(root, map_id)
    if not natural(map_id) then return nil, "invalid_map_id" end
    local path = root .. "/" .. string.format("%d", map_id) .. ".json"
    -- Preserve an interrupted replacement for explicit operator recovery, even
    -- if both files exist (the new snapshot may have installed before cleanup).
    local recovery = recovery_reason(path .. ".bak")
    if recovery then return nil, recovery end
    local text, err = read_file(path)
    if err then return nil, err end
    local empty = {schema = 1, map_id = map_id, updated_at_ms = 0, contexts = {}}
    if not text then return empty end
    local doc = #text <= FILE_LIMIT and decode(text) or nil
    if not valid_doc(doc, true) or doc.map_id ~= map_id then return empty, "invalid_snapshot" end
    return doc
end

function M.expire(doc, day)
    for key, context in pairs(doc.contexts) do
        for platform_key, platform in pairs(context.platforms) do
            for bucket_key in pairs(platform.days) do
                local bucket_day = tonumber(bucket_key)
                if bucket_day < day - (RETAIN_DAYS - 1) or bucket_day > day then platform.days[bucket_key] = nil end
            end
            if not next(platform.days) then context.platforms[platform_key] = nil end
        end
        if not next(context.platforms) then doc.contexts[key] = nil end
    end
end

local function better_coverage(a, b)
    if a.latest ~= b.latest then return a.latest > b.latest end
    if a.dwell ~= b.dwell then return a.dwell > b.dwell end
    return a.key < b.key
end

local function trim(doc, day, preferred_key)
    local ranked = {}
    for key, context in pairs(doc.contexts) do
        local rank = {key = key, preferred = key == preferred_key, latest = -math.huge, dwell = 0.0, stands = {}}
        ranked[#ranked + 1] = rank
        local platforms = keys(context.platforms)
        table.sort(platforms) -- fixed summation order for fractional dwell times
        for _, platform_key in ipairs(platforms) do
            local stand = {key = platform_key, latest = -math.huge, dwell = 0.0}
            rank.stands[#rank.stands + 1] = stand
            local days = context.platforms[platform_key].days
            for bucket_day = day - (RETAIN_DAYS - 1), day do
                local bucket = days[string.format("%d", bucket_day)]
                if bucket then
                    stand.latest, stand.dwell = bucket_day, stand.dwell + bucket.dwell_s
                    for _, target in pairs(bucket.targets) do
                        local templates = target.mob_templates
                        local best = keys(templates)
                        if #best > TEMPLATE_LIMIT then
                            table.sort(best, function(a, b)
                                if templates[a] ~= templates[b] then return templates[a] > templates[b] end
                                return tonumber(a) < tonumber(b)
                            end)
                            for i = TEMPLATE_LIMIT + 1, #best do templates[best[i]] = nil end
                        end
                    end
                end
            end
            rank.latest, rank.dwell = math.max(rank.latest, stand.latest), rank.dwell + stand.dwell
        end
    end
    table.sort(ranked, function(a, b)
        if a.preferred ~= b.preferred then return a.preferred end
        return better_coverage(a, b)
    end)
    for i = #ranked, CONTEXT_LIMIT + 1, -1 do
        doc.contexts[ranked[i].key], ranked[i] = nil, nil
    end

    local content = encode(doc) .. "\n"
    if #content <= FILE_LIMIT then return content end
    local bytes = #content
    local function discard(entries, key)
        local child = entries[key]
        entries[key] = nil
        -- Removing a member also removes its separator if another member remains.
        bytes = bytes - (#key + 3 + #encode(child) + (next(entries) and 1 or 0))
    end
    for i = #ranked, 2, -1 do
        discard(doc.contexts, ranked[i].key)
        if bytes <= FILE_LIMIT then return encode(doc) .. "\n" end
    end
    local best = ranked[1]
    local platforms = doc.contexts[best.key].platforms
    table.sort(best.stands, better_coverage)
    for i = #best.stands, 2, -1 do
        discard(platforms, best.stands[i].key)
        if bytes <= FILE_LIMIT then return encode(doc) .. "\n" end
    end
    -- Even one dense stand may exceed the cap. Preserve its aggregate day
    -- buckets; drop least recent and least sampled target detail first.
    local days = platforms[best.stands[1].key].days
    local targets = {}
    for day_string, bucket in pairs(days) do
        for key, target in pairs(bucket.targets) do
            targets[#targets + 1] = {day = tonumber(day_string), key = key, samples = target.samples, entries = bucket.targets}
        end
    end
    table.sort(targets, function(a, b)
        if a.day ~= b.day then return a.day < b.day end
        if a.samples ~= b.samples then return a.samples < b.samples end
        return tonumber(a.key) > tonumber(b.key)
    end)
    for _, target in ipairs(targets) do
        discard(target.entries, target.key)
        if bytes <= FILE_LIMIT then return encode(doc) .. "\n" end
    end
end

function M.save(root, doc, day, preferred_key)
    if not integer(day) then return false, "invalid_day" end
    if not valid_doc(doc, false) then return false, "invalid_snapshot" end
    local path = root .. "/" .. string.format("%d", doc.map_id) .. ".json"
    local temporary, backup = path .. ".tmp", path .. ".bak"
    local recovery = recovery_reason(backup)
    if recovery then return false, recovery end
    M.expire(doc, day)
    local content = trim(doc, day, preferred_key)
    if not content then return false, "snapshot_too_large" end

    local file, err = io.open(temporary, "wb")
    if not file then return false, "open_failed: " .. tostring(err) end
    local written, write_err = file:write(content)
    local closed, close_err = file:close()
    if not written or not closed then
        os.remove(temporary)
        return false, "write_failed: " .. tostring(write_err or close_err)
    end

    local renamed, rename_err = os.rename(temporary, path)
    if renamed then return true end
    if package.config:sub(1, 1) == "\\" then
        local current, read_err = read_file(path)
        if read_err then os.remove(temporary); return false, read_err end
        if current and os.rename(path, backup) then
            -- Windows rename cannot replace an existing file. The destination is
            -- briefly absent while moved aside; restore the backup on failure.
            renamed, rename_err = os.rename(temporary, path)
            if not renamed then
                if not os.rename(backup, path) then
                    os.remove(temporary)
                    return false, "recovery_required: " .. backup
                end
            else
                if not os.remove(backup) then return false, "recovery_required: " .. backup end
                return true
            end
        end
    end
    os.remove(temporary)
    return false, "rename_failed: " .. tostring(rename_err)
end

return M
