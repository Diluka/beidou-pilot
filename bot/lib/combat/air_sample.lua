-- 本人出手环里的坐标是最近一帧的参考脚点，伤害是本机显示值，不代表服务器扣血。
local combat = require("lib.hunt.combat")
local journal = require("lib.io")
local M = {}

local function window(game, s)
    local feed = game.local_attacks
    if not feed or feed.status ~= "ok" or feed.character_id ~= s.actor then return end
    if feed.map_id ~= s.map or feed.scene_generation ~= s.scene then return end
    if not feed.first_seq or not feed.last_seq or not feed.observed_at_ms or not feed.events then return end
    if #feed.events == feed.last_seq - feed.first_seq + 1 then return feed end
end

function M.start(ctx, target_id, skill_id, source_y)
    local g, w, c = ctx.game, ctx.game.world, ctx.game.character
    local s = {
        actor = c.id,
        map = w.map_id,
        scene = w.scene_generation,
        target = target_id,
        skill = skill_id,
        source = source_y,
        y = c.y,
        start = ctx.tick.time,
    }
    ctx.state.air_sample = s
    local feed = window(g, s)
    if feed and c.on_ground == false and c.y and c.y < source_y then
        s.next_seq, s.at = feed.last_seq + 1, feed.observed_at_ms
    end
end

function M.observe(ctx)
    local s = ctx.state.air_sample
    if not s then return end
    local g, w, c = ctx.game, ctx.game.world, ctx.game.character
    if not w.ready or w.map_id ~= s.map or w.scene_generation ~= s.scene or not c or c.id ~= s.actor then
        ctx.state.air_sample = nil
        return
    end
    -- 先判落地。即便本拍同时收到同技能同对象的记录，也不能倒推它在空中发出。
    if c.on_ground then
        ctx.state.air_sample = nil
        g.log(("战斗跳跃落地 id=%d 技能%d 脚点%s"):format(s.target, s.skill, tostring(c.y)))
        journal.event(
            ctx,
            "agent/combat/air_landing",
            { target_id = s.target, skill_id = s.skill, y = c.y, seq = s.hit }
        )
        return
    end
    local seq = s.next_seq
    if not seq then return end
    local feed = window(g, s)
    if
        not feed
        or feed.first_seq > seq
        or feed.last_seq < seq - 1
        or ctx.tick.time - s.start > 1
        or c.on_ground ~= false
        or c.on_rope
        or c.physics and c.physics.on_ground == true
    then
        s.next_seq = nil
        return
    end
    if feed.last_seq < seq then return end
    -- 第一条记录即消耗本次机会；不跳过解析失败、MISS 或换目标去找下一击。
    s.next_seq = nil
    local event = feed.events[seq - feed.first_seq + 1]
    if
        not event
        or event.seq ~= seq
        or not event.parsed
        or event.skill_id ~= s.skill
        or not event.at_ms
        or event.at_ms < s.at
        or event.at_ms > feed.observed_at_ms
        or not event.y
        or event.y >= s.source
    then
        return
    end
    local hit = combat.attack(event, s.target).by_target[s.target]
    if not hit or hit.damage <= 0 or hit.unknown > 0 then return end
    s.hit = seq
    local line = "战斗跳跃 id=%d 技能%d 脚点%g→%g 出手%g 仍离地true 目标伤害%d 序号%d"
    g.log(line:format(s.target, s.skill, s.source, s.y, event.y, hit.damage, seq))
    journal.event(ctx, "agent/combat/air_sample", {
        target_id = s.target,
        skill_id = s.skill,
        seq = seq,
        source_y = s.source,
        accepted_y = s.y,
        attack_y = event.y,
        damage = hit.damage,
    })
end

return M
