package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local plugin_host = require("legacy.lib.plugin_host")

local VALID_ROOT = "bot/legacy/test/fixtures/plugin-root"
local MISSING_ROOT = "bot/legacy/test/fixtures/plugin-root-missing"
local INVALID_ROOT = "bot/legacy/test/fixtures/plugin-root-invalid"
local SESSIONS_ROOT = "bot/legacy/test/fixtures/plugin-root-sessions"
local MISSING_KIND_ROOT = "bot/legacy/test/fixtures/plugin-root-missing-kind"
local UNKNOWN_FIELD_ROOT = "bot/legacy/test/fixtures/plugin-root-unknown-field"
local MISSING_ROLE_ROOT = "bot/legacy/test/fixtures/plugin-root-missing-role"

local function harness(root)
    local started, published, statuses, facts = {}, {}, {}, {}
    local context = {
        tick = {
            time = 0,
            index = 1,
            script_id = "main",
            session_status = function(id) return statuses[id] end,
        },
        plugin_root = root,
        plugin_package_root = "Z:\\opt\\beidou-pilot\\bot",
        state = {},
        events = {
            publish = function(topic, value)
                published[#published + 1] = { topic = topic, value = value }
                return #published
            end,
        },
        plugins = {
            start = function(id, source, package_root)
                started[#started + 1] = { id = id, source = source, package_root = package_root }
                statuses[id] = statuses[id] or { status = "running", error = nil, control_released = false }
                return id
            end,
            stop = function() return true end,
        },
        shared = {
            publish = function(topic, value, ttl, scope)
                facts[#facts + 1] = { topic = topic, value = value, ttl = ttl, scope = scope }
                return true
            end,
        },
    }
    context.facts = facts
    return context, started, published, statuses
end

local function by_topic(published, topic)
    local out = {}
    for _, event in ipairs(published) do
        if event.topic == topic then out[#out + 1] = event.value end
    end
    return out
end

local function step_at(context, now)
    context.tick.time = now
    return plugin_host.step(context)
end

local function last_sessions_fact(context)
    local sessions
    for _, fact in ipairs(context.facts) do
        if fact.topic == "bot.sessions" then sessions = fact.value end
    end
    return sessions
end

local function session_position(started, session_id)
    for index, start in ipairs(started) do
        if start.id == session_id then return index end
    end
end

-- 1. 旧路径：没有注入 plugin_root / context.plugins 时 no-op。
local noop = { state = {}, tick = { time = 0 } }
local ok, reason = plugin_host.step(noop)
assert(ok == false and reason == "plugin_root_unavailable", "missing plugin_root must be a no-op")

-- 2. 清单解析与排序：只启动 enabled 插件，session id 稳定且按 id 排序。
local context, started, published, statuses = harness(VALID_ROOT)
assert(step_at(context, 0) == true)
assert(#started == 1 and started[1].id:match("^%x+$") ~= nil and #started[1].id == 32,
    "enabled plugins start with a 32-hex session id")
assert(started[1].package_root == "Z:\\opt\\beidou-pilot\\bot", "package root is forwarded to Runtime")
assert(started[1].source:find('return "running"', 1, true) ~= nil, "plugin source is read from its entry")
assert(#published == 0, "healthy startup publishes no fault events")
assert(step_at(context, 1) == true and #started == 1, "running plugin is not restarted")

-- 3. 崩溃后 fault + 退避重启；连续故障达到上限后 disabled。
local ctx, starts, events, statuses2 = harness(VALID_ROOT)
step_at(ctx, 0)
local alpha1 = starts[1].id
statuses2[alpha1] = { status = "failed", error = "boom", control_released = true }
step_at(ctx, 0.6)
assert(by_topic(events, "plugin.fault")[1].reason == "boom", "session failure publishes plugin.fault")
step_at(ctx, 1.6)
assert(starts[2] and starts[2].id ~= alpha1, "first backoff restarts after 1s")
statuses2[starts[2].id] = { status = "failed", error = "boom2", control_released = true }
step_at(ctx, 2.2)
step_at(ctx, 4.2)
assert(starts[3], "second backoff restarts after 2s")
statuses2[starts[3].id] = { status = "failed", error = "boom3", control_released = true }
step_at(ctx, 4.8)
step_at(ctx, 8.8)
assert(starts[4], "third backoff restarts after 4s")
statuses2[starts[4].id] = { status = "failed", error = "boom4", control_released = true }
step_at(ctx, 9.4)
local disabled = by_topic(events, "plugin.disabled")
assert(#disabled == 1 and disabled[1].plugin == "alpha", "exhausted restarts disable the plugin")
step_at(ctx, 30)
assert(#starts == 4, "disabled plugin is not restarted")

-- 4. 会话结束但输入尚未释放时先等待，确认放键后才计故障。
local ctx2, starts2, events2, statuses3 = harness(VALID_ROOT)
step_at(ctx2, 0)
local alpha_drain = starts2[1].id
statuses3[alpha_drain] = { status = "failed", error = "drain", control_released = false }
step_at(ctx2, 0.6)
assert(#by_topic(events2, "plugin.fault") == 0, "unreleased session is not treated as fault yet")
statuses3[alpha_drain].control_released = true
step_at(ctx2, 0.7)
assert(#by_topic(events2, "plugin.fault") == 1, "released failed session counts as fault")

-- 5. 源缺失：plugin.invalid，退避重试后禁用，不调用 start。
local ctx3, starts3, events3 = harness(MISSING_ROOT)
for _, now in ipairs({ 0, 1, 3, 7 }) do step_at(ctx3, now) end
assert(#starts3 == 0, "missing source never reaches start")
local invalid = by_topic(events3, "plugin.invalid")
assert(#invalid == 4 and invalid[1].plugin == "missing", "missing source is reported as plugin.invalid")
assert(#by_topic(events3, "plugin.disabled") == 1, "missing source eventually disables after retries")

-- 6. 清单非法：plugin.invalid + 退避，最终禁用清单。
local ctx4, starts4, events4 = harness(INVALID_ROOT)
for _, now in ipairs({ 0, 1, 3, 7 }) do step_at(ctx4, now) end
assert(#starts4 == 0, "invalid manifest never starts plugins")
local invalid4 = by_topic(events4, "plugin.invalid")
assert(#invalid4 == 4 and invalid4[1].plugin == "manifest", "invalid manifest is reported")
assert(invalid4[1].reason == "invalid:invalid_enabled:alpha", "invalid enabled value is the reported reason")
assert(#by_topic(events4, "plugin.disabled") == 1 and by_topic(events4, "plugin.disabled")[1].plugin == "manifest",
    "invalid manifest disables after retries")

-- 7. start 抛错时主机不抛出，转为 fault 并退避。
local ctx5, _, events5 = harness(VALID_ROOT)
ctx5.plugins.start = function() error("start exploded") end
assert(step_at(ctx5, 0) == true, "host never throws on plugin start errors")
assert(by_topic(events5, "plugin.fault")[1].reason:find("start exploded", 1, true) ~= nil,
    "start error is converted to plugin.fault")
step_at(ctx5, 1)
assert(#by_topic(events5, "plugin.fault") == 2, "start failures follow the same backoff")

-- 8. 会话条目（role/kind 声明）由插件主机启动与监督：启动顺序、会话事实发布、
--    故障退避重启与 handoff done 预期退出；普通插件由同一主机按清单 id 发布。
local ctx6, starts6, events6, statuses6 = harness(SESSIONS_ROOT)
assert(step_at(ctx6, 0) == true)
assert(#starts6 == 2 and starts6[1].id:match("^%x+$") ~= nil and starts6[1].id ~= starts6[2].id,
    "session and plain plugin entries start in manifest order")
assert(starts6[1].source:find('return "running"', 1, true) ~= nil,
    "session entry source is read from the package root")
assert(#by_topic(events6, "plugin.invalid") == 0 and #by_topic(events6, "plugin.fault") == 0)
local sessions6 = last_sessions_fact(ctx6)
local survival6 = starts6[1].id
assert(sessions6 and sessions6.managed == "1" and sessions6.survival == survival6,
    "the host publishes session entries under their role key")
assert(sessions6.alpha == starts6[2].id, "the host publishes plain plugins under their manifest id")
statuses6[survival6] = { status = "running", error = nil, control_released = false }
step_at(ctx6, 1)
assert(#starts6 == 2, "healthy sessions are not restarted")
statuses6[survival6] = { status = "failed", error = "survival fault", control_released = true }
step_at(ctx6, 1.6)
assert(by_topic(events6, "plugin.fault")[1].plugin == "survival", "session fault publishes plugin.fault")
step_at(ctx6, 2.6)
assert(#starts6 == 3, "session fault restarts with backoff")
statuses6[starts6[3].id] = { status = "completed", return_value = "done",
    return_reason = "supply_handoff", control_released = true }
step_at(ctx6, 3.2)
assert(by_topic(events6, "plugin.done")[1].plugin == "survival",
    "expected handoff exit publishes plugin.done")
step_at(ctx6, 5.2)
assert(#starts6 == 3, "expected handoff exit must not be restarted")

-- 9. 非法清单负例：旧 legacy 字段（未知键）、缺 role、缺 kind 都让整份清单无效，
--    不启动任何插件并退避禁用；错误原因按新契约发布到 plugin.invalid。
local invalid_manifests = {
    {root = UNKNOWN_FIELD_ROOT, reason = "invalid:unknown_field:legacy"},
    {root = MISSING_ROLE_ROOT, reason = "invalid:missing_role:idle"},
    {root = MISSING_KIND_ROOT, reason = "invalid:missing_kind:idle"},
}
for _, case in ipairs(invalid_manifests) do
    local ctx7, starts7, events7 = harness(case.root)
    for _, now in ipairs({ 0, 1, 3, 7 }) do step_at(ctx7, now) end
    assert(#starts7 == 0, case.root .. " must not start plugins")
    local invalid7 = by_topic(events7, "plugin.invalid")
    assert(#invalid7 == 4 and invalid7[1].plugin == "manifest", case.root .. " is reported as invalid manifest")
    assert(invalid7[1].reason == case.reason, case.root .. " reason must be " .. case.reason)
    assert(by_topic(events7, "plugin.disabled")[1].plugin == "manifest",
        case.root .. " disables after retries")
end

-- 10. 仓库公共清单契约：清单只声明插件主机启动的会话与普通插件；8 个会话条目
--     按 role/kind 声明，growth_admission 是普通插件，启动顺序与 bot.sessions 键固定。
local ctx8, starts8, events8 = harness("bot/legacy")
assert(step_at(ctx8, 0) == true)
assert(#by_topic(events8, "plugin.invalid") == 0, "public manifest must parse without faults")
assert(#starts8 == 9, "public manifest starts 8 session entries and the growth_admission plugin")
local sessions8 = last_sessions_fact(ctx8)
assert(sessions8 and sessions8.managed == "1", "public manifest publishes managed sessions")
local session_keys = {"survival", "idle", "navigate", "follow", "hunt", "equipment", "ap", "sp"}
local previous_position = 0
for _, key in ipairs(session_keys) do
    assert(type(sessions8[key]) == "string" and #sessions8[key] == 32,
        "bot.sessions must contain the " .. key .. " session")
    local position = session_position(starts8, sessions8[key])
    assert(position and position > previous_position,
        "session start order must follow manifest order at " .. key)
    previous_position = position
end
assert(sessions8.growth_admission == starts8[9].id,
    "plain plugins start after ordered sessions and keep the manifest id key")

print("plugin host tests passed")
