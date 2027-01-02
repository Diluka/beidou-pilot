-- 废都首关：队员各自领题，队长和已收齐的队员只打怪，不主动捡券。
local attack = require("lib.combat.opportunity")
local encounter = require("lib.combat.encounter")
local loot = require("lib.loot")
local drop_item = require("lib.drop_item")
local fields = require("lib.kpq.fields")
local focus = require("lib.combat.focus")
local gate = require("lib.party_quest.gate")
local pool = require("lib.agent.goal_pool")
local floors, platform = fields.floors, fields.platform
local M = {}

local answers = {
    ["战士首次转职所需最低等级"] = 10,
    ["战士首次转职所需最低力量（STR）"] = 35,
    ["魔法师首次转职所需最低智力（INT）"] = 20,
    ["弓箭手首次转职所需最低敏捷（DEX）"] = 25,
    ["飞侠首次转职所需最低敏捷（DEX）"] = 25,
    ["二次转职所需最低等级"] = 30,
    ["魔法师首次转职所需最低等级"] = 8,
}

local function walk(p, dir)
    p.move(nil)
    if dir then p.move(dir) end
end

local function fail(p, reason)
    p.stop("owned")
    return "failed", reason
end

-- 对话打开时服务端就可能扣券。请求发出后只推进这一轮对话，绝不因库存先变而再点一次。
local function dialog(ctx, s, q)
    local p, now = ctx.game.player, ctx.tick.time
    q.phase = s.dialog
    if s.dialog == "confirm_pass" then
        if q.coupons == 0 and q.passes == 1 then
            s.dialog = nil
            return "gathered"
        end
        if now - s.closed > 5 then return fail(p, "pass_not_confirmed") end
        return
    end
    if not s.page then
        local text, reason = q.talk(9020001)
        if reason then return fail(p, reason) end
        if text then s.page = text:gsub("%s", "") end
        return
    end
    local closed, reason = q.reply("next")
    if reason then return fail(p, reason) end
    if not closed then return end
    local page = s.page
    s.page = nil
    if s.dialog == "question" then
        s.goal = answers[page:match("^收集与(.-)相同数量的通行证。$")]
        if not s.goal then return fail(p, "unknown_coupon_question") end
        s.dialog = nil
    else
        -- 错答页也含“正确的答案”，且会重复题目。
        if not page:find("^这是正确的答案！为此，你刚刚获得了一个通行证") then
            return fail(p, "coupon_answer_rejected")
        end
        s.dialog, s.closed = "confirm_pass", now
    end
end

-- 看不到地面一叠有多少张。按各端都能看到的站位选一个人，等距沿用名册顺序。
-- 不用出手、宠物或落券消失推断谁已收齐，只认本关的报满信号。
local function collector(q, drop)
    local k = platform(drop)
    local best, same, distance
    for _, id in ipairs(q.crew) do
        local peer = q.players[id]
        if peer and not q.ready[id] and not q.gathered[id] then
            local here = k and platform(peer) == k or drop.y >= 0 and peer.y >= 0
            local cost = k and not here and fields.collect_cost(peer, k, drop)
                or math.abs(peer.x - drop.x) + math.abs(peer.y - drop.y)
            if not best or here and not same or here == same and cost < distance then
                best, same, distance = id, here, cost
            end
        end
    end
    return best
end

-- 地面、站台、绳上及中转只看分给本人的券。
local function coupons(scene, c, q)
    local bottom, assigned = nil, {}
    for _, drop in ipairs(scene.drops or {}) do
        if drop.item_id == 4001007 and scene.players_complete ~= false and collector(q, drop) == c.id then
            assigned[#assigned+1] = drop
            if scene.drops_complete and drop.landed and drop.y >= 0
                and (not bottom or math.abs(drop.x - c.x) < math.abs(bottom.x - c.x)) then
                bottom = drop
            end
        end
    end
    return bottom, assigned
end

-- 原版一次拾取可能入包一整叠。只归还本人超出的部分，不指定下一位，也不替别人确认收齐。
local function share(ctx, s, q, vx)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    local keep = s.goal or 0
    q.phase = "share_coupons"
    walk(p)
    local op = s.sharing
    if not op then
        if not c.on_ground or not vx then return end
        -- 克鲁特旁留给通行许可证。按当前最大一叠分批退回，不能动答题所需的份额。
        if c.y >= 0 and c.x > 320 then return walk(p, c.y < 70 and "right" or "left") end
        if math.abs(vx) > 4 or now < (s.next_share or 0) then return end
        local largest = 0
        for _, item in ipairs(ctx.game.inventory.items) do
            if item.item_id == 4001007 and item.drop_ref then largest = math.max(largest, item.quantity) end
        end
        op = {item_id = 4001007, count = math.min(q.coupons - keep, largest)}
    end
    local status, reason = drop_item.step(ctx, op)
    if status == "failed" then return fail(p, reason) end
    if status == "success" then
        ctx.game.log(("废都已放回 %d 张证书，剩 %d/%d"):format(op.count, q.coupons, keep))
        -- 实机前一叠刚扣减就操作下一叠，间隔 356ms 时第二笔未出包；给落地动画留一秒。
        s.sharing, s.next_share = nil, now + 1
    elseif op.started then
        s.sharing = op
        if now - op.started > 6 then
            q.phase = "wait_coupon_result"
            if not op.warned then
                op.warned = true
                q.say("我在等证书退回的结果，请检查弹窗，别重复丢证书。")
                ctx.game.log(("废都等待退回证书 原数%d 退%d 反馈%s"):format(op.before, op.count, reason))
            end
        end
    elseif s.sharing then
        s.sharing, s.next_share = nil, now + 1
    end
end

local function pickup(p, s, drop, now)
    walk(p)
    local ok, reason = loot.pulse(p, s, drop, now, 0.55)
    if ok == nil then return fail(p, reason) end
end

local margin = 19

-- 一叠至少一张，只用这个下界判断是否值得收尾；报满仍只看背包。
local function plan(ctx, s, q, k, bottom)
    local field, view = s.fields, s.focus
    local c, scene = ctx.game.character, ctx.game.scene
    local drop, other, below
    local distance, landed = math.huge, 0
    for _, item in ipairs(field.coupons or {}) do
        if item.landed then
            local i = platform(item)
            if i == k then
                landed = landed + 1
                local dx = math.abs(item.x - c.x)
                if dx < distance then drop, distance = item, dx end
            elseif i and fields.can_collect(ctx, field, i, item) then
                other, landed = true, landed + 1
                if floors[i].via == k then below = item end
            elseif bottom and item.y >= 0 then
                landed = landed + 1
            end
        end
    end

    local trip = field.trip
    local transit = trip and trip.pickup and trip.k ~= k and not trip.fallen
    local loot = drop or other or bottom
    local uncertain
    -- 先收脚下、正在赶往和足以收尾的券，其余按本拍出手机会和绕路成本选。
    local collect = loot and (distance < 15 or landed >= field.shortage or drop and trip and trip.pickup)
    if field.leave ~= k and not transit and not collect then
        -- 完整观察确认上一只已退出时，先扫同台落券，避免不断补进的新怪把券拖到消失。
        local ended = drop and scene.monsters_complete and trip and trip.target
        local candidates, here, nearest = {}, {}, nil
        for _, mob in ipairs(scene.monsters or {}) do
            if mob.template_id == 9300001 and mob.active ~= false and mob.hp_percent ~= 0 then
                if ended == mob.object_id then ended = nil end
                local row = {mob = mob, here = platform(mob) == k, distance = math.abs(mob.x - c.x)}
                candidates[#candidates+1] = row
                if row.here then
                    here[#here+1] = row
                    if not nearest or row.distance < nearest.distance then nearest = row end
                end
            end
        end
        local ready
        if not ended then
            ready, uncertain = attack.ready(ctx, candidates, floors[k], margin, view)
            if not ready and nearest then
                local swing, pending = attack.swing(ctx, s, q, nearest.mob, here)
                ready, uncertain = swing, uncertain or pending
            end
        end
        -- 若回绳后仍会选接战，直接靠近本台目标，避免回绳后又跳回本台。
        local choice = ready
        if not choice and nearest and not drop and not bottom and not below
            and (not other or fields.prefers_battle(ctx, field)) then
            choice = focus.pick(view, here, nearest)
        end
        if choice then
            if fields.engage(ctx, field, k, choice.mob, ready) then return {mob = choice.mob, ready = ready} end
            if not field.trip or field.trip.k == k then field.leave = k end
        elseif loot and uncertain and trip and trip.target and c.action_idle == false then
            -- 出手后摇不代表接战已结束；动作恢复后重新核对射程。
            return {busy = true}
        end
    end
    if drop and (not transit or distance < 15) then
        if not transit and not (trip and trip.pickup and trip.coupon == drop.object_id) then
            fields.finish(ctx, field, "pickup")
            fields.start(ctx, field, k, drop)
        end
        field.leave = nil
        return {drop = drop}
    end
    if bottom and not transit then return {bottom = bottom} end
    if other and not transit then
        fields.finish(ctx, field, "pickup")
        if below then fields.start(ctx, field, platform(below), below) end
    end
    return {other = other, uncertain = uncertain}
end

function M.step(ctx, s, q)
    local c, p, scene, now = ctx.game.character, ctx.game.player, ctx.game.scene, ctx.tick.time
    local x, y = c.x, c.y
    local vx = c.physics and c.physics.velocity and c.physics.velocity.x
    p.pickup(false)
    p.jump(false)
    -- 续盾等动作可能吃掉第一次起跳。原生保持键不会连跳，至少空出一整拍放键。
    local pressed = s.pressed
    s.pressed = nil
    local function hop()
        if c.action_idle and not pressed then
            s.pressed = true
            p.jump()
        end
    end
    if q.hold then
        p.move(nil)
        return
    end
    p.skill(nil)
    if s.dialog then return dialog(ctx, s, q) end
    if s.sharing then return share(ctx, s, q, vx) end
    if q.coupons == nil or q.passes == nil then
        p.move(nil)
        return
    end
    -- 首次接手时可能已经换好了通行证，直接回交接点，不重领题目或再换一次。
    local has_pass = q.passes > 0
    local asking = not has_pass and not q.is_leader and not s.goal
    local need = not has_pass and s.goal and q.coupons < s.goal
    if s.goal and q.coupons == s.goal then q.collected = true end
    if (q.returning or q.collected) and (asking or need) then return fail(p, "missing_coupons") end
    if has_pass then
        q.collected, q.phase = true, "return"
    elseif asking or need then
        q.phase = asking and "question" or "collect"
    else
        -- 首次超量必须先分。报满后能顺路退券就退，否则继续助攻；全员齐后先下楼，
        -- 到底层才让换证依赖退券，避免挂绳时两个需求相互等待。
        s.goals = s.goals or pool.new()
        local ready = q.collected or q.is_leader
        local at_bottom = c.on_ground and y >= 70
        local blocked
        if ready then
            if not at_bottom then
                blocked = "not_at_bottom"
            elseif x > 320 then
                -- 回程时退券目标还负责先走出交证区；助攻时不为退券改道。
                if not q.returning then blocked = "handoff_area" end
            elseif not vx or not c.action_idle or not c.drop_gate_open or now < (s.next_share or 0) then
                blocked = "drop_busy"
            end
        end
        pool.update(s.goals, "share_coupons", q.coupons > (s.goal or 0), pool.NORMAL, blocked)
        pool.update(s.goals, "return", ready, pool.URGENT, not q.returning and "waiting_party",
            at_bottom and "share_coupons" or nil)
        pool.update(s.goals, "assist", ready and not q.returning, pool.BACKGROUND)
        local goal = pool.first(s.goals)
        q.phase = goal and goal.id or "wait_coupon_gate"
    end

    local bottom, assigned
    if need then
        if not s.next_report or now >= s.next_report then
            q.say(("我还差 %d 张证书（%d/%d）。"):format(s.goal - q.coupons, q.coupons, s.goal))
            s.next_report = now + 180
        end
        bottom, assigned = coupons(scene, c, q)
    end

    local function leap(dir)
        s.leap, s.side = now + 0.45, dir
        walk(p, dir)
        p.jump()
    end
    local function lower()
        if not s.down then
            s.down = now
            walk(p, "down")
        elseif now - s.down < 0.18 then
            p.move("down")
            p.jump(now - s.down > 0.06)
        elseif now - s.down > 0.8 then
            s.down = nil
            walk(p, x < -437 and "right" or "left")
        end
    end
    if s.leap and now < s.leap then
        p.move(s.side)
        p.jump(now < s.leap - 0.3)
        return
    end
    if q.phase == "wait_coupon_gate" then return walk(p) end
    -- 挂绳时没有地面或速度读数，原地等待不会落地。沿用回程的离绳动作，落稳后再选槽。
    if q.phase == "share_coupons" then
        s.grab = nil
        if c.on_rope then return leap("right") end
        return share(ctx, s, q, vx)
    end
    local field, k, action
    if q.phase == "collect" or q.phase == "assist" then
        focus.observe(ctx, s)
        field, k = fields.observe(ctx, s, q, assigned)
        field.shortage = need and s.goal - q.coupons or 0
        if k then
            action = plan(ctx, s, q, k, bottom)
            bottom = action.bottom
        elseif field.trip and (field.trip.route or not c.on_ground and not field.trip.landed) then
            -- 已选台爬绳或正飞向落脚点，不为刚出现的底层券折返。
            bottom = nil
        end
    end
    local id = bottom and bottom.object_id
    if id and id ~= s.bottom then ctx.game.log(("废都取底层券 对象%d"):format(id)) end
    s.bottom = id
    if asking or q.phase == "return" or bottom then
        s.grab = nil
        if s.fields then fields.finish(ctx, s.fields, "task") end
        if c.on_rope then return leap("right") end
        -- 在克鲁特旁 (541,107) 丢出的券会落到坡脚 (541,55)。上跳接近落点时就能捡。
        local under = bottom and math.abs(x - bottom.x) < 15
        if under and math.abs(y - bottom.y) < 30 then return pickup(p, s, bottom, now) end
        if not c.on_ground then return walk(p) end
        if y < 70 then return lower() end
        if bottom then
            if under then
                walk(p)
                if vx and math.abs(vx) < 4 then hop() end
                return
            end
            return walk(p, x < bottom.x and "right" or "left")
        end
        if math.abs(x - 545) >= 15 then return walk(p, x < 545 and "right" or "left") end
        walk(p)
        if not vx or math.abs(vx) > 4 then return end
        if q.is_leader or has_pass then return "gathered" end
        s.dialog = asking and "question" or "redeem"
        return dialog(ctx, s, q)
    end

    s.leap = nil
    if c.on_rope then
        s.grab, s.empty = nil, nil
        if x == 138 then return walk(p, "up") end
        if not fields.on_middle(c) then return leap("right") end
        if y > -232 then return walk(p, "up") end
        local route = fields.route(ctx, field, q, need)
        if not route then return walk(p) end
        if field.descend and y < floors[route].jump then return walk(p, "down") end
        field.descend = nil
        if y > floors[route].jump then return walk(p, "up") end
        if not fields.depart(ctx, field) then return walk(p) end
        local right = route == 2 or route >= 8
        return leap(right and "right" or "left")
    end
    if not c.on_ground then
        if s.grab then p.move("up") end
        return
    end
    s.grab = nil
    if not k then
        if y >= 70 or (x < -369 and x >= -460) then
            if not vx then return walk(p) end
            local dx = -437 - x
            if math.abs(dx) < 8 and math.abs(vx) < 4 then
                s.grab = true
                walk(p, "up")
                hop()
            elseif math.abs(dx) < 8 or dx * vx > 0 and math.abs(dx) < 15 and math.abs(vx) > 15 then
                walk(p)
            else
                walk(p, dx > 0 and "right" or "left")
            end
        elseif y > -260 and x >= 20 and x <= 550 then
            -- 右坡带横速起跳会反复越过短绳。下跳到底层，由中绳重新选台。
            return lower()
        else
            walk(p, x < -437 and "right" or "left")
        end
        return
    end

    if action.busy then return walk(p) end
    local drop, mob, ready = action.drop, action.mob, action.ready
    local other_coupon, uncertain = action.other, action.uncertain
    local target = drop or mob
    if target then
        s.empty, s.down = nil, nil
        if drop and math.abs(drop.x - x) < 15 then return pickup(p, s, drop, now) end
        if not drop then
            local acted, reason, aimed, stance = encounter.target(ctx, q, mob)
            if acted == nil then return fail(p, reason) end
            if aimed then fields.aimed(ctx, field, mob) end
            if acted then return end
            if stance.x and math.abs(stance.y - y) < 12 then target = stance end
        end
        local f, inset = floors[k], drop and 5 or margin
        local dest = math.max(f.from + inset, math.min(f.to - inset, target.x))
        if math.abs(dest - x) < 9 then return walk(p) end
        return walk(p, dest < x and "left" or "right")
    end
    local transit = field.trip and field.trip.k ~= k
    s.empty = s.empty or now
    if not other_coupon and (not transit or uncertain) and not field.leave and now - s.empty < 1.1 then return walk(p) end
    if not transit then fields.finish(ctx, field, "leave") end
    if not other_coupon and not transit and not field.leave and now - s.empty < 2.1 then return walk(p) end
    -- 横向能攻击不代表能跳过缺口。借道时只需走到两台重叠处，从那里下跳。
    local destination = transit and field.trip.k
    if destination and floors[destination].via == k then
        local upper, lower_floor = floors[k], floors[destination]
        if x < math.max(upper.from, lower_floor.from) + margin then return walk(p, "right") end
        if x > math.min(upper.to, lower_floor.to) - margin then return walk(p, "left") end
    elseif k >= 6 then
        local dest = k <= 7 and -745 or -211
        if math.abs(x - dest) > 35 then return walk(p, x < dest and "right" or "left") end
    end
    if k == 1 or k == 2 then
        walk(p, k == 1 and "right" or "left")
        if k == 1 and x >= -508 or k == 2 and x <= -350 then
            s.grab = true
            p.move("up")
            hop()
        end
        return
    end
    lower()
end

function M.gate(ctx, s, q)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    q.phase = "gate"
    if not q.clear then return fail(p, "gate_not_open") end
    if not s.enter then
        -- 交证时可能走到了克鲁特左边的玩家身旁，仍在同一条通向门的地面。
        if c.x < 420 or c.x > 760 or c.y < 100 or c.y > 121 then return fail(p, "not_at_cloto") end
        local dx = 716 - c.x
        if math.abs(dx) > 14 then
            s.still = nil
            return walk(p, dx > 0 and "right" or "left")
        end
        walk(p)
        local vx = c.physics and c.physics.velocity and c.physics.velocity.x
        if not c.on_ground or not vx or math.abs(vx) > 4 then s.still = nil; return end
        -- 首位队员没有排队缓冲。实测刚停下就按上可能留在原图，和机关门一样先站稳。
        s.still = s.still or now
        if q.wait_gate or now - s.still < 0.32 then return end
    end
    local reason = gate.press(ctx, s, 5)
    if reason then return fail(p, reason) end
end

return M
