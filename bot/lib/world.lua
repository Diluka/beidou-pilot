local M = {}

local function project_entity(entity, fields)
    local projected = {}
    for output, inputs in pairs(fields) do
        for _, input in ipairs(inputs) do
            local value = entity[input]
            if value ~= nil then
                projected[output] = value
                break
            end
        end
    end
    return projected
end

function M.observe(ctx)
    local game = ctx.game
    local observed_world = game and game.world
    local world = {
        ready = observed_world and observed_world.ready,
        map_id = observed_world and observed_world.map_id,
        scene_generation = observed_world and observed_world.scene_generation,
        now = ctx.tick and ctx.tick.time,
    }

    local source_character = game and game.character
    if source_character then
        world.character = project_entity(source_character, {
            id = {"id", "character_id"}, name = {"name"},
            x = {"x"}, y = {"y"}, velocity = {"velocity"}, hp = {"hp"}, max_hp = {"max_hp"},
            mp = {"mp"}, max_mp = {"max_mp"}, level = {"level"}, job = {"job"},
            strength = {"strength", "str"}, dexterity = {"dexterity", "dex"},
            intelligence = {"intelligence", "int"}, luck = {"luck", "luk"},
            pop = {"pop", "fame"}, fame = {"fame", "pop"},
            ability_points = {"ability_points", "ap"}, ap = {"ap", "ability_points"},
            skill_points = {"skill_points", "sp"}, sp = {"sp", "skill_points"},
            skills = {"skills"}, skills_complete = {"skills_complete"},
            buffs = {"buffs"}, buffs_status = {"buffs_status"},
            action_idle = {"action_idle"}, on_ground = {"on_ground"}, on_rope = {"on_rope"},
            physics = {"physics"}, movement = {"movement"}, attacking = {"attacking"},
            magic_origin_is_caster = {"magic_origin_is_caster"}, attack_profile = {"attack_profile"},
        })
    end

    local scene = game and game.scene
    -- 透传实体运动与来源。GUI 没有可验证的敌方弹体集合，未知不能解释为场上无弹。
    world.projectiles = scene and scene.projectiles
    world.projectiles_complete = scene and scene.projectiles_complete
    local monsters = scene and scene.monsters
    world.monsters_known = type(monsters) == "table"
    world.monsters_complete = scene and scene.monsters_complete
    if world.monsters_known then
        world.mobs = {}
        for _, monster in ipairs(monsters) do
            local mob = project_entity(monster, {
                object_id = {"object_id", "id"}, template_id = {"template_id", "monster_id"}, name = {"name"},
                x = {"x"}, y = {"y"}, velocity = {"velocity"}, active = {"active"},
                hp_sequence = {"hp_sequence"}, hp_source = {"hp_source"},
                attack_rect = {"attack_rect"}, can_fly = {"can_fly"}, undead = {"undead"},
            })
            if monster.hp ~= nil and monster.max_hp ~= nil and monster.max_hp > 0 then
                mob.hp_percent = monster.hp * 100 / monster.max_hp
            elseif monster.hp_percent ~= nil then
                mob.hp_percent = monster.hp_percent
            end
            if mob.active == nil and monster.hp ~= nil then mob.active = monster.hp > 0 end
            world.mobs[#world.mobs + 1] = mob
        end
    end

    local drops = scene and scene.drops
    world.drops_complete = scene and scene.drops_complete
    if type(drops) == "table" then
        world.drops = {}
        for _, drop in ipairs(drops) do
            world.drops[#world.drops + 1] = project_entity(drop, {
                object_id = {"object_id", "id"}, item_id = {"item_id"}, money = {"money"},
                x = {"x"}, y = {"y"}, landed = {"landed"},
            })
        end
    end

    local inventory = game and game.inventory
    world.inventory_info = inventory
    local items = inventory and (inventory.items or inventory)
    if type(items) == "table" then
        world.inventory = {}
        for _, item in ipairs(items) do
            world.inventory[#world.inventory + 1] = project_entity(item, {
                item_id = {"item_id", "id"}, quantity = {"quantity", "count"},
            })
        end
    end
    return world
end

return M
