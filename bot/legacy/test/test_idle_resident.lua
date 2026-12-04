package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local observed, calls, stopped = nil, 0, 0
local imports = {"lib.world", "lib.terrain", "lib.shortcut", "lib.move", "legacy.lib.state", "legacy.lib.idle"}
local saved = {}
for _, name in ipairs(imports) do saved[name] = package.loaded[name] end
package.loaded["lib.world"] = {observe = function() return observed end}
package.loaded["lib.terrain"] = {build = function() return {model = {stand_height = 10}} end,
    platform_at = function(_, x, y) return x + y end}
package.loaded["lib.shortcut"] = {attach = function() end}
package.loaded["lib.move"] = {new = function() return {} end}
package.loaded["legacy.lib.state"] = {new = function() return {config = {}} end}
package.loaded["legacy.lib.idle"] = {step = function(_, world) calls = calls + 1; assert(world.character.platform == 5); return "waiting" end}
local resident = dofile("bot/legacy/lib/idle_resident.lua")
local controller = {busy = false}
local command = {kind = "idle"}
local retire = nil
local ctx = {state = {}, tick = {script_id = "worker", time = 1, session_status = function() return {control_released = true} end},
    shared = {read = function(topic)
        if topic == "bot.controller_state" then return {value = controller} end
        if topic == "bot.command_state" then return {value = command} end
        if topic == "bot.behavior_retire" then return retire and {value = retire} end
    end},
    game = {character = {id = 7}, player = {stop = function(scope) assert(scope == "owned"); stopped = stopped + 1; return true end}},
    scene = {terrain = {status = "available", navigation = {model = {stand_height = 10}}}}}
local function ready_world() return {ready = true, scene_generation = 2, map_id = 1, character = {x = 2, y = 3}, mobs = {}} end

-- 1) controller 声明 idle 且不忙：自主激活并运行。
observed = ready_world()
resident.main(ctx)
assert(calls == 1, "idle must run when controller_state says idle and not busy")

-- 2) 世界不可用：撤销并放键；阶段被丢弃，恢复后重新运行。
observed = nil
resident.main(ctx)
assert(stopped == 1 and calls == 1, "missing world must revoke and stop the idle stage")
resident.main(ctx)
assert(calls == 1)
observed = ready_world()
resident.main(ctx)
assert(calls == 2, "fresh world after revoke must reactivate and run")

-- 3) 主控忙碌（如 travel/growth）：撤销；解除后重新激活。
controller.busy = true
resident.main(ctx)
assert(stopped == 2 and calls == 2, "busy controller must revoke the autonomous idle")
controller.busy = false
resident.main(ctx)
assert(calls == 3, "idle must reactivate after the controller clears its window")

-- 4) 当前命令不是 idle（hunt/follow 等由其他插件负责）：不激活。
command.kind = "hunt"
resident.main(ctx)
assert(stopped == 3 and calls == 3, "non-idle command must revoke the autonomous idle")
command.kind = "idle"
resident.main(ctx)
assert(calls == 4)

-- 5) 补给交接 retire 指向本会话：撤销并保持禁用。
retire = {idle = "worker"}
resident.main(ctx)
assert(stopped == 4 and calls == 4, "retire fact must revoke the autonomous idle")
resident.main(ctx)
assert(calls == 4)
retire = nil
resident.main(ctx)
assert(calls == 5, "idle must reactivate once the retire fact clears")

for _, name in ipairs(imports) do package.loaded[name] = saved[name] end
print("idle resident contract ok")
