-- 废都首关：队员各自领题，队长和已收齐的队员只打怪，不主动捡券。
local attack = require("lib.kpq.attack")
local fields = require("lib.kpq.fields")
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
            local cost = math.abs(peer.x - drop.x) + math.abs(peer.y - drop.y)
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
    local pending = s.sharing
    if pending then
        local tx = p.status().slots.transaction
        local mine = tx.feedback_session_id == ctx.tick.script_id
        local current = mine and tx.input_action == "drop_item" and tx.session_id == ctx.tick.script_id
        if not pending.sent and mine and tx.effect == "rejected" and tx.dispatched == false then
            -- 原版明确在移动物品之前退出。关窗、放键或背包没变本身都不能作为拒绝回执。
            if tx.reason == "drop_gate_interrupted" or tx.reason == "drop_native_gate_closed" then
                p.stop("owned")
                s.sharing, s.next_share = nil, now + 1
                return
            end
            return fail(p, tx.reason)
        end
        if current and tx.dispatched then pending.sent = true end
        if not pending.sent or not q.coupons or q.coupons == pending.before then
            if now - pending.start > 6 then
                if not pending.sent and not current then return fail(p, "coupon_drop_unconfirmed") end
                q.phase = "wait_coupon_result"
                if not pending.warned then
                    pending.warned = true
                    q.say("我在等退券结果，请检查弹窗，别重复丢券。")
                    ctx.game.log(("废都等待退券 已派发%s 原数%d 退%d 现数%s 反馈%s"):format(
                        pending.sent == true, pending.before, pending.count, q.coupons, tx.reason))
                end
                -- 已派发可让出输入等扣减；门禁尚未返回时必须保留原意图才能收到确切结果。
                if pending.sent and current then p.stop("owned") end
            end
            return
        end
        local remaining = 0
        for _, item in ipairs(ctx.game.inventory.items) do
            if item.inventory_type == 4 and item.slot == pending.slot then
                if item.item_id ~= 4001007 then return fail(p, "coupon_slot_changed") end
                remaining = item.quantity
            end
        end
        if remaining ~= pending.remaining or q.coupons ~= pending.before - pending.count then
            return fail(p, "coupon_count_changed")
        end
        p.stop("owned")
        ctx.game.log(("废都已放回 %d 张优惠券，剩 %d/%d"):format(pending.count, q.coupons, keep))
        -- 实机前一叠刚扣减就操作下一叠，间隔 356ms 时第二笔未出包；给落地动画留一秒。
        s.sharing, s.next_share = nil, now + 1
        return
    end

    if not c.on_ground or not vx then return end
    -- 克鲁特旁要留空给队长捡通行证，最后一份余券也不能挡住交接。
    if c.y >= 0 and c.x > 320 then return walk(p, c.y < 70 and "right" or "left") end
    if math.abs(vx) > 4 or not c.action_idle or ctx.tick.control_release_pending or now < (s.next_share or 0) then return end
    -- 动作结束时背包仍可能忙。等原版允许后再选当拍的源槽，不提前占事务槽。
    if not c.drop_gate_open then return end
    -- 先用最大的一叠，避免背包前面的零头把一次退券拆成两笔事务。
    local source
    for _, item in ipairs(ctx.game.inventory.items) do
        if item.inventory_type == 4 and item.item_id == 4001007 and item.drop_ref
            and (not source or item.quantity > source.quantity) then source = item end
    end
    if not source then return fail(p, "coupon_source_unavailable") end
    local count = math.tointeger(math.min(q.coupons - keep, source.quantity))
    local ok, reason = p.drop_item(source.drop_ref, count)
    if ok then
        s.sharing = {start = now, slot = source.slot, remaining = source.quantity - count,
            before = q.coupons, count = count}
    elseif reason ~= "input_busy" then return fail(p, reason) end
end

local function pickup(p, s, drop, now)
    walk(p)
    -- 原版拾取是保持键；单拍脉冲后留出入包时间，数量只认背包。
    if drop.landed and (not s.pick or now - s.pick > 0.55) then
        p.pickup()
        s.pick = now
    end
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
    if q.passes ~= 0 then return fail(p, "unexpected_pass_count") end
    local asking = not q.is_leader and not s.goal
    -- 第一次整叠补券仍立即分余量。助攻途中宠物又捡到券时，不在战场上打断助攻反复丢物。
    local assisting = q.collected or q.is_leader
    local sharing = not asking and q.coupons > (s.goal or 0) and (not assisting or c.on_ground and y >= 70)
    local need = s.goal and q.coupons < s.goal
    if s.goal and q.coupons == s.goal then q.collected = true end
    if (q.returning or q.collected) and (asking or need) then return fail(p, "missing_coupons") end
    q.phase = sharing and "share_coupons" or asking and "question" or q.returning and "return" or need and "collect" or "assist"

    local bottom, assigned
    if need then
        if not s.next_report or now >= s.next_report then
            q.say(("我还差 %d 张优惠券（%d/%d）。"):format(s.goal - q.coupons, q.coupons, s.goal))
            s.next_report = now + 180
        end
        bottom, assigned = coupons(scene, c, q)
    end
    local id = bottom and bottom.object_id
    if id and id ~= s.bottom then ctx.game.log(("废都取底层券 对象%d"):format(id)) end
    s.bottom = id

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
    -- 挂绳时没有地面或速度读数，原地等待不会落地。沿用回程的离绳动作，落稳后再选槽。
    if sharing then
        s.grab = nil
        if c.on_rope then return leap("right") end
        return share(ctx, s, q, vx)
    end
    if asking or q.returning or bottom then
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
        if q.is_leader then return "gathered" end
        s.dialog = asking and "question" or "redeem"
        return dialog(ctx, s, q)
    end

    s.leap = nil
    local field, k = fields.observe(ctx, s, q, assigned)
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

    local other_coupon, below
    local candidates, margin = {}, 19
    local function nearest(list, key, id)
        local target, distance = nil, math.huge
        for _, v in ipairs(list or {}) do
            if v[key] == id then
                local i = platform(v)
                -- 人已经在这里，队友也在打不是放弃合击的理由。
                if key == "template_id" then
                    if v.active == false or v.hp_percent == 0 then
                        i = nil
                    else
                        candidates[#candidates+1] = {mob = v, here = i == k}
                    end
                end
                if i == k then
                    local dx = math.abs(v.x - x)
                    if dx < distance then target, distance = v, dx end
                elseif i and key == "item_id" and v.landed and fields.can_collect(ctx, field, i, v) then
                    other_coupon = true
                    if floors[i].via == k then below = v end
                end
            end
        end
        return target, distance
    end
    local drop, distance
    if need then drop, distance = nearest(assigned, "item_id", 4001007) end
    local mob = nearest(scene.monsters, "template_id", 9300001)
    local ready, uncertain
    if drop then
        fields.finish(ctx, field, "pickup")
        field.leave = nil
    elseif other_coupon and not (field.trip and field.trip.pickup and field.trip.k ~= k) then
        fields.finish(ctx, field, "pickup")
        if below then fields.start(ctx, field, platform(below), below) end
        mob = nil
    elseif field.leave == k or field.trip and field.trip.pickup and field.trip.k ~= k then
        mob = nil
    else
        ready, uncertain = attack.ready(ctx, candidates, floors[k], margin)
        if ready then mob = ready.mob end
        if mob and not fields.engage(ctx, field, k, mob, ready) then
            if not field.trip or field.trip.k == k then field.leave = k end
            mob = nil
        end
    end
    local target = drop or mob
    if target then
        s.empty, s.down = nil, nil
        if drop and distance < 15 then return pickup(p, s, drop, now) end
        if not drop then
            local acted, reason, aimed = attack.step(ctx, s, q, mob, ready)
            if acted == nil then return fail(p, reason) end
            if aimed then fields.aimed(ctx, field, mob) end
            if acted then return end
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
        s.enter = now
    end
    if now - s.enter > 5 then return fail(p, "gate_not_confirmed") end
    p.move(now - s.enter < 0.3 and "up" or nil)
end

return M
