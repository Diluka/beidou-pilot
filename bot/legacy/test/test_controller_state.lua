package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
package.loaded["legacy.lib.controller_state"] = nil
local controller = require("legacy.lib.controller_state")

local function is_busy(snapshot, kind)
    return snapshot.busy == true and snapshot.kind == kind
end

-- 1) 无窗口：busy=false，只带 scene_generation；mode 不再进入事实。
local idle = controller.snapshot({}, "idle", 7)
assert(idle.busy == false and idle.kind == nil and idle.mode == nil and idle.scene_generation == 7)
assert(controller.snapshot(nil, "idle") ~= nil, "snapshot accepts a missing state table")
assert(controller.snapshot({}, "idle").busy == false)

-- 2) 死亡优先于所有窗口。
local state = {revive_pending = {}, supply_retreat = {}, quick_move = {}, travel = {},
    growth_lane = {claim = {}}}
assert(is_busy(controller.snapshot(state, "dead", 1), "dead"))

-- 3) 复活等待优先于撤退与旅行。
state = {revive_pending = {}, supply_retreat = {}, quick_move = {}, travel = {}}
assert(is_busy(controller.snapshot(state, "recover", 1), "revive"))

-- 4) 补给撤退（含操作员停止后的 supply_hold）优先于快速移动与旅行。
state = {supply_retreat = {}, quick_move = {}, travel = {}}
assert(is_busy(controller.snapshot(state, "retreat", 1), "retreat"))
assert(is_busy(controller.snapshot({}, "supply_hold", 1), "retreat"))

-- 5) 快速移动优先于命令清理与旅行。
state = {quick_move = {}, primary_idle_request = {}, travel = {}}
assert(is_busy(controller.snapshot(state, "travel", 1), "quick_move"))

-- 6) 命令应用/放键确认窗口。
for _, field in ipairs({"primary_idle_request", "primary_idle_release"}) do
    assert(is_busy(controller.snapshot({[field] = {}}, "idle", 1), "command"), field)
end

-- 7) 旅行/召唤窗口。
assert(is_busy(controller.snapshot({travel = {}}, "follow", 1), "travel"))
assert(is_busy(controller.snapshot({}, "travel", 1), "travel"))

-- 8) 主控行为接管、绳出口、成长窗口与恢复窗口。
assert(is_busy(controller.snapshot({controller_field = true}, "idle", 1), "field"))
assert(is_busy(controller.snapshot({controller_field = true, travel = {}}, "travel", 1), "travel"),
    "travel window takes priority over the generic field window")
assert(is_busy(controller.snapshot({idle_rope_exit = {}}, "idle", 1), "rope_exit"))
assert(is_busy(controller.snapshot({growth_lane = {claim = {window = 1}}}, "idle", 1), "growth"))
assert(controller.snapshot({growth_lane = {}}, "idle", 1).busy == false)
assert(is_busy(controller.snapshot({}, "recover", 1), "recover"))

-- 9) R1e：派生 mode 的目标投影（follow 插件据此确认跟随对象）。
assert(controller.snapshot({bot = {target = "Alice"}}, "follow", 7).target == "Alice")
assert(controller.snapshot({bot = {target = "npc:Bob"}}, "follow", 7).target == "npc:Bob")
assert(controller.snapshot({bot = {target = "Alice"}, supply_retreat = {}}, "retreat", 7).target == "Alice",
    "busy windows keep the mode target")
assert(controller.snapshot({bot = {target = ""}}, "follow", 7).target == nil)
assert(controller.snapshot({}, "idle", 7).target == nil)

-- 10) 返回值是浅层标量，可直接发布为共享事实。
local snapshot = controller.snapshot({supply_retreat = {}}, "retreat", 3)
for key, value in pairs(snapshot) do
    assert(type(value) == "boolean" or type(value) == "number" or type(value) == "string",
        "controller state field must be scalar: " .. tostring(key))
end

-- 11) main 接线：发布 bot.controller_state 事实并在变化时写 controller/state 审计。
do
    local file = assert(io.open("bot/legacy/main.lua", "r"))
    local source = file:read("*a")
    file:close()
    assert(source:find("controller_state.snapshot(memory, current_mode()", 1, true) ~= nil,
        "main must project the controller state fact")
    assert(source:find('"bot.controller_state"', 1, true) ~= nil,
        "main must publish bot.controller_state as a shared fact")
    assert(source:find('"controller/state"', 1, true) ~= nil,
        "main must audit controller state transitions")
end

print("controller state tests passed")
