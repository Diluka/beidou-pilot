local f = assert(io.open("bot/quest/consumable.lua")); local source = f:read("*a"); f:close()
assert(source:match("^%-%- @tick%.gear 4\n"), "use requests must clear on the next native tick")
local tick = assert(load(source .. "\nreturn main"))()
local original = io.open
local config = {"item_id=2000000", "character_id=42", "map_id=100000000", "scene_generation=1", "instance_id=instance-1"}
local switches = {}
io.open = function(path, mode)
    assert((path == "/work/bot/quest/consumable.conf" or path == "/work/bot/config.conf") and mode == "r")
    local lines = path == "/work/bot/config.conf" and switches or config
    local i = 0
    return {lines=function() return function() i=i+1; return lines[i] end end, close=function() end}
end
local uses, releases, accept, feedback = 0, 0, true, {}
local ctx = {state={}, tick={scene_generation=1,script_id="use-session"}, scene={instance_id="instance-1",character_id=42,map_id=100000000,scene_generation=1},
    game={inventory={status="ok",checksums_valid=true,unavailable={},capacities={[2]=96},items={{inventory_type=2,slot=1,item_id=2000000,quantity=1}}}, world={instance_id="instance-1",ready=true,map_id=100000000,scene_generation=1},player={
        use_item=function(id)
            if id==nil then releases=releases+1; return true end
            assert(id==2000000); uses=uses+1; return accept
        end,
        status=function() return feedback end,
    }}}
local function run(expected, dispatched, other_session)
    ctx.state={}; feedback={slots={item={input_action="use_item",input_item_id=2000000,
        session_id="use-session",feedback_session_id=other_session or "use-session",dispatched=dispatched}}}
    local before=uses; assert(tick(ctx)==nil); assert(uses==before+1)
    local status, reason=tick(ctx); assert(reason==expected and status==(expected=="dispatched" and "done" or "failed"))
    tick(ctx); assert(uses==before+1)
end
run("dispatched", true); run("dispatch_unknown", false); run("dispatch_unknown", nil)
run("dispatch_unknown", true, "other-session")
ctx.state={}; accept=false
local status, reason=tick(ctx); assert(status=="failed" and reason=="draft_rejected")
ctx.state={}; ctx.scene.character_id=43; local before=uses
status, reason=tick(ctx); assert(status=="failed" and reason=="identity_mismatch" and uses==before)
ctx.scene.character_id=42; ctx.state={}; config={"item_id=1", "item_id=2"}
status, reason=tick(ctx); assert(status=="failed" and reason=="invalid_config")
ctx.state={}; config={"item_id=2000000", "character_id=42", "map_id=100000000", "scene_generation=1", "instance_id=instance-1"}; accept=true
ctx.game.inventory.items[1].quantity=2; before=uses
status, reason=tick(ctx); assert(status=="failed" and reason=="inventory_quantity_not_one" and uses==before)
ctx.state={}; ctx.game.inventory.checksums_valid=false
status, reason=tick(ctx); assert(status=="failed" and reason=="inventory_unknown" and uses==before)
ctx.state={}; ctx.game.inventory.checksums_valid=true; ctx.game.inventory.items[1].quantity=1
assert(tick(ctx)==nil); feedback={reason="native_input_rejected"}
status, reason=tick(ctx); assert(status=="failed" and reason=="dispatch_unknown")
assert(releases==10)
for module, id in pairs({quest = 2000000, potions = 2000000, scroll = 2030000, buff_items = 2002000}) do
    switches = {"manage_" .. module .. "=0"}
    config[1] = "item_id=" .. id
    ctx.game.inventory.items[1].item_id = id
    ctx.state = {}
    before = uses
    status, reason = tick(ctx)
    assert(status == "failed" and reason == "management_disabled" and uses == before)
end
io.open=original
print("quest consumable tests passed")
