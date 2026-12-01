local io_module = require("lib.io")
local M = {}

-- Optionally return the requested target from this snapshot and its fresh HP drop.
function M.observe(ctx, world, selected_id, silent)
    local scene = ctx.state.mob_hp
    local selected, selected_drop
    if not world.ready or world.map_id == nil or world.scene_generation == nil or type(world.mobs) ~= "table" then
        ctx.state.mob_hp = nil
        return
    end
    if scene and (scene.map_id ~= world.map_id or scene.generation ~= world.scene_generation) then
        ctx.state.mob_hp, scene = nil, nil
    end

    for _, mob in ipairs(world.mobs) do
        local id, seq, hp = mob.object_id, mob.hp_sequence, mob.hp_percent
        if selected_id and id == selected_id then selected = mob end
        local sample = mob.hp_source == "server_mob_hp" and type(seq) == "number" and seq > 0 and seq % 1 == 0
            and type(hp) == "number" and hp >= 1 and hp <= 100 and hp % 1 == 0
        if id and (scene or sample) then
            if not scene then
                scene = {map_id = world.map_id, generation = world.scene_generation, objects = {}}
                ctx.state.mob_hp = scene
            end
            local row = scene.objects[id]
            -- Native sequence values never identify two different HP values.
            if row and (row.template_id ~= mob.template_id or sample and (seq < row.sequence
                or seq == row.sequence and row.hp ~= nil and hp ~= row.hp)) then
                scene.objects[id], row = nil, nil
            end
            if row then
                row.present = true
                if not sample then
                    row.hp = nil
                elseif seq ~= row.sequence or row.hp == nil then
                    -- A skipped sequence may hide a native HP-bar clear (0 is not
                    -- published). Start a new baseline instead of bridging it.
                    if seq == row.sequence + 1 and row.hp and hp < row.hp then
                        local delta = row.hp - hp
                        if mob == selected then selected_drop = delta end
                        row.damage, row.hits = row.damage + delta, row.hits + 1
                        if not silent then
                            io_module.event(ctx, "observation/mob_hp_drop", {map_id = world.map_id,
                                scene_generation = world.scene_generation, object_id = id, template_id = mob.template_id,
                                session_id = ctx.tick.script_id, first_observed_at = row.started_at, hp_sequence = seq,
                                hp_before = row.hp, hp_percent = hp, delta_hp = delta,
                                damage_percent = row.damage, hit_count = row.hits})
                        end
                    end
                    row.hp, row.sequence = hp, seq
                end
            elseif sample then
                scene.objects[id] = {present = true, template_id = mob.template_id, hp = hp, sequence = seq,
                    started_at = ctx.tick.time, damage = 0, hits = 0}
            end
        end
    end
    if scene then
        for id, row in pairs(scene.objects) do
            if row.present then row.present = nil
            else scene.objects[id] = nil end -- Absence does not establish death.
        end
    end
    return selected, selected_drop
end

return M
