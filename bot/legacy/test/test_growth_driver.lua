package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R2：成长 admission 调度插件契约。插件会话只选择窗口并发布
-- bot.growth_lane/bot.growth_admission 事实；主控不再调用 growth_admission.step。
local source_file = assert(io.open("bot/legacy/plugins/growth_admission/main.lua", "r"))
local source = source_file:read("*a")
source_file:close()
local environment = setmetatable({}, {__index = _G})
local chunk = assert(load(source, "growth_admission_driver", "t", environment))
chunk()
local driver_main = environment.main
assert(type(driver_main) == "function", "driver entry must define main")

local function fake_context()
    local facts, published = {}, {}
    local sessions = {managed = "1", equipment = "eq-1", ap = "ap-1", sp = "sp-1"}
    facts["bot.sessions"] = {session_id = "main", value = sessions}
    facts["bot.controller_context"] = {session_id = "main", value = {
        controller_session_id = "main", kind = "idle", phase = nil, status = "ready", character_id = 7,
        scene_generation = 5, growth_blocked = 0}}
    facts["bot.growth.ap"] = {session_id = "ap-1", value = {demand = true, character_id = 7, scene_generation = 5}}
    facts["bot.growth.equipment"] = {session_id = "eq-1", value = {demand = false, character_id = 7, scene_generation = 5}}
    facts["bot.growth.sp"] = {session_id = "sp-1", value = {demand = false, character_id = 7, scene_generation = 5}}
    local statuses = {["ap-1"] = {status = "running", control_released = true},
        ["eq-1"] = {status = "running", control_released = true},
        ["sp-1"] = {status = "running", control_released = true}}
    local context = {
        state = {},
        bot_root = "tmp/bot-growth-driver",
        tick = {script_id = "driver", time = 10, scene_generation = 5,
            control_release_pending = false,
            session_status = function(id) return statuses[id] end},
        shared = {
            read = function(topic) return facts[topic] end,
            publish = function(topic, value, ttl, scope)
                assert(type(value) == "boolean" or type(value) == "table")
                if type(value) == "table" then
                    for _, field in pairs(value) do
                        assert(type(field) ~= "table", "shared facts stay flat")
                    end
                end
                facts[topic] = {session_id = "driver", value = value}
                published[#published + 1] = {topic = topic, value = value, ttl = ttl, scope = scope}
                return true
            end,
        },
        game = {
            world = {ready = true, map_id = 1, scene_generation = 5},
            character = {id = 7, hp = 10, max_hp = 10, mp = 10, max_mp = 10},
            player = {status = function()
                return {held = {}, slots = {item = {}, transaction = {}}}
            end},
        },
    }
    return context, facts, published, statuses
end

local context, facts, published = fake_context()
context.tick.time = 11
assert(driver_main(context) == true)
context.tick.time = 12
assert(driver_main(context) == true)
local lane
for _, fact in ipairs(published) do
    if fact.topic == "bot.growth_lane" then lane = fact.value end
end
local topics = {}
for _, fact in ipairs(published) do topics[#topics + 1] = fact.topic end
assert(type(lane) == "table" and lane.worker == "ap" and lane.window == "main:1"
    and lane.controller_session_id == "main" and lane.session_id == "ap-1",
    "driver must create a window named by the main controller session; published="
        .. table.concat(topics, ",") .. " state=" .. tostring(context.state.growth_lane))

facts["bot.controller_context"].value.growth_window = "main:1"
context.tick.time = 12.1
assert(driver_main(context) == true)
local admission
for _, fact in ipairs(published) do
    if fact.topic == "bot.growth_admission" and type(fact.value) == "table" then admission = fact.value end
end
assert(type(admission) == "table" and admission.worker == "ap"
    and admission.controller_session_id == "main" and admission.granted == true,
    "driver must publish the granted window with controller provenance")

facts["bot.controller_context"].value.growth_blocked = 1
context.tick.time = 12.2
assert(driver_main(context) == true)
local revoked = false
for _, fact in ipairs(published) do
    if fact.topic == "bot.growth_admission" and fact.value == false then revoked = true end
end
assert(revoked, "blocked controller fact must revoke the window")

do
    local main_file = assert(io.open("bot/legacy/main.lua", "r"))
    local main_source = main_file:read("*a")
    main_file:close()
    assert(main_source:find("growth_admission.step", 1, true) == nil,
        "main must not schedule growth admission")
    assert(main_source:find('"bot.growth_lane"', 1, true) ~= nil,
        "main must observe the growth lane fact")
end

print("growth admission driver contract: ok")
