-- 主控影子意图（T4.2a）：在现有调度旁路发布 intent.*、接收仲裁 decision.*，
-- 仅记录对照事件；不调用动作、不改旧状态、不参与生产调度。
local M = {}

local PLUGIN_PREFIX = "shadow:"
local INTENT_INTERVAL = 1.0
local AUDIT_INTERVAL = 5.0
local INTENT_TTL_MS = 2000
local URGENT_HP_RATIO = 0.3

local function now_of(context)
    return tonumber(context.tick and context.tick.time) or 0
end

local function tick_of(context)
    return tonumber(context.tick and context.tick.index) or 0
end

local function ensure_state(context)
    if type(context) ~= "table" or type(context.state) ~= "table" then return nil end
    local state = context.state.shadow_arbiter
    if not state then
        state = {
            seq = 0,
            last_tick = nil,
            last_key = nil,
            last_urgent = nil,
            last_publish_at = nil,
            last_intent = nil,
            last_decision = nil,
            granted_request = nil,
            last_audit_at = nil,
            decisions = {},
        }
        context.state.shadow_arbiter = state
    end
    return state
end

local function events_api(context)
    local api = context.events
    if type(api) ~= "table" or type(api.publish) ~= "function" then return nil end
    return api
end

-- 审计写 events.jsonl；惰性 require lib.io 便于离线测试替换。
local function audit(context, state, payload, now, force)
    if not force and state.last_audit_at and now - state.last_audit_at < AUDIT_INTERVAL then return end
    local ok_module, io_module = pcall(require, "lib.io")
    if not ok_module or type(io_module) ~= "table" or type(io_module.event) ~= "function" then return end
    state.last_audit_at = now
    pcall(io_module.event, context, "arbiter/shadow", payload)
end

local function resolve_actual(context, actual)
    if type(actual) == "table" then return actual end
    local bot = context.state and context.state.bot or {}
    local character = context.game and context.game.character or {}
    return {
        mode = bot.mode,
        target = bot.target,
        hp = character.hp,
        max_hp = character.max_hp,
        low_supply = bot.supply_requested ~= nil or bot.supply_inflight ~= nil,
        retreating = bot.mode == "retreat",
        growth_takeover = false,
        dead = bot.mode == "dead",
    }
end

local function urgency_of(actual)
    if actual.dead == true then return "dead" end
    local hp, max_hp = actual.hp, actual.max_hp
    if type(hp) == "number" and hp <= 0 then return "dead" end
    if type(hp) == "number" and type(max_hp) == "number" and max_hp > 0 and hp / max_hp <= URGENT_HP_RATIO then
        return "critical"
    end
    if actual.low_supply == true and actual.retreating ~= true then return "supply" end
    return "ok"
end

local function select_intent(actual)
    local urgency = urgency_of(actual)
    if urgency == "dead" then return {kind = "survival", level = "urgent", score = 10} end
    if urgency == "critical" then return {kind = "survival", level = "urgent", score = 8} end
    if urgency == "supply" then return {kind = "survival", level = "urgent", score = 6} end
    if actual.retreating == true then return {kind = "supply", level = "normal", score = 3} end
    if actual.growth_takeover == true then return {kind = "growth", level = "normal", score = 2, exclusive = true} end
    if actual.mode == "hunt" then return {kind = "hunt", level = "normal", score = 2} end
    if actual.mode == "follow" then return {kind = "follow", level = "normal", score = 1} end
    return {kind = "idle", level = "normal", score = 0.5}
end

local function state_key(actual)
    return table.concat({
        tostring(actual.mode),
        tostring(actual.target),
        tostring(actual.low_supply),
        tostring(actual.retreating),
        tostring(actual.growth_takeover),
        urgency_of(actual),
    }, "|")
end

local function intent_payload(state, intent, tick)
    state.seq = state.seq + 1
    return {
        plugin = PLUGIN_PREFIX .. intent.kind,
        request_id = PLUGIN_PREFIX .. intent.kind .. ":" .. tostring(tick) .. ":" .. tostring(state.seq),
        level = intent.level,
        intent = intent.kind,
        score = intent.score,
        exclusive = intent.exclusive == true,
        preemptible = true,
        -- 事件值只支持浅层标量；影子意图不需要动作槽，省略该字段。
    }
end

local function divergence(actual, state)
    local intent = state.last_intent
    if type(intent) ~= "table" then return nil end
    local urgent_actual = urgency_of(actual) ~= "ok"
    if intent.level == "urgent" then
        if not urgent_actual then return nil end
        return state.granted_request ~= intent.request_id
    end
    if not state.granted_request then return nil end
    local granted = state.last_decision and state.last_decision.value
    if type(granted) ~= "table" or granted.request_id ~= state.granted_request then return nil end
    if granted.intent == intent.kind then return false end
    if granted.intent == "supply" and (actual.retreating == true or actual.low_supply == true) then return false end
    if granted.intent == "growth" and actual.growth_takeover == true then return false end
    return true
end

local function step_impl(context, actual)
    local state = ensure_state(context)
    if not state then return false, "state_unavailable" end
    if not events_api(context) then return false, "events_unavailable" end
    local now, tick = now_of(context), tick_of(context)
    if state.last_tick == tick then return true end
    state.last_tick = tick

    actual = resolve_actual(context, actual)
    local intent = select_intent(actual)
    local key = state_key(actual)
    local urgent = intent.level == "urgent"
    local changed = state.last_key ~= key
    local urgent_changed = state.last_urgent ~= (urgent and intent.kind or "ok")
    local due = changed or urgent_changed
    if not due and not urgent and (state.last_publish_at == nil or now - state.last_publish_at >= INTENT_INTERVAL) then
        due = true
    end

    local published = false
    if due then
        local payload = intent_payload(state, intent, tick)
        local api = events_api(context)
        local ok, seq = pcall(api.publish, "intent.shadow", payload,
            {level = intent.level, ttl_ms = INTENT_TTL_MS})
        if ok and seq ~= nil then
            published = true
            state.last_key = key
            state.last_publish_at = now
            state.last_intent = {request_id = payload.request_id, kind = intent.kind, level = intent.level,
                score = intent.score, at = now}
            state.last_urgent = urgent and intent.kind or "ok"
        end
    end

    local audit_payload = {
        actual = actual,
        intent = state.last_intent,
        decision = state.last_decision,
        divergence = divergence(actual, state),
    }
    if published or changed then
        audit(context, state, audit_payload, now, true)
    else
        audit(context, state, audit_payload, now, false)
    end
    return true
end

-- 仲裁 consumer：只记录影子通道的 decision.shadow.* 事件（生产决策不进入）。
function M.consumer(context, event)
    local state = ensure_state(context)
    if not state or type(event) ~= "table" then return false end
    local topic = event.topic
    if type(topic) ~= "string" or topic:sub(1, 16) ~= "decision.shadow." then return false end
    local value = event.value
    if type(value) ~= "table" or type(value.request_id) ~= "string" or value.request_id:sub(1, 7) ~= "shadow:" then
        return false
    end
    local kind = topic:sub(17)
    state.last_decision = {topic = topic, kind = kind, value = value, at = now_of(context)}
    state.decisions[value.request_id] = {kind = kind, value = value}
    if kind == "grant" then
        state.granted_request = value.request_id
    elseif kind == "release" or kind == "preempt" or kind == "yield" then
        if state.granted_request == value.request_id then state.granted_request = nil end
    end
    return true
end

function M.step(context, actual)
    local ok, result, reason = pcall(step_impl, context, actual)
    if not ok then return false, tostring(result) end
    return result, reason
end

-- 只读投影，供调试/测试。
function M.state(context)
    local state = context and context.state and context.state.shadow_arbiter
    return state
end

return M
