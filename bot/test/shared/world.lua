local observe = require("lib.world").observe
local scene = {}
local ctx = {
    tick = {time = 1},
    state = {bot_root = "test-role"},
    game = {
        world = {ready = true, map_id = 7, scene_generation = 2},
        character = {
            id = 44, x = 2, y = 3, hp = 9, on_ground = false, str = 35, dex = 4, int = 5, luk = 6,
            ability_points = 5, skill_points = 7, skills = {["1001004"] = {level = 1}}, skills_complete = true,
        },
        scene = scene,
        inventory = {items = {{item_id = 200, quantity = 4}}},
    },
}
local unknown = observe(ctx)
assert(not unknown.monsters_known and unknown.mobs == nil and unknown.drops == nil)
assert(unknown.monsters_complete == nil and unknown.drops_complete == nil)
scene.monsters, scene.drops = {}, {}
scene.monsters_complete, scene.drops_complete = true, false
local empty = observe(ctx)
assert(empty.monsters_known and empty.monsters_complete and #empty.mobs == 0)
assert(empty.drops_complete == false and #empty.drops == 0)
scene.monsters = {
    {object_id = 41, template_id = 100, x = 10, y = 11, hp_percent = 83, hp_sequence = 7, hp_source = "server_mob_hp"},
    {object_id = 42, template_id = 101, undead = false},
    {object_id = 43, template_id = 102, undead = true, hp = 5, max_hp = 10},
}
scene.drops = {{object_id = 30, item_id = 400, x = 12, y = 13, landed = true}}
scene.drops_complete = true
local world = observe(ctx)
assert(world.ready and world.map_id == 7 and world.scene_generation == 2 and world.now == 1)
assert(world.character.id == 44 and world.character.on_ground == false and world.character.max_hp == nil)
assert(world.character.ap == 5 and world.character.sp == 7)
assert(world.character.strength == 35 and world.character.dexterity == 4
    and world.character.intelligence == 5 and world.character.luck == 6)
assert(world.character.skills_complete and world.character.skills["1001004"].level == 1)
assert(world.inventory[1].quantity == 4 and world.drops_complete and world.drops[1].landed)
local first, second = world.mobs[1], world.mobs[2]
assert(first.object_id == 41 and first.hp_percent == 83 and first.hp_sequence == 7
    and first.hp_source == "server_mob_hp")
assert(second.object_id == 42 and second.hp_percent == nil and second.hp_sequence == nil and second.hp_source == nil)
assert(world.mobs[3].hp_percent == 50 and world.mobs[3].active)
assert(first.undead == nil and second.undead == false and world.mobs[3].undead == true)
