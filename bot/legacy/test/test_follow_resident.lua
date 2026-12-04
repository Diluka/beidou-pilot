package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

-- T4.3 R1e follow 自主激活契约：follow 会话从主控发布的 controller_state
-- （target/busy）读取跟随目标并自主申请租约，不再等待 goal 委派。
-- 覆盖：无事实/非 follow 模式/busy 保守禁用，selector 目标交回主控，目标切换
-- 先撤销再以新目标重新激活，behavior_retire 点名时释放。
-- lib.field_resident 用桩替换，只验证 follow_resident 的目标解析与门禁决策。

local saved_field = package.loaded["legacy.lib.field_resident"]
local saved_phase = package.loaded["legacy.lib.follow_phase"]
local saved_crossmap = package.loaded["legacy.lib.follow_crossmap"]
local saved_portal = package.loaded["legacy.lib.behavior_portal"]
local calls = {}

package.loaded["legacy.lib.field_resident"] = {
    autonomous_main = function(context, kind, step, hooks, enabled, request)
        calls[#calls + 1] = {kind = kind, step = step, hooks = hooks, enabled = enabled, request = request}
        return enabled and true or false, enabled and "running" or "disabled"
    end,
}
local real_phase = require("legacy.lib.follow_phase")
package.loaded["legacy.lib.follow_phase"] = {step = real_phase.step}
package.loaded["legacy.lib.follow_crossmap"] = {
    pause = function() return {} end,
    resume = function() return true end,
    step = function() return false end,
}
package.loaded["legacy.lib.behavior_portal"] = {
    reason = function(_, status) return status end,
    record = function() end,
}

local follow = assert(loadfile("bot/legacy/lib/follow_resident.lua"))()
package.loaded["legacy.lib.field_resident"] = saved_field
package.loaded["legacy.lib.follow_phase"] = saved_phase
package.loaded["legacy.lib.follow_crossmap"] = saved_crossmap
package.loaded["legacy.lib.behavior_portal"] = saved_portal

local controller, command, retire

local function context(state)
    return {
        state = state or {},
        tick = {time = 1, script_id = "follower"},
        shared = {
            read = function(topic)
                if topic == "bot.controller_state" then return controller and {value = controller} end
                if topic == "bot.command_state" then return command and {value = command} end
                if topic == "bot.behavior_retire" then return retire and {value = retire} end
            end,
        },
        game = {player = {stop = function() return true end}},
    }
end

local function latest()
    return calls[#calls]
end

-- 1) 没有 controller/command 事实：保守禁用，不激活。
controller, command, retire = nil, nil, nil
local ctx = context()
assert(follow.main(ctx) == false and latest().enabled == false and latest().request.target == nil,
    "missing controller fact must keep follow disabled")
assert(latest().kind == "follow", "follow must keep its behavior kind")

-- 2) follow 模式且不忙、目标是玩家名：自主激活并把目标交给行为阶段。
controller = {busy = false, target = "Alice", scene_generation = 3}
command = {kind = "follow"}
ctx = context()
assert(follow.main(ctx) == true and latest().enabled == true and latest().request.target == "Alice",
    "follow must activate from command kind and target")

-- 3) busy 或非 follow 命令：撤销。
controller.busy = true
assert(follow.main(context()) == false and latest().enabled == false)
controller.busy = false
command.kind = "idle"
assert(follow.main(context()) == false and latest().enabled == false)

-- 4) selector 目标（npc:/portal:/point:）仍由主控直接导航，会话不激活。
command.kind = "follow"
for _, target in ipairs({"npc:Bob", "portal:up", "point:1,2"}) do
    controller.target = target
    assert(follow.main(context()) == false and latest().enabled == false
        and latest().request.target == nil, target .. " must stay with the controller")
end

-- 5) 目标变化：先以 enabled=false 撤销旧租约，下一 tick 用新目标重新激活。
controller.target = "Alice"
local state = {}
assert(follow.main(context(state)) == true and latest().request.target == "Alice")
controller.target = "Carol"
assert(follow.main(context(state)) == false and latest().enabled == false
    and latest().request.target == "Carol", "target switch must revoke the old lease")
assert(follow.main(context(state)) == true and latest().enabled == true
    and latest().request.target == "Carol", "target switch must reactivate with the new target")

-- 6) behavior_retire 点名：释放并停用。
retire = {follow = "follower"}
assert(follow.main(context(state)) == false and latest().enabled == false,
    "retire fact must disable autonomous follow")
retire = nil
assert(follow.main(context(state)) == true and latest().enabled == true)

-- 7) 跟随目标消失（stop/stay 后命令非 follow）：撤销。
controller = {busy = false}
assert(follow.main(context()) == false and latest().enabled == false)

print("follow resident autonomy contract ok")
