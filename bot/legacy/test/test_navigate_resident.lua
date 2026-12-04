package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R1e-2 navigate 自主激活契约：请求来自 bot.navigate_request，结果按请求
-- id 发布 bot.navigate_result；跳图时场景代次变化不撤销会话（门禁用主控递增的
-- nav_generation），请求 id 变化才换新 epoch；世界观察暂缺时保留进行中的 travel。
local world, mode, legs_first_map, dispatched = nil, "arrived", 1, 0
local published = {}
local imports = {"lib.world", "lib.terrain", "lib.shortcut", "lib.move", "lib.target",
    "legacy.lib.travel", "lib.io"}
local saved = {}
for _, name in ipairs(imports) do saved[name] = package.loaded[name] end
package.loaded["lib.world"] = {observe = function() return world end}
package.loaded["lib.terrain"] = {build = function() return {model = {}} end,
    platform_at = function() return 1 end}
package.loaded["lib.shortcut"] = {attach = function() end}
package.loaded["lib.move"] = {new = function() return {} end}
package.loaded["lib.target"] = {step = function(c, _, nav, kind, target)
    assert(nav.started == c.tick.time and c.state.bot.target == kind .. ":" .. target)
    return mode, "bad_target"
end}
package.loaded["lib.io"] = {event = function() end}
local route_maps, route_goal = {1, 2}, 2
package.loaded["legacy.lib.travel"] = {
    load_route = function(path)
        if type(path) ~= "string" or path:find("outside", 1, true) then return nil end
        local legs = {}
        for index, map_id in ipairs(route_maps) do
            legs[index] = {map = map_id, portal = "p" .. index}
        end
        return legs, route_goal
    end,
    new = function(legs, goal) return {legs = legs, goal = goal, index = 1} end,
    step = function(s, _, w)
        local leg = s.legs[s.index]
        if w.map_id == leg.map then
            if s.legs[s.index + 1] then
                dispatched = dispatched + 1
                s.portal_wait = 1
                s.generation = w.scene_generation
                return "running"
            end
            s.portal_wait = nil
            s.index = s.index + 1
            return "done"
        end
        -- 已跨到下一张图，继续从新的当前航点前进或收尾。
        assert(s.portal_wait and s.path == nil)
        s.portal_wait = nil
        s.index = s.index + 1
        if not s.legs[s.index + 1] then return "done" end
        return "running"
    end,
}
local resident = dofile("bot/legacy/lib/navigate_resident.lua")

local request
local function context(state)
    return {
        state = state or {},
        tick = {script_id = "nav", time = 1, index = 0,
            session_status = function() return {control_released = true} end},
        shared = {
            read = function(topic)
                if topic == "bot.navigate_request" then return request and {value = request} end
                return nil
            end,
            publish = function(topic, value) published[#published + 1] = {topic = topic, value = value} return true end,
        },
        game = {world = world, character = {id = 7},
            player = {stop = function() return true end, move = function() end, jump = function() end}},
        scene = {instance_id = "i", terrain = {status = "available", navigation = {model = {}}}},
    }
end
local function last_result()
    for index = #published, 1, -1 do
        if published[index].topic == "bot.navigate_result" then return published[index].value end
    end
end
local function clear_results() published = {} end

-- 1) 无请求 / retire 点名：保守禁用并释放。
local state = {}
assert(resident.main(context(state)) == false and last_result() == nil)
do
    local retire_ctx = context({})
    retire_ctx.shared.read = function(topic)
        if topic == "bot.navigate_request" then
            return {value = {id = "r", kind = "npc", target = "bob", nav_generation = 9,
                deadline = 10, character_id = 7}}
        end
        if topic == "bot.behavior_retire" then return {value = {navigate = "nav"}} end
    end
    assert(resident.main(retire_ctx) == false, "retire fact must disable autonomous navigate")
end

-- 2) npc 请求：移动中保持租约，到达后按请求 id 发布结果；同一请求不重复执行。
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
request = {id = "a", kind = "npc", target = "bob", nav_generation = 1, deadline = 10, character_id = 7}
mode = "moving"
local active, status = resident.main(context(state))
assert(active == true and status == "running" and last_result() == nil)
mode = "arrived"
active, status = resident.main(context(state))
local result = last_result()
assert(active == true and status == "finished" and result.request_id == "a"
    and result.status == "arrived" and result.map_id == 1)
-- 主控尚未消费结果时，同一请求不得重复执行。
assert(resident.main(context(state)) == false)
assert(resident.main(context(state)) == false)

-- 3) 请求 id 变化：换新代际重新激活；失败结果带请求 id 与原因。
request = {id = "b", kind = "npc", target = "bob", nav_generation = 2, deadline = 10, character_id = 7}
mode = "failed"
active, status = resident.main(context(state))
result = last_result()
assert(active == true and status == "finished" and result.request_id == "b"
    and result.status == "failed" and result.reason == "bad_target")
request = nil
resident.main(context(state)) -- 撤销上一请求的租约，等待下一请求

-- 4) map 请求：场景代次变化不撤销会话，跨图完成后报告到达。
clear_results()
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
legs_first_map = 1
request = {id = "c", kind = "map", target = "2", route_path = "/work/bot/routes/c.json",
    nav_generation = 3, deadline = 10, character_id = 7}
active, status = resident.main(context(state))
assert(active == true and (status == "running" or type(status) == "table")
    and dispatched == 1, "map start must keep the session active")
world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
active, status = resident.main(context(state))
result = last_result()
assert(active == true and status == "finished" and result.request_id == "c"
    and result.status == "arrived" and result.reason == nil
    and result.map_id == 2 and result.scene_generation == 2)
request = nil
resident.main(context(state))

-- 5) map 请求必须使用 /work/bot/routes/<请求 id>.json；非法路线直接失败。
clear_results()
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
request = {id = "d", kind = "map", target = "2", route_path = "/work/bot/route.json",
    nav_generation = 4, deadline = 10, character_id = 7}
resident.main(context(state))
result = last_result()
assert(result.request_id == "d" and result.status == "failed" and result.reason == "route_unavailable")
request = nil
resident.main(context(state))

-- 6) bound 请求忽略 quick move deadline，使用预校验路线并跨图。
clear_results()
legs_first_map = 1
request = {id = "bound-a", kind = "bound", target = "2", route_path = "/work/bot/route.json",
    nav_generation = 5, character_id = 7}
active, status = resident.main(context(state))
assert(active == true and (status == "running" or type(status) == "table"))
world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
active, status = resident.main(context(state))
result = last_result()
assert(result.request_id == "bound-a" and result.status == "arrived")
request = nil
resident.main(context(state))

-- 7) 世界观察暂缺：保留租约与进行中的 travel，恢复后继续。
clear_results()
world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
legs_first_map = 1
request = {id = "e", kind = "map", target = "2", route_path = "/work/bot/routes/e.json",
    nav_generation = 6, deadline = 10, character_id = 7}
assert(resident.main(context(state)) == true)
world = nil
active, status = resident.main(context(state))
assert(active == true and (status == "waiting" or type(status) == "table")
    and state.navigate_request ~= nil and last_result() == nil)
world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
active, status = resident.main(context(state))
result = last_result()
assert(active == true and status == "finished" and result.request_id == "e" and result.status == "arrived")
request = nil
resident.main(context(state))

-- 8) 非跨图请求的场景代次变化按撤销失败处理（不沿用旧导航）。
clear_results()
world = {ready = true, scene_generation = 3, map_id = 1, character = {x = 1, y = 1}}
request = {id = "f", kind = "npc", target = "bob", nav_generation = 7, deadline = 10, character_id = 7}
mode = "moving"
assert(resident.main(context(state)) == true)
world = {ready = true, scene_generation = 4, map_id = 1, character = {x = 1, y = 1}}
resident.main(context(state))
result = last_result()
assert(result.request_id == "f" and result.status == "failed" and result.reason == "scene_changed")

-- 9) 请求事实短暂缺失：5 秒内沿用最近请求保持租约与 travel，超过后撤销。
do
    local saved_results = published
    published = {}
    world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
    local grace_state = {}
    local grace_request = {id = "grace", kind = "map", target = "2",
        route_path = "/work/bot/routes/grace.json", nav_generation = 8, deadline = 100, character_id = 7}
    request = grace_request
    local grace_ctx = context(grace_state)
    grace_ctx.tick.time = 1
    assert(resident.main(grace_ctx) == true)
    request = nil
    grace_ctx.tick.time = 2
    assert(resident.main(grace_ctx) == true and last_result() == nil
        and grace_state.navigate_request ~= nil, "short request gap must keep lease and travel")
    request = grace_request
    grace_ctx.tick.time = 3
    assert(resident.main(grace_ctx) == true)
    request = nil
    grace_ctx.tick.time = 9
    assert(resident.main(grace_ctx) == true, "first missing tick starts the grace window")
    grace_ctx.tick.time = 16
    assert(resident.main(grace_ctx) == false, "expired request gap must revoke the lease")
    request = nil
    published = saved_results
end

-- 10) 请求事实恢复后按当前地图的后续航点继续，而不是从第一条航点重放失败。
do
    local saved_results = published
    published = {}
    route_maps, route_goal = {1, 2, 3}, 3
    world = {ready = true, scene_generation = 1, map_id = 1, character = {x = 1, y = 1}}
    local resume_state = {}
    local resume_request = {id = "resume", kind = "map", target = "3",
        route_path = "/work/bot/routes/resume.json", nav_generation = 9, deadline = 100, character_id = 7}
    request = resume_request
    local resume_ctx = context(resume_state)
    resume_ctx.tick.time = 1
    assert(resident.main(resume_ctx) == true)
    request = nil
    resume_ctx.tick.time = 8
    assert(resident.main(resume_ctx) == true, "first missing tick keeps the grace window")
    resume_ctx.tick.time = 14
    assert(resident.main(resume_ctx) == false)
    world = {ready = true, scene_generation = 2, map_id = 2, character = {x = 1, y = 1}}
    request = resume_request
    resume_ctx.tick.time = 15
    assert(resident.main(resume_ctx) == true)
    assert(resume_state.navigate_request and resume_state.navigate_request.travel
        and resume_state.navigate_request.travel.index == 2, "route resume must continue from the current map leg")
    world = {ready = true, scene_generation = 3, map_id = 3, character = {x = 1, y = 1}}
    resume_ctx.tick.time = 16
    assert(resident.main(resume_ctx) == true)
    local result = last_result()
    assert(result ~= nil and result.request_id == "resume" and result.status == "arrived")
    route_maps, route_goal = {1, 2}, 2
    request = nil
    published = saved_results
end

-- 9) 主控接线：发布导航请求事实、按 id 消费结果，不再委派 navigate goal。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find('"bot.navigate_request"', 1, true) ~= nil,
        "main must publish the navigate request fact")
    assert(source:find('"bot.navigate_result"', 1, true) ~= nil,
        "main must consume the navigate result fact")
    assert(source:find("delegate_session_id", 1, true) == nil,
        "main must not delegate navigate goals by session id")
    assert(source:find("primary_move_handoff", 1, true) == nil,
        "main must not wait for the goal handoff before navigating")
    assert(source:find('"navigate/request"', 1, true) ~= nil,
        "main must audit new navigate requests")
end

for _, name in ipairs(imports) do package.loaded[name] = saved[name] end
print("navigate resident autonomy contract ok")
