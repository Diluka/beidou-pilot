package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local commands, receipts, facts, published, starts = {}, {}, {}, {}, 0
local results = {}
local can_write_result = false
package.loaded["lib.io"] = {
    encode = require("lib.io").encode,
    poll = function() local result = commands; commands = {}; return result end,
    publish = function() return true end,
    move_result = function(_, id, reason)
        if not can_write_result then return false end
        results[id] = reason or "ok"
        return true
    end,
}
package.loaded["lib.receipts"] = {offer = function(_, command) receipts[#receipts + 1] = command end}
package.loaded["lib.world"] = {observe = function()
    return {ready = true, map_id = 1, scene_generation = 1, monsters_complete = true,
        mobs = {{object_id = 7, x = 15, y = 25, active = true, hp_percent = 50}},
        character = {id = 42, x = 1, y = 2, job = 200, level = 12, hp = 90, max_hp = 100, mp = 40, skills_complete = true,
            skills = {
                ["4001334"] = {level = 3, name = "二连击", resource = {damage = 102, mpCon = 8, attackCount = 2}},
                ["4101004"] = {level = 20, name = "轻功", resource = {mpCon = 30}},
                ["2001005"] = {level = 20, name = "魔法双击", resource = {mad = 40, mpCon = 20, attackCount = 2}},
            }}}
end}
package.loaded["lib.terrain"] = {
    build = function() return {platforms = {{left = 0, right = 10, segments = {0, 2}}}} end,
    portal_stands = function() return {{x = 5, index = 1, score = 0}} end,
}
local manager = require("lib.agent.manager")
local context = {
    state = {bot_root = "tmp/bot-test-build"},
    tick = {time = 1, script_id = "main", session_status = function() return {status = "running"} end},
    plugin_root = "bot", plugin_package_root = "bot",
    plugins = {start = function(id) starts = starts + 1; return id end},
    events = {publish = function() end},
    shared = {
        publish = function(topic, value) published[topic] = value end,
        read = function(topic) return facts[topic] end,
    },
    scene = {terrain = {navigation = {}, portals = {
        {index = 1, name = "east", x = 5, y = 6, target_name = "城镇"},
    }}},
    game = {scene = {npcs = {{name = 'A\n"B', x = 2, y = 3}}, players = {}}},
}
local state = manager.new()
local config = assert(io.open(context.state.bot_root .. "/config.conf", "w"))
config:write("target_job=222\n")
config:close()
commands = {{id = "bad", kind = "move", _ok = false, _reason = "expired"},
    {id = "good", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
assert(manager.step(context, state))
assert(starts == 3 and #receipts == 2 and receipts[1]._ok == false)
assert(published["agent.goal.request"].request_id == "good")
assert(published["agent.goal.request"].target_kind == "point")
local file = assert(io.open("tmp/bot-test-build/targets.json")); local text = file:read("*a"); file:close()
assert(text:find('A\\n\\"B', 1, true))
assert(text:find('"mobs"', 1, true) and text:find('"object_id":7', 1, true),
    "targets should publish current monsters for web combat selection")
assert(text:find('"portals"', 1, true) and text:find('"name":"east"', 1, true),
    "targets should publish current map portals for web move selection")
assert(text:find('"skills"', 1, true) and text:find('"id":4001334', 1, true)
    and text:find("二连击", 1, true), "targets should publish attack skills for web skill selection")
assert(not text:find('"id":4101004', 1, true), "buff skills must not be offered as attack skills")
facts["agent.goal.status"] = {value = {request_id = "good", state = "done"}}
manager.step(context, state)
assert(state.pending_moves.good and not results.good)
can_write_result = true
manager.step(context, state)
assert(results.good == "ok" and not state.pending_moves.good)
assert(published["agent.goal.request"].kind == "idle", "completed movement returns to idle")
context.tick.time = 3
context.game.scene.npcs[1].x = 9
commands = {{id = "next", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].x == 9)
commands = {{id = "new", kind = "move", move_kind = "npc", target = 'A\n"B', _ok = true}}
manager.step(context, state)
assert(results.next == "superseded")
-- combat 快捷指令：manager 转成 combat Goal 请求，并在终态写回执。
commands = {{id = "fight", kind = "combat", mode = "area_continuous", _ok = true,
    region_left = "10", region_top = "20", region_right = "30", region_bottom = "40",
    skill_id = "4001002", proximity_range = "90"}}
manager.step(context, state)
local fight = published["agent.goal.request"]
assert(fight.request_id == "fight" and fight.kind == "combat" and fight.mode == "area_continuous")
assert(fight.region_left == 10 and fight.region_right == 30 and fight.skill_id == 4001002)
assert(fight.range_policy == "proximity" and fight.proximity_range == 90)
assert(fight.map_id == 1, "combat must bind the goal to the observed map")
assert(state.pending_moves.fight, "combat request should track a pending result")
facts["agent.goal.status"] = {value = {request_id = "fight", state = "done"}}
manager.step(context, state)
assert(results.fight == "ok" and not state.pending_moves.fight, "combat completion should write a quick result")

-- 区域战斗没有可选目标时明确拒绝，而不是发一个只能等待的 Goal。
local before_reject = #receipts
commands = {{id = "fight-empty", kind = "combat", mode = "area_continuous", _ok = true,
    region_left = "200", region_top = "200", region_right = "210", region_bottom = "210"}}
manager.step(context, state)
assert(#receipts == before_reject + 1 and receipts[#receipts]._ok == false
    and receipts[#receipts]._reason == "target_not_found",
    "combat without a target in region should be rejected with target_not_found")

-- 传送门移动：manager 把 targets.portals 解析成点坐标，而不是要求 targets.conf。
commands = {{id = "portal-move", kind = "move", move_kind = "portal", target = "east", _ok = true}}
manager.step(context, state)
local portal_move = published["agent.goal.request"]
assert(portal_move.request_id == "portal-move" and portal_move.kind == "navigate"
    and portal_move.target_kind == "point" and portal_move.x == 5 and portal_move.y == 6,
    "portal move should resolve to its coordinates")

assert(text:find('"auto_skill_id":2001005', 1, true) and text:find('"character_x":1', 1, true))
commands = {{id = "wrong", kind = "combat", mode = "objects", object_ids = "7", skill_id = "4001344", _ok = true}}
manager.step(context, state)
assert(receipts[#receipts]._reason == "skill_not_learned" and state.active_request == portal_move)
commands = {{id = "auto", kind = "combat", mode = "objects", object_ids = "7", _ok = true}}
manager.step(context, state)
assert(state.active_request.request_id == "auto" and not state.active_request.proximity_range)
local progress = {request_id = "auto", phase = "engaged", skill_id = 2001005, target_id = 7, attacks = 1, hits = 0}
facts["agent.state.combat"] = {value = progress}
context.tick.time = 5
manager.step(context, state)
file = assert(io.open("tmp/bot-test-build/targets.json")); text = file:read("*a"); file:close()
assert(text:find('"combat":{"request_id":"auto","phase":"engaged"', 1, true))
progress.request_id = "old"
context.tick.time = 7
manager.step(context, state)
file = assert(io.open("tmp/bot-test-build/targets.json")); text = file:read("*a"); file:close()
assert(not text:find('"combat":', 1, true), "never show the state of a different request")
commands = {{id = "safe", kind = "move", move_kind = "platform", target = "1", avoid_damage = "1", _ok = true}}
manager.step(context, state)
assert(state.active_request.avoid_damage == 1 and state.active_request.map_id == 1)
progress.request_id, progress.phase, progress.reason = "safe", "travelling", "route_clear"
context.tick.time = 9
manager.step(context, state)
file = assert(io.open("tmp/bot-test-build/targets.json")); text = file:read("*a"); file:close()
assert(text:find('"escort":{"request_id":"safe","phase":"travelling"', 1, true)
    and not text:find('"combat":', 1, true), "travel defense must not masquerade as a combat goal")
-- 启动只返回受理，不伪造移动终态。拒绝过期身份不能中断现有目标。
commands = {{id = "wrong-run", kind = "hunt", _ok = true, session_id = "old"}}
manager.step(context, state)
assert(receipts[#receipts]._reason == "session_changed" and state.active_request.request_id == "safe")
commands = {{id = "hunt1", kind = "hunt", _ok = true, source = "cli", session_id = "main", character_id = "42",
    map_id = "1", skill_id = "2001005", hp_floor = "0.4", avoid_damage = "0"}}
manager.step(context, state)
assert(state.active_request.kind == "hunt" and not state.active_request.avoid_damage and state.active_request.hp_floor == 0.4)
assert(not state.pending_moves.hunt1 and results.safe == "superseded" and receipts[#receipts]._ok)
facts["agent.combat.directive"] = {value = {request_id = "hunt1", phase = "fight", version = 3, combat_id = "t7"}}
facts["agent.state.combat"] = {value = {task_id = "t7", request_id = "hunt1", hunt_version = 2, target_id = 77}}
context.tick.time = 11
manager.step(context, state)
assert(state.hunt.phase == "fight" and state.hunt.target_id == 0)
facts["agent.goal.status"] = {value = {request_id = "hunt1", state = "failed", reason = "hp_floor"}}
manager.step(context, state)
assert(not state.active_request and state.hunt.phase == "stopped" and state.hunt.reason == "hp_floor")
commands = {{id = "hunt2", kind = "hunt", source = "host", _ok = true}}
manager.step(context, state)
assert(state.active_request.avoid_damage and state.active_request.hp_floor == 0.3)
commands = {{id = "stop", kind = "stop", _ok = true}}
manager.step(context, state)
assert(not state.active_request and state.hunt.reason == "cancelled" and published["agent.goal.cancel"].request_id == "hunt2")
local idle = published["agent.goal.request"]
assert(idle.kind == "idle" and idle.epoch == "stop")
commands = {{id = "query", kind = "status", _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].epoch == idle.epoch)
commands = {{id = "again", kind = "stay", _ok = true}}
manager.step(context, state)
assert(published["agent.goal.request"].epoch == "again", "stop while idle restarts the delay")
print("agent manager integration tests passed")

-- 自动补给结束后，即便没有更换主控，也不能重用已取消的内部请求。
local worker = require("lib.agent.maintenance")
local original = worker.step
local current = manager.new()
current.active_request = {kind="combat",request_id="old-fight",command_id="external-id",mode="area_continuous"}
current.pending_moves["old-fight"] = {}
current.maintenance = {catalog={shops={{map_id=101000000}}},report={}}
context.tick.script_id = string.rep("b",32)
context.game.world = {map_id=101000000}
worker.step = function() return {kind="start_supply"} end
manager.step(context,current)
assert(current.active_request==nil and current.maintenance.job.previous.request_id=="old-fight")
assert(published["agent.goal.request"].kind=="maintenance", "waiting for the shop route is not idle")
worker.step = function(self)
    local previous=self.job.previous
    self.job=nil
    return {kind="finish",ok=true,previous=previous}
end
manager.step(context,current)
local resumed=current.active_request.request_id
assert(resumed~="old-fight")
worker.step = function() end
facts["agent.goal.status"]={value={request_id="old-fight",state="cancelled"}}
manager.step(context,current)
assert(current.active_request.request_id==resumed and not results["external-id"])
facts["agent.goal.status"]={value={request_id=resumed,state="done"}}
manager.step(context,current)
assert(results["external-id"]=="ok")
-- 狩猎的旧场景已经失效，回原图后应重建狩猎，不写成移动回执。
context.game.character = {id=42,hp=50,max_hp=100}
current.active_request = {kind="hunt",request_id="old-hunt",character_id=42,map_id=101000000,
    scene_generation=1,hp_floor=0.3,avoid_damage=true}
current.hunt = {request_id="old-hunt",phase="starting"}
worker.step = function(_,_,_,busy) assert(not busy); return {kind="start_supply"} end
manager.step(context,current)
assert(current.hunt.phase=="stopped" and not current.active_request)
context.game.world.scene_generation=3
worker.step = function(self)
    local previous=self.job.previous
    self.job=nil
    return {kind="finish",ok=true,previous=previous}
end
manager.step(context,current)
assert(current.hunt.request_id~="old-hunt" and current.active_request.request_id==current.hunt.request_id)
assert(current.active_request.scene_generation==3 and not current.pending_moves[current.hunt.request_id])
worker.step = original
