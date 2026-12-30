-- 用同一局的独立会话运行首次接管、进度同步、持证等待、机关和一次性事务边界。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local run = require("lib.kpq.run")
local protocol = require("lib.kpq.protocol")
local checkpoint = require("lib.kpq.checkpoint")
local function setup(me)
    local b = {actor = me, roster = "3,16,27", party = 5, generation = 7, leader = 16, started = 1, signup = me == 16}
    local party = {id = 5, status = "joined", generation = 7, leader_id = 16, member_ids = {3, 16, 27}}
    local c = {id = me, name = "本人", party = party, hp = 100, x = 545, y = 106, on_ground = true,
        action_idle = true, drop_gate_open = true, physics = {velocity = {x = 0}}}
    local scene = {players_complete = true, players = {}, drops_complete = true, drops = {},
        party_events = {clear = false, wrong = 0, pickups = {}}}
    for _, id in ipairs(party.member_ids) do
        if id ~= me then scene.players[#scene.players+1] = {character_id = id, name = "角色"..id, x = 545, y = 106} end
    end
    local f, p = {messages = {}, drops = 0}, {}
    function p.stop(scope) assert(scope == "owned"); f.stopped, f.pick = true, false; return true end
    function p.pickup(on) f.pick = on ~= false; return true end
    function p.move(dir) f.dir = dir end
    function p.jump() end
    function p.skill(id) assert(not id) end
    function p.drop_item(ref, n) assert(n == 1 and ref == "live"); f.drops = f.drops + 1; return true end
    function p.status() return {slots = {transaction = f.tx or {}}} end
    local old
    local ctx = {tick = {time = 5, script_id = "worker", session_status = function(id) assert(id == "old"); return old end},
        game = {player = p, character = c, scene = scene, dialog = {}, log = function() end,
            world = {map_id = 103000800, scene_generation = 8},
            inventory = {status = "ok", checksums_valid = true, unavailable = {}, items = {}}},
        events = {poll = function() local inbox = f.messages; f.messages = {}; return {events = inbox} end}}
    function f.message(id, text)
        local value = assert(protocol.parse(text))
        value.sender, value.scene = "角色"..id, 8
        f.messages[#f.messages+1] = {source = "main", topic = "kpq.party", value = value}
    end
    local s = {controller = "main"}
    function f.step(hold)
        f.stopped = false
        ctx.tick.time = ctx.tick.time + .4
        local ok, reply = run.step(ctx, s, b, hold)
        assert(ok == true, tostring(reply))
        b.ack = reply.number
        f.q = s.q
        return reply
    end
    function f.restart(progress)
        old = {status = "cancelled", control_released = true, accepted_return_reason = progress}
        b.resume_from, s = "old", {controller = "main"}
        return f.step()
    end
    f.ctx, f.b, f.scene = ctx, b, scene
    f.step(true)
    return f
end

-- 个人背包暂时忙时中断：不重领题或换证。恢复后不需要前人的发言或队长拾取。
local f = setup(27)
local q = f.q
q.stage.goal, q.collected, q.ready[27], q.gathered[27] = 25, true, true, 1
f.ctx.game.inventory.items = {{slot = 2, inventory_type = 4, item_id = 4001008, quantity = 1, drop_ref = "live"}}
f.ctx.game.character.drop_gate_open = false
local waiting = f.step()
assert(waiting.phase == "wait_pass" and waiting.checkpoint)
assert(f.restart(waiting).say == protocol.resume and f.drops == 0)
assert(f.step().phase == "wait_pass" and f.drops == 0)
f.ctx.game.character.drop_gate_open = true
local committing = f.step()
assert(f.drops == 1 and not committing.checkpoint)
assert(not f.step().checkpoint and f.drops == 1)
f.tx = {input_action="drop_item", session_id="worker", feedback_session_id="worker", dispatched=true}
f.ctx.game.inventory.items = {}
local dropped = f.step()
assert(dropped.phase == "wait_clear" and dropped.say == "我在克鲁特旁丢下了1张通行许可证。")
assert(dropped.checkpoint and not f.q.received[27])
f.ctx.tick.time = f.ctx.tick.time + 60
assert(f.restart(dropped).phase == "wait_clear" and f.drops == 1)
assert(f.step().phase == "wait_clear" and not f.q.received[27] and not f.q.clear)
f.scene.party_events.clear = true
assert(f.step().clear and f.stopped and f.drops == 1)
assert(f.step().phase == "gate")

-- 若在背包仍忙时才收到自动队长通知，补报一次并切入机器人交接。
f = setup(27)
f.q.gathered[27], f.ctx.game.character.drop_gate_open = 1, false
f.ctx.game.inventory.items = {{slot = 2, inventory_type = 4, item_id = 4001008, quantity = 1, drop_ref = "live"}}
assert(not f.step().say)
f.message(16, protocol.leading)
assert(f.step().say == "我已到克鲁特身边，带了1张通行许可证。")
f.ctx.game.character.drop_gate_open = true
assert(not f.step().say and f.drops == 0)

-- 队长已经邀请时队员掉线：保留原交接，只补点名。暂停时释放拾取键。
f = setup(16)
q = f.q
q.gathered, q.ready = {[3]=1, [16]=0, [27]=1}, {[3]=true, [27]=true}
local invite = f.step()
assert(invite.say == protocol.invite:format("角色3") and not invite.checkpoint)
local turn = q.transfer.turn
f.message(3, protocol.resume)
assert(f.step().say == protocol.leading)
assert(f.step().say == invite.say and q.transfer.turn == turn)
f.scene.drops = {{object_id=21, item_id=4001008, landed=true, x=545, y=106}}
f.message(3, protocol.landed:format(21))
f.step()
assert(f.pick)
f.scene.party_events = nil
assert(f.step().phase == "waiting_party_events" and f.stopped and not f.pick and not turn.picked)

-- 机关排除过的组合、角色分工和末关剩余层可恢复；不能从对话、过门或领奖中间重放。
f = setup(27)
q = f.q
q.map, q.stage = 103000803, {move={}, tried={[456]=true}, group=356, targets={[3]=3,[16]=6,[27]=5},
    anchor=0, wrong=1, pending={}, drawn=true}
local saved = assert(checkpoint.capture({controller="main"}, q, f.b))
local fresh = {map=q.map}
checkpoint.restore({}, fresh, {checkpoint=saved})
assert(fresh.stage.group==356 and fresh.stage.targets[27]==5 and fresh.stage.tried[456] and fresh.stage.drawn)
q.stage.move.enter = 1
assert(not checkpoint.capture({}, q, f.b))
q.map, q.stage = 103000804, {pending={[2]=true}}
saved = assert(checkpoint.capture({controller="main"}, q, f.b))
fresh = {map=q.map}
checkpoint.restore({}, fresh, {checkpoint=saved})
assert(fresh.stage.pending[2] and not fresh.stage.pending[1] and not fresh.stage.pending[3])
for _, change in ipairs({function(v) v.dialog={sent=true} end, function(v) v.stage.sharing={sent=true} end,
    function(v) v.submitting=true end, function(v) v.gate.enter=1 end, function(v) v.prize.talking=true end,
    function(v) v.prize.replied=1 end}) do
    local t = setup(27)
    change(t.q)
    assert(not checkpoint.capture({}, t.q, t.b))
end
print("KPQ recovery: handoff, missed invite, window, puzzle, one-shot guards passed")
