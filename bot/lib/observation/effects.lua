-- 只比较接收端相邻 tick 的实读值。对象的本地身份不能跨脚本、客户端或观察缺口复用。
-- 主动请求/扣蓝不是命中证据；状态来源可确认技能种类，不能由此确认施法者。
local M = {}

local function states(c)
    if c.buffs_status ~= "ok" or not c.buffs then return end
    local result = {}
    for _, b in ipairs(c.buffs) do
        if not b.stat then return end
        local key = (b.disease and "disease:" or "buff:") .. b.stat
        if result[key] then return end
        result[key] = { stat = b.stat, disease = b.disease == true, value = b.value, source = b.buff_id,
            remaining_ms = b.remaining_ms }
    end
    return result
end

local function creatures(scene, catalog, previous, tick)
    if not scene or not scene.monsters_complete or not scene.monsters then return end
    local mobs, seen = {}, {}
    for _, m in ipairs(scene.monsters) do
        local id = m.object_id
        if not id or id <= 0 or seen[id] then return end
        seen[id] = true
        if m.active then
            local template = m.template_id and m.template_id > 0 and m.template_id or nil
            local old = previous and previous[id]
            local hp, seq = m.hp_percent, m.hp_sequence
            if m.hp_source ~= "server_mob_hp" or not seq or seq < 1 or seq % 1 ~= 0
                or not hp or hp < 1 or hp > 100 or hp % 1 ~= 0 then hp, seq = nil, nil end
            local same = template and old and old.template_id == template
            if same and old.sequence and (not seq or seq < old.sequence or seq == old.sequence and hp ~= old.hp) then
                same = false
            end
            local mob = { kind = "monster", object_id = id, template_id = template,
                first_tick = same and old.first_tick or tick, hp = hp, sequence = seq }
            if template and catalog and catalog.undead then mob.undead = catalog.undead[template] end
            local box = m.attack_rect
            if box then mob.attack_rect = { left = box.left, top = box.top, right = box.right, bottom = box.bottom } end
            mobs[id] = mob
        end
    end
    return mobs
end

local function continuous(a, b, max_interval)
    return a and b.instance == a.instance and b.session == a.session and b.actor == a.actor and b.map == a.map
        and b.scene == a.scene and b.index == a.index + 1 and b.time > a.time and b.time - a.time <= max_interval
end

-- prev 必须是相同观测者上一次返回的样本。max_interval 由调用者按采样节奏传入（秒）。
function M.observe(ctx, catalog, prev, max_interval)
    local g, t = ctx.game, ctx.tick
    local w, c = g.world, g.character
    if not w or not w.ready or not w.instance_id or not w.scene_generation or not w.map_id or not c or not c.id
        or not t.script_id or not t.index or not t.time then return nil, "identity_unknown" end
    local s = { instance = w.instance_id, session = t.script_id, actor = c.id, map = w.map_id, scene = w.scene_generation,
        index = t.index, time = t.time, hp = c.hp, max_hp = c.max_hp, mp = c.mp, max_mp = c.max_mp, states = states(c) }
    local linked = continuous(prev, s, max_interval)
    s.mobs = creatures(g.scene, catalog, linked and prev.mobs, t.index)
    -- ok 只代表本端收包缓存可读，不能保证入场前和特殊状态包齐全。
    s.monsters_complete, s.states_complete = s.mobs ~= nil, s.states ~= nil
    s.attribution = "unknown"
    if not linked then return s, prev and "observation_gap" or "baseline" end
    s.previous = prev.index
    -- 仅列净变化。上限变化、自然恢复、受击、其他施法与用药均可能混入该区间。
    if s.hp and prev.hp and s.hp ~= prev.hp then s.hp_delta = s.hp - prev.hp end
    if s.mp and prev.mp and s.mp ~= prev.mp then s.mp_delta = s.mp - prev.mp end
    if s.states and prev.states then
        local changes = {}
        for key, after in pairs(s.states) do
            local before = prev.states[key]
            if not before or after.source ~= before.source or after.value ~= before.value
                or after.remaining_ms and before.remaining_ms and after.remaining_ms > before.remaining_ms then
                changes[key] = { before = before, after = after }
            end
        end
        for key, before in pairs(prev.states) do
            if not s.states[key] then changes[key] = { before = before } end
        end
        s.changes = changes
    end
    if s.mobs and prev.mobs then
        for id, m in pairs(s.mobs) do
            local old = prev.mobs[id]
            if old and old.first_tick == m.first_tick and old.sequence and m.sequence == old.sequence + 1 then
                m.hp_delta = m.hp - old.hp
            end
        end
    end
    return s
end

-- 将观察绑定到指定时刻的本端目标。即使观察到下降也不能把它记作本次动作的击杀或独占伤害。
function M.target(baseline, current, id)
    if not baseline or not current or baseline.instance ~= current.instance or baseline.session ~= current.session
        or baseline.scene ~= current.scene or baseline.map ~= current.map or baseline.actor ~= current.actor then
        return nil, "scope_changed"
    end
    if not baseline.mobs or not current.mobs then return nil, "monsters_incomplete" end
    local a, b = baseline.mobs[id], current.mobs[id]
    if not a or not b then return nil, "target_absent" end
    if not a.template_id or not b.template_id then return nil, "template_unknown" end
    if a.first_tick ~= b.first_tick or a.template_id ~= b.template_id then return nil, "target_changed" end
    if not a.hp or not b.hp then return nil, "hp_unknown" end
    if b.sequence ~= a.sequence + 1 or current.index <= baseline.index then return nil, "hp_update_unconfirmed" end
    return { before = a.hp, after = b.hp, change = b.hp - a.hp, object_id = id, template_id = b.template_id,
        first_tick = b.first_tick, attribution = "unknown" }
end

return M
