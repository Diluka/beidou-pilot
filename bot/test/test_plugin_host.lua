package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local plugin_host = require("lib.plugin_host")

local VALID_ROOT = "bot/test/fixtures/plugin-root"
local MISSING_ROOT = "bot/test/fixtures/plugin-root-missing"
local INVALID_ROOT = "bot/test/fixtures/plugin-root-invalid"
local LEGACY_ROOT = "bot/test/fixtures/plugin-root-legacy"
local LEGACY_INVALID_ROOT = "bot/test/fixtures/plugin-root-legacy-invalid"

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

-- 1. 旧路径：没有注入 plugin_root / context.plugins 时 no-op。
local noop = { state = {}, tick = { time = 0 } }
local ok, reason = plugin_host.step(noop)
assert(ok == false and reason == "plugin_root_unavailable", "missing plugin_root must be a no-op")

-- 2. 清单解析与排序：只启动 enabled 插件，session id 稳定且按 id 排序。
local context, started, published, statuses = harness(VALID_ROOT)
assert(step_at(context, 0) == true)
assert(#started == 1 and started[1].id == "plugin:alpha:1", "enabled plugins start in id order")
assert(started[1].package_root == "Z:\\opt\\beidou-pilot\\bot", "package root is forwarded to Runtime")
assert(started[1].source:find('return "running"', 1, true) ~= nil, "plugin source is read from its entry")
assert(#published == 0, "healthy startup publishes no fault events")
assert(step_at(context, 1) == true and #started == 1, "running plugin is not restarted")

-- 3. 崩溃后 fault + 退避重启；连续故障达到上限后 disabled。
local ctx, starts, events, statuses2 = harness(VALID_ROOT)
step_at(ctx, 0)
statuses2["plugin:alpha:1"] = { status = "failed", error = "boom", control_released = true }
step_at(ctx, 0.6)
assert(by_topic(events, "plugin.fault")[1].reason == "boom", "session failure publishes plugin.fault")
step_at(ctx, 1.6)
assert(starts[2] and starts[2].id == "plugin:alpha:2", "first backoff restarts after 1s")
statuses2["plugin:alpha:2"] = { status = "failed", error = "boom2", control_released = true }
step_at(ctx, 2.2)
step_at(ctx, 4.2)
assert(starts[3] and starts[3].id == "plugin:alpha:3", "second backoff restarts after 2s")
statuses2["plugin:alpha:3"] = { status = "failed", error = "boom3", control_released = true }
step_at(ctx, 4.8)
step_at(ctx, 8.8)
assert(starts[4] and starts[4].id == "plugin:alpha:4", "third backoff restarts after 4s")
statuses2["plugin:alpha:4"] = { status = "failed", error = "boom4", control_released = true }
step_at(ctx, 9.4)
local disabled = by_topic(events, "plugin.disabled")
assert(#disabled == 1 and disabled[1].plugin == "alpha", "exhausted restarts disable the plugin")
step_at(ctx, 30)
assert(#starts == 4, "disabled plugin is not restarted")

-- 4. 会话结束但输入尚未释放时先等待，确认放键后才计故障。
local ctx2, _, events2, statuses3 = harness(VALID_ROOT)
step_at(ctx2, 0)
statuses3["plugin:alpha:1"] = { status = "failed", error = "drain", control_released = false }
step_at(ctx2, 0.6)
assert(#by_topic(events2, "plugin.fault") == 0, "unreleased session is not treated as fault yet")
statuses3["plugin:alpha:1"].control_released = true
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

-- 8. legacy 条目（survival/behavior/growth）由插件主机启动与监督：启动顺序、
--    会话事实发布、故障退避重启与 handoff done 预期退出。
local ctx6, starts6, events6, statuses6 = harness(LEGACY_ROOT)
assert(step_at(ctx6, 0) == true)
assert(#starts6 == 2 and starts6[1].id == "plugin:survival:1"
    and starts6[2].id == "plugin:alpha:2", "enabled legacy entries start in manifest order")
assert(starts6[1].source:find("return \"running\"", 1, true) ~= nil,
    "legacy entry source is read from the package root")
assert(#by_topic(events6, "plugin.invalid") == 0 and #by_topic(events6, "plugin.fault") == 0)
local sessions6
for _, fact in ipairs(ctx6.facts) do
    if fact.topic == "bot.sessions" then sessions6 = fact.value end
end
assert(sessions6 and sessions6.managed == "1" and sessions6.survival == "plugin:survival:1",
    "the host publishes discovered legacy session ids")
statuses6["plugin:survival:1"] = { status = "running", error = nil, control_released = false }
step_at(ctx6, 1)
assert(#starts6 == 2, "healthy legacy sessions are not restarted")
statuses6["plugin:survival:1"] = { status = "failed", error = "survival fault", control_released = true }
step_at(ctx6, 1.6)
assert(by_topic(events6, "plugin.fault")[1].plugin == "survival", "legacy session fault publishes plugin.fault")
step_at(ctx6, 2.6)
assert(#starts6 == 3 and starts6[3].id == "plugin:survival:3", "legacy fault restarts with backoff")
statuses6["plugin:survival:3"] = { status = "completed", return_value = "done",
    return_reason = "supply_handoff", control_released = true }
step_at(ctx6, 3.2)
assert(by_topic(events6, "plugin.done")[1].plugin == "survival",
    "expected handoff exit publishes plugin.done")
step_at(ctx6, 5.2)
assert(#starts6 == 3, "expected handoff exit must not be restarted")

-- 9. 非法 legacy 清单（behavior 缺 kind）：整份无效，不启动任何插件并退避禁用。
local ctx7, starts7, events7 = harness(LEGACY_INVALID_ROOT)
for _, now in ipairs({ 0, 1, 3, 7 }) do step_at(ctx7, now) end
assert(#starts7 == 0, "invalid legacy manifest never starts plugins")
local invalid7 = by_topic(events7, "plugin.invalid")
assert(#invalid7 == 4 and invalid7[1].plugin == "manifest", "invalid legacy manifest is reported")
assert(by_topic(events7, "plugin.disabled")[1].plugin == "manifest", "invalid legacy manifest disables after retries")

print("plugin host tests passed")
