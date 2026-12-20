-- 普通 Hunt 接收端：每 50 ms 走一次主控，每 250 ms 更新同伴投影。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local condition = require("lib.agent.condition")
local protocol = require("lib.agent.protocol")
local config = require("lib.config")
local world = require("lib.world")
local root = assert(arg[1])
local function write(name, text)
    local file = assert(io.open(root .. "/" .. name, "wb"))
    assert(file:write(text))
    assert(file:close())
end

write("config.conf", "manage_coordination=1\nmanage_buffs=1\nmanage_potions=1\n")
write("skills.tsv", "2\t1\t0\n2301002\t30\thp=300\tmpCon=24\n")
write("supply.tsv", "2\t2120000\t2\t0\n2000001\t100\t0\t150\t0\t0\t0\n2070000\t500\t0\t0\t0\t0\t0\t1\n")
config.refresh(root)
local tick, actor, peer, red, ctx, state, plan, uses, releases
os.time = function() return 1800000000 + math.floor(tick.time) end

local function setup()
    tick = {time = 10, index = -1, script_id = "me"}
    uses, releases = 0, 0
    actor = {id = 29, level = 80, job = 111, hp = 650, max_hp = 1000, mp = 500, max_mp = 500,
        x = 750, y = -200, on_ground = true, on_rope = false, action_idle = true,
        skills_complete = true, skills = {}, buffs_status = "ok", buffs = {},
        party = {status = "joined", id = 80, generation = 1, member_ids = {29, 30}}}
    peer = {character_id = 30, x = actor.x + 50, y = actor.y, mp = 500, max_mp = 500}
    red = {slot = 1, inventory_type = 2, item_id = 2000001, quantity = 3}
    local shared = {}
    ctx = {
        state = {bot_root = root, coordination = {sample_seq = 8}, support_activity = "hunt"},
        condition_catalog = root .. "/skills.tsv",
        supply_catalog = root .. "/supply.tsv",
        tick = tick,
        shared = {
            read = function(k) return shared[k] end,
            publish = function(k, v)
                shared[k] = {value = v}
                return true
            end,
        },
        game = {character = actor, world = {ready = true, instance_id = "local", map_id = 101, scene_generation = 4},
            scene = {players_complete = true, players = {peer}, monsters_complete = true, monsters = {}},
            inventory = {status = "ok", checksums_valid = true, items = {red}, equipped = {}},
            player = {
                status = function() return {slots = {attack = {}, item = {}, transaction = {}}} end,
                use_item = function(id)
                    if id then
                        assert(id == red.item_id)
                        uses = uses + 1
                    else
                        releases = releases + 1
                    end
                    return true
                end,
            }},
    }
    state = {sessions = {{session_id = "combat"}}, profession = {}, active_request = {
        kind = "hunt", request_id = "hunt-a", character_id = 29, map_id = 101, scene_generation = 4, hp_floor = 0.3}}
    plan = condition.new(ctx, nil, actor.id)
    assert(plan.catalog, plan.report.catalog_error)
    assert(plan.items[red.item_id].recovery.hp == 150 and plan.items[2070000].base_stack_max == 500)
end

local function step()
    tick.index = tick.index + 1
    tick.time = 10 + tick.index / 20
    if tick.index % 5 == 0 then
        local seq = ctx.state.coordination.sample_seq + 1
        ctx.state.coordination.sample_seq = seq
        local observed = 1800000010000 + tick.index * 50 - (peer.age or 100)
        local expiry = observed + 2500
        local text = ("v1 me 29 101 4 80 1 %d %d\npeer 30 teammate 9 3 %d %d %d %d %d hunt 1000 1000 %d %d 0\n")
            :format(seq, expiry, seq + 25, observed, expiry, peer.x, peer.y, peer.mp, peer.max_mp)
        write("support.conf", peer.offline and "" or text)
    end
    return condition.step(plan, ctx, state, world.observe(ctx))
end

local function approach(options)
    setup()
    options = options or {}
    if options.solo then
        actor.party, ctx.game.scene.players, peer.offline = {status = "none"}, {}, true
    end
    if options.third then
        actor.party.member_ids[3] = 31
        ctx.game.scene.players[2] = {character_id = 31, x = actor.x - 50, y = actor.y}
    end
    if options.mp then peer.mp, peer.max_mp = options.mp, options.mp end
    peer.age = options.age
    if options.ammo then
        actor.job = 411
        ctx.game.inventory.items[2] = {slot = 2, inventory_type = 2, item_id = 2070000, quantity = 500}
    end
    if options.consumed then red.quantity = 4 end
    local hp = {[5] = 750, [15] = 695, [25] = 640, [35] = 740, [45] = 690, [55] = 640}
    if options.skip_first then hp[5], hp[15] = nil, nil end
    if options.skip_second then hp[35], hp[45] = nil, nil end
    if options.small then hp[35] = 739 end
    if options.burst then hp[45], hp[55] = nil, nil end
    for i = 0, 64 do
        actor.hp = hp[i] or actor.hp
        if i == 5 or i == 35 then peer.mp = peer.mp - (options.cost or 24) end
        if i == 35 and options.consumed then red.quantity = 3 end
        if i == 35 and options.ammo then ctx.game.inventory.items[2].quantity = 499 end
        step()
    end
    assert(uses == 0)
    actor.hp = 590
end

-- 依次投递扣药、HP 实收，两者齐全才能计作一次有效用药。
local function confirm(case)
    assert(uses == 1 and plan.report.last.status == "submitted", case .. "：应立即交药")
    local before = actor.hp
    red.quantity = red.quantity - 1
    step()
    assert(releases == 1 and plan.report.last.status == "submitted", case .. "：仅扣药不能确认")
    actor.hp = actor.hp + 150
    step()
    assert(uses == 1 and red.quantity == 2 and actor.hp == before + 150 and plan.report.last.status == "confirmed", case)
end

for case, options in pairs({
    ["仅同伴扣蓝"] = {skip_first = true, skip_second = true},
    ["只实收一次"] = {skip_first = true},
    ["第二次不足 10%"] = {small = true},
    ["第二次伴随扣药"] = {consumed = true},
    ["第三位队员可见却无投影"] = {third = true},
    ["同伴未扣蓝"] = {cost = 0},
    ["耗蓝与目录不符"] = {cost = 23},
    ["投影虽未过期，耗蓝原采集却早于实收 800 ms"] = {age = 800},
    ["剩余 23 MP 不足再施放"] = {mp = 71},
    ["单次大伤"] = {burst = true},
}) do
    approach(options)
    step()
    confirm(case)
end

for case, change in pairs({
    ["离场"] = function() ctx.game.scene.players = {} end,
    ["投影撤回"] = function() peer.offline = true end,
    ["超出初级治疗范围"] = function() peer.x = actor.x + 251 end,
    ["同伴缺蓝"] = function() peer.mp = 23 end,
    ["本人中毒"] = function() actor.buffs = {{stat = "POISON", disease = true}} end,
    ["本人也会群疗"] = function() actor.skills["2301002"] = {level = 30} end,
}) do
    approach()
    change()
    step()
    confirm(case)
end

-- 对照组同样承受 260 点伤害、三次各回 100，最后一次在跌破阈值后 150 ms 到达。
approach({solo = true})
step()
confirm("独自狩猎")
actor.hp = actor.hp + 100
for _ = 1, 20 do step() end
assert(uses == 1 and red.quantity == 2 and actor.hp == 840)

approach()
assert(step() and uses == 0 and protocol.active_time(ctx), "观察时保留物品槽，但不暂停移动和攻击")
step()
step()
actor.hp, peer.mp = actor.hp + 100, peer.mp - 24
for _ = 1, 20 do step() end
assert(uses == 0 and red.quantity == 3 and actor.hp == 690, "实收后省一瓶，不能在观察期满补交")
assert(plan.report.potion_support.status == "recovered" and plan.report.potion_support.attribution == "unknown")

approach({ammo = true})
assert(step() and uses == 0 and red.quantity == 3, "已知飞镖的消耗不应抹去支援实收")

for case, change in pairs({
    ["观察中同伴离场"] = function() ctx.game.scene.players = {} end,
    ["观察中再受伤"] = function() actor.hp = 580 end,
    ["回血仍未过线"] = function() actor.hp = 599 end,
}) do
    approach()
    step()
    assert(uses == 0)
    change()
    step()
    confirm(case)
end

approach()
step()
assert(uses == 0)
for _ = 1, 10 do
    step()
    if uses > 0 then break end
end
confirm("持续收到新投影但未再回血，最长等 0.5 秒")
-- 药品带来的回升不算新支援。即使旧同伴仍在，下一次缓慢失血也不可重复延迟。
for i = 1, 30 do
    if i % 10 == 0 then actor.hp = actor.hp - 50 end
    step()
    assert(uses == (i == 30 and 2 or 1), "不能复用旧记录或把自己的药效当作同伴治疗")
end
print("supported_potions: ok")
