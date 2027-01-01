-- 连续瞄准期间，只认本机出手环新增的同技能、同对象正伤害。它不证明服务器扣血。
local combat = require("lib.hunt.combat")
local M = {}

function M.observe(previous, feed, world, target, skill)
    if not feed or feed.status ~= "ok" or feed.character_id ~= world.character.id
        or feed.map_id ~= world.map_id or feed.scene_generation ~= world.scene_generation
        or not feed.first_seq or not feed.last_seq or not feed.observed_at_ms or not feed.events
        or #feed.events ~= feed.last_seq - feed.first_seq + 1 then return end
    local cursor = {actor = feed.character_id, map = feed.map_id, scene = feed.scene_generation,
        id = target.object_id, template = target.template_id, skill = skill, seq = feed.last_seq, at = feed.observed_at_ms}
    if not previous or previous.actor ~= cursor.actor or previous.map ~= cursor.map or previous.scene ~= cursor.scene
        or previous.id ~= cursor.id or previous.template ~= cursor.template or previous.skill ~= skill
        or previous.seq < feed.first_seq - 1 or previous.seq >= cursor.seq or previous.at > cursor.at then return cursor end
    local at, hit = previous.at, nil
    for seq = previous.seq + 1, cursor.seq do
        local event = feed.events[seq - feed.first_seq + 1]
        if event.seq ~= seq or not event.at_ms or event.at_ms < at or event.at_ms > cursor.at then return cursor end
        at = event.at_ms
        if event.parsed and event.skill_id == skill then
            local result = combat.attack(event, cursor.id).by_target[cursor.id]
            if result and result.damage > 0 then hit = seq end
        end
    end
    return cursor, hit
end

return M
