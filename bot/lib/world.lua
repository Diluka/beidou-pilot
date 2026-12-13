local config = require("lib.config")
local defaults = require("defaults")
local M = {}
local cached_config

local function read_config(root)
    if cached_config then return cached_config end
    local settings = {}
    for key, value in pairs(defaults) do settings[key] = value end

    local configured = config.read_values(root)
    for key, raw in pairs(configured or {}) do
        local default = defaults[key]
        if default ~= nil then
            if type(default) == "string" then
                settings[key] = raw
            elseif type(default) == "number" then
                local parsed = tonumber(raw)
                if parsed ~= nil then settings[key] = parsed end
            end
        end
    end
    cached_config = settings
    return cached_config
end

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
    local root = config.root(ctx)
    local settings = read_config(root)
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
            x = {"x"}, y = {"y"}, hp = {"hp"}, max_hp = {"max_hp"},
            mp = {"mp"}, max_mp = {"max_mp"}, level = {"level"}, job = {"job"},
            strength = {"strength", "str"}, dexterity = {"dexterity", "dex"},
            intelligence = {"intelligence", "int"}, luck = {"luck", "luk"},
            pop = {"pop", "fame"}, fame = {"fame", "pop"},
            ability_points = {"ability_points", "ap"}, ap = {"ap", "ability_points"},
            skill_points = {"skill_points", "sp"}, sp = {"sp", "skill_points"},
            skills = {"skills"}, skills_complete = {"skills_complete"},
            action_idle = {"action_idle"}, on_ground = {"on_ground"}, on_rope = {"on_rope"},
            physics = {"physics"}, movement = {"movement"}, attacking = {"attacking"},
            magic_origin_is_caster = {"magic_origin_is_caster"}, attack_profile = {"attack_profile"},
        })
    end

    local scene = game and game.scene
    local players = scene and scene.players
    if type(players) == "table" then
        local character_id, name
        local target = ctx.state and ctx.state.bot and ctx.state.bot.target
        if target and not require("lib.target").selector(target) then
            local target_id = tonumber(target)
            if target_id then
                character_id, name = target_id, nil
            else
                name, character_id = target, nil
            end
        end

        local owner
        if character_id then
            for _, player in ipairs(players) do
                if (player.character_id or player.id) == character_id then
                    owner = player
                    break
                end
            end
        end
        if not owner and name then
            for _, player in ipairs(players) do
                if player.name == name then
                    owner = player
                    break
                end
            end
        end

        if owner then
            world.owner = project_entity(owner, {
                name = {"name"}, character_id = {"character_id", "id"},
                x = {"x"}, y = {"y"},
            })
            world.owner.present = true
            if source_character and source_character.x ~= nil and source_character.y ~= nil
                and owner.x ~= nil and owner.y ~= nil then
                local dx, dy = source_character.x - owner.x, source_character.y - owner.y
                world.owner.distance = math.sqrt(dx * dx + dy * dy)
            end
        elseif (name or character_id) and scene.players_complete == true then
            world.owner = {present = false}
        end
    end

    local monsters = scene and scene.monsters
    world.monsters_known = type(monsters) == "table"
    world.monsters_complete = scene and scene.monsters_complete
    if world.monsters_known then
        world.mobs = {}
        for _, monster in ipairs(monsters) do
            local mob = project_entity(monster, {
                object_id = {"object_id", "id"}, template_id = {"template_id", "monster_id"}, name = {"name"},
                x = {"x"}, y = {"y"}, active = {"active"},
                hp_sequence = {"hp_sequence"}, hp_source = {"hp_source"},
                attack_rect = {"attack_rect"}, can_fly = {"can_fly"},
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
    if world.ready == true then
        local monsters_complete, drops_complete = world.monsters_complete, world.drops_complete
        if monsters_complete == false or drops_complete == false
            or (monsters_complete == true and not world.monsters_known)
            or (drops_complete == true and type(drops) ~= "table") then
            world.metrics_complete = false
        elseif monsters_complete == true and drops_complete == true then
            world.metrics_complete = true
        end
        -- List coverage is not a kill ledger or a source for the actor's experience gain.
        world.metrics_targets_complete, world.metrics_exp_attributable = false, false
    end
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
