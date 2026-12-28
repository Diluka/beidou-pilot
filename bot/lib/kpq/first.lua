-- 废都首关：队员各自领题，队长和已收齐的队员只打怪，不捡券。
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
        if q.coupons == 0 and q.passes == 1 then return "gathered" end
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

-- 看本端全部掉落，不限当前平台或视口。玩家也会在底层走廊整叠补券。
local function coupons(scene, x)
    if not scene.drops_complete then return end
    local empty, bottom = true, nil
    for _, drop in ipairs(scene.drops) do
        if not drop.item_id and not drop.money then empty = false end
        if drop.item_id == 4001007 and drop.landed ~= false then
            empty = false
            if drop.landed and drop.y >= 0 and (not bottom or math.abs(drop.x - x) < math.abs(bottom.x - x)) then
                bottom = drop
            end
        end
    end
    return empty, bottom
end

-- 原版一次拾取可能入包一整叠。只归还本人超出的部分，不指定下一位，也不替别人确认收齐。
local function share(ctx, s, q, vx)
    local c, p, now = ctx.game.character, ctx.game.player, ctx.tick.time
    q.phase = "share_coupons"
    walk(p)
    local pending = s.sharing
    if pending then
        if now - pending.start > 6 then return fail(p, "coupon_drop_unconfirmed") end
        local tx = p.status().slots.transaction
        if tx.feedback_session_id == ctx.tick.script_id then
            if tx.effect == "rejected" and not tx.dispatched then return fail(p, tx.reason) end
            if tx.dispatched and tx.input_action == "drop_item" and tx.session_id == ctx.tick.script_id then
                pending.sent = true
            end
        end
        if not pending.sent or not q.coupons or q.coupons == pending.before then return end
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
        ctx.game.log(("废都已放回 %d 张优惠券，剩 %d/%d"):format(pending.count, q.coupons, s.goal))
        s.sharing = nil
        return
    end

    if not c.on_ground or not vx then return end
    -- 克鲁特旁要留空给队长捡通行证，最后一份余券也不能挡住交接。
    if c.y >= 0 and c.x > 320 then return walk(p, c.y < 70 and "right" or "left") end
    if math.abs(vx) > 4 or not c.action_idle or ctx.tick.control_release_pending then return end
    for _, item in ipairs(ctx.game.inventory.items) do
        if item.inventory_type == 4 and item.item_id == 4001007 and item.drop_ref then
            local count = math.tointeger(math.min(q.coupons - s.goal, item.quantity))
            local ok, reason = p.drop_item(item.drop_ref, count)
            if ok then
                s.sharing = {start = now, slot = item.slot, remaining = item.quantity - count,
                    before = q.coupons, count = count}
            elseif reason ~= "input_busy" then return fail(p, reason) end
            return
        end
    end
    return fail(p, "coupon_source_unavailable")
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
        s.no_coupon_since = nil
        p.move(nil)
        return
    end
    if q.passes ~= 0 then return fail(p, "unexpected_pass_count") end
    if s.goal and q.coupons > s.goal then return share(ctx, s, q, vx) end
    if q.is_leader and q.coupons > 0 then return fail(p, "excess_coupons") end
    local asking = not q.is_leader and not s.goal
    local need = s.goal and q.coupons < s.goal
    if s.goal and not need then q.collected = true end
    if (q.returning or q.collected) and (asking or need) then return fail(p, "missing_coupons") end
    q.phase = asking and "question" or q.returning and "return" or need and "collect" or "assist"

    local empty, bottom
    if need then empty, bottom = coupons(scene, x) end
    if need and s.reported_count ~= q.coupons then
        if s.last_count ~= q.coupons then
            s.last_count, s.no_coupon_since = q.coupons, nil
        end
        if empty then
            s.no_coupon_since = s.no_coupon_since or now
            if now - s.no_coupon_since >= 30 then
                q.say(("我还差 %d 张优惠券（%d/%d），暂时没看到能捡的。"):format(s.goal - q.coupons, q.coupons, s.goal))
                s.reported_count = q.coupons
            end
        else
            s.no_coupon_since = nil
        end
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
    local field, k = fields.observe(ctx, s, q)
    if c.on_rope then
        s.grab, s.empty = nil, nil
        if x == 138 then return walk(p, "up") end
        if x ~= -437 then return leap("right") end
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

    local cross, cross_coupon, other_coupon = false, false, false
    local candidates, margin = {}, 19
    local function nearest(list, key, id)
        local target, distance = nil, math.huge
        for _, v in ipairs(list or {}) do
            if v[key] == id then
                local i = platform(v)
                -- 从绳上、隔壁或本台选怪共用同一份覆盖证据。
                if key == "template_id" then
                    if v.active == false or v.hp_percent == 0 or fields.covered(field, v, i, now) then
                        i = nil
                    else
                        candidates[#candidates+1] = {mob = v, here = i == k}
                    end
                end
                if key == "item_id" and i and i ~= k and not fields.can_collect(ctx, field, i) then i = nil end
                if i == k then
                    local dx = math.abs(v.x - x)
                    if dx < distance then target, distance = v, dx end
                elseif i then
                    if (k == 2 or k == 3) and i == 5 - k then
                        cross = true
                        if key == "item_id" and v.landed then cross_coupon = true end
                    end
                    if key == "item_id" and v.landed then other_coupon = true end
                end
            end
        end
        return target, distance
    end
    local drop, distance
    if need then drop, distance = nearest(scene.drops, "item_id", 4001007) end
    local mob = nearest(scene.monsters, "template_id", 9300001)
    local ready, uncertain
    if drop then
        fields.finish(ctx, field, "pickup")
        field.leave = nil
    elseif other_coupon and not (field.trip and field.trip.pickup and field.trip.k ~= k) then
        fields.finish(ctx, field, "pickup")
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
    if cross and (not other_coupon or cross_coupon) and fields.cross(ctx, field, 5 - k, cross_coupon) then
        local dir = k == 2 and "right" or "left"
        if k == 2 and x >= -173 or k == 3 and x <= -7 then return leap(dir) end
        return walk(p, dir)
    end
    if not other_coupon and not transit and not field.leave and now - s.empty < 2.1 then return walk(p) end
    if k >= 6 then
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
