-- 完整主控接线：已核实的单次交接、终态放键后续启、状态变化与显式取消。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local maintenance = require("lib.agent.maintenance")
local supply = require("lib.supply.plan")
local dir = "tmp/bot-test-build"
local root = dir .. "/agent-operation.request"
local game = {
    character = {status="ok", id=42, level=20, max_hp=100, max_mp=60, hp=100, x=10, y=20,
        mesos_checksum_valid=true, mesos=50000},
    world = {map_id=100, ready=true, instance_id="test", scene_generation=5},
    inventory = {status="ok", checksums_valid=true, equipped={}, capacities={["2"]=24}, items={
        {inventory_type=2,slot=1,item_id=2030000,quantity=20},
        {inventory_type=2,slot=2,item_id=2000001,quantity=398},
        {inventory_type=2,slot=3,item_id=2000003,quantity=400},
        {inventory_type=5,slot=1,item_id=5000001},
        {inventory_type=2,slot=4,item_id=2120000,quantity=200},
    }},
    scene = {npcs={{template_id=11,object_id=55,x=10,y=21}}},
}
local context = {game=game,state={bot_root=dir},tick={script_id=string.rep("a",32),time=3},plugins={}}
local shop = {map_id=100,npc_id=11,items={2030000,2000001,2000003,2120000}}
local catalog = supply.compile({shops={shop},food_id=2120000,items={
    {item_id=2030000,stack_max=100},{item_id=2120000,stack_max=200},
    {item_id=2000001,stack_max=100,recovery={hp=100}}, {item_id=2000003,stack_max=100,recovery={mp=50}},
}})
local function init()
    local worker = maintenance.new(context)
    worker.catalog = catalog
    return worker
end
local function action(worker, kind)
    local handoff = assert(maintenance.step(worker,context))
    assert(handoff.kind=="yield" and worker.handoff.operation.kind==kind)
    return worker.handoff
end
local function reply(handoff, result)
    result.map_id, result.scene_generation = game.world.map_id, game.world.scene_generation
    local resume = {}
    for k, v in pairs(handoff.resume) do resume[k]=v end
    context.agent_resume = {character_id=42, operation=handoff.operation, result=result, resume=resume}
    local worker = init()
    context.agent_resume = nil
    return worker
end
context.agent_maintenance=true
local checking=init()
game.dialog={dialog_open=true}
assert(not maintenance.step(checking,context) and not checking.pet.done)
game.dialog.dialog_open=false
local check=action(checking,"pet_check")
assert(check.operation.item_id==5000001 and check.operation.slot==1)
local already=reply(check,{ok=true,status="active"})
assert(maintenance.step(already,context).status=="active" and not already.handoff)
local stored=reply(check,{ok=true,status="stored"})
local summon=action(stored,"pet_summon")
local verified=reply(summon,{ok=true,status="active"})
assert(maintenance.step(verified,context).status=="active" and verified.pet.done)
local uncertain=reply(summon,{ok=true,status="stored"})
assert(maintenance.step(uncertain,context).status=="summon_unconfirmed" and not uncertain.handoff)
do
    local care=init()
    care.pet.done,care.pet.reason=true,"active"
    local row={item_id=5000001,slot=1,instance="4",active=true,fullness=70}
    game.character.pet_care={character_id=42,inventory_complete=true,generation=3,active_count=1,
        login_hp_item=0,login_mp_item=2000003,pets={row}}
    assert(not maintenance.step(care,context) and care.report.fullness==70)
    context.tick.time,row.fullness=13,69
    local food=maintenance.step(care,context)
    assert(food.kind=="start_care" and food.request.slot==4 and food.request.before==200 and food.request.instance==4)
    care.job={kind="feed",auto=true,request=food.request}
    local serving=action(care,"pet_feed")
    game.inventory.items[5].quantity,row.fullness=199,99
    local fed=reply(serving,{ok=true,status="fed",instance=4,fullness_after=99})
    assert(maintenance.step(fed,context).status=="fed" and fed.medicine.checks.feed=="confirmed")
    context.tick.time=14
    assert(not maintenance.step(fed,context))
    context.tick.time=24
    game.character.pet_care.login_equipment={["24"]=1812002,["25"]=1812003}
    local hp=assert(maintenance.step(fed,context))
    assert(hp.kind=="start_care" and hp.request.kind=="pet_hp" and hp.request.previous==0 and hp.request.slot==2)
    fed.job={kind="potion",auto=true,request=hp.request}
    local binding=action(fed,"pet_hp")
    game.character.pet_care.login_hp_item=2000001
    local bound=reply(binding,{ok=true,status="bound",instance=4,column="hp"})
    assert(maintenance.step(bound,context).status=="bound")
    assert(not maintenance.step(bound,context))
    assert(bound.report.medicine.hp=="correct" and bound.report.medicine.mp=="correct")
    game.inventory.items[5].quantity,context.tick.time=200,3
    game.character.pet_care=nil
end
context.agent_maintenance=nil
local worker=init()
assert(not maintenance.step(worker,context))
assert(worker.pet.reason=="summon_unconfirmed" and not worker.job)
assert(maintenance.start(worker,"supply","first"))
assert(not maintenance.step(worker,context))
local q=assert(worker.query)
local file=assert(io.open(q.path..".result", "wb"))
assert(file:write(q.header,"\nG\t100\nend\n")); assert(file:close())
local opened=action(worker,"shop_open")
assert(opened.operation.npc_id==11 and opened.operation.object_id==55)
local stopped=0
context.plugins.stop=function() stopped=stopped+1; return true end
local status={status="running",control_released=false}
context.tick.session_status=function() return status end
local sessions={movement={session_id="movement"}}
assert(not maintenance.release(worker,context,sessions) and stopped==1)
status.status="completed"
assert(not maintenance.release(worker,context,sessions) and stopped==1)
status.control_released=true
assert(maintenance.release(worker,context,sessions)==opened)
local wake=assert(io.open(root,"rb")); assert(wake:read("*l")==context.tick.script_id); wake:close()
assert(os.remove(root))
local live = {open=true,npc_id=11,busy=false,buy_items={{item_id=2000001,unit_price=50,bundle_quantity=1}}}
worker=reply(opened,{ok=true,shop=live})
local bought=action(worker,"shop_buy")
assert(bought.operation.item_id==2000001 and bought.operation.count==2 and bought.operation.unit_price==50)
local unknown=reply(bought,{ok=true,shop=live})
assert(maintenance.step(unknown,context).status=="wallet_unconfirmed")
local missing=reply(bought,{ok=true,shop=live})
missing.catalog=nil
assert(maintenance.step(missing,context).status=="supply_catalog_unavailable" and not missing.job)
game.character.mesos=49900
game.inventory.items[2].quantity=400
worker=reply(bought,{ok=true,shop=live})
local close=action(worker,"shop_close")
worker=reply(close,{ok=true})
local done=assert(maintenance.step(worker,context))
assert(done.status=="complete" and done.ok and not worker.job)
game.inventory.items[5].quantity=9
context.tick.time=20
game.dialog={dialog_open=true}
assert(not maintenance.step(worker,context), "不在教程对话中开始移动")
game.dialog.dialog_open=false
assert(maintenance.step(worker,context).kind=="start_supply")
assert(maintenance.start(worker,"supply",nil))
assert(not maintenance.step(worker,context) and worker.query)
local request=worker.query
maintenance.cancel(worker)
assert(not worker.job and request.reason=="route_cancelled")
context.tick.time=22
assert(not maintenance.step(worker,context) and not worker.job, "停止后不能为同一缺口自动出发")
game.character.mesos=0
context.tick.time=24
assert(maintenance.start(worker,"supply","empty"))
assert(maintenance.step(worker,context).status=="partial_safe" and not worker.query)
-- 真实来源的通用卷优先于同样一跳的付费传送，只认换场和精确扣卷两项证据。
local function prepare_scroll(n)
    game.world.map_id, game.world.scene_generation = 100030000, 7
    game.inventory.items[1].quantity = n
    game.character.mesos, game.character.on_ground, game.character.action_idle = 50000, true, true
    local test = init()
    assert(maintenance.start(test, "move", "test-scroll", 100000000))
    assert(not maintenance.step(test,context))
    local query = test.query
    local data = assert(io.open(query.path..".result", "wb"))
    assert(data:write(query.header,"\nG\t100000000\nT\t100000000\t800\ttown\nend\n")); assert(data:close())
    maintenance.step(test,context)
    return test
end
local calls=0
game.player={status=function() return {busy=false,held={},slots={}} end,
    return_scroll=function(id) assert(id==2030000); calls=calls+1; return true end}
assert(prepare_scroll(10).handoff.operation.kind=="teleport")
local scroll=prepare_scroll(11)
assert(scroll.scroll and not maintenance.step(scroll,context) and calls==1)
game.world.map_id,game.world.scene_generation=100000000,8
assert(not maintenance.step(scroll,context) and scroll.job)
game.inventory.items[1].quantity=10
assert(not maintenance.step(scroll,context))
assert(maintenance.step(scroll,context).status=="arrived" and calls==1)
local timeout=prepare_scroll(12)
assert(not maintenance.step(timeout,context))
context.tick.time=context.tick.time+9
assert(maintenance.step(timeout,context).status=="scroll_unconfirmed" and calls==2)
-- 续启后不能丢失原组和剩余可购组数；空组充值一笔，下一笔才是补缺组。
game.world.map_id,game.character.mesos=100,50000
game.inventory.items[1].quantity,game.inventory.items[5].quantity=19,200
game.inventory.equipped={{slot=-11,item_id=1472000}}
game.inventory.items[6]={inventory_type=2,slot=5,item_id=2070000,quantity=0}
shop.items[#shop.items+1],shop.recharge=2070000,true
catalog.by_id[2070000]={item_id=2070000,basic=true,stack_max=500}
catalog.sold[2070000]={shop}
worker=init()
assert(maintenance.start(worker,"supply","empty-group"))
assert(not maintenance.step(worker,context))
q=worker.query
file=assert(io.open(q.path..".result","wb")); file:write(q.header,"\nG\t100\nend\n");file:close()
opened=action(worker,"shop_open")
assert(opened.resume.new_groups==7 and opened.resume.needs_groups)
live.recharges={{item_id=2070000,slot=5,quantity=0,capacity=500,cost=157}}
live.groups={{item_id=2070000,capacity=500,cost=500}}
live.buy_items[#live.buy_items+1]={item_id=2030000,unit_price=400,bundle_quantity=1}
worker=reply(opened,{ok=true,shop=live})
local charge=action(worker,"shop_recharge")
assert(charge.operation.slot==5 and charge.operation.quantity==0 and charge.operation.cost==157)
assert(charge.resume.tx.groups_before=="5:2070000:0;" and not charge.resume.tx.slots_before)
game.character.mesos,game.inventory.items[6].quantity=49843,500
worker=reply(charge,{ok=true,shop=live})
local refill=action(worker,"shop_buy")
assert(refill.operation.item_id==2030000 and refill.operation.count==1)
game.inventory.items[1].quantity,game.character.mesos=20,49443
worker=reply(refill,{ok=true,shop=live})
local group=action(worker,"shop_buy_group")
assert(group.resume.new_groups==7 and group.operation.capacity==500 and group.operation.slot==nil)
game.inventory.items[7]={inventory_type=2,slot=6,item_id=2070000,quantity=500}
game.character.mesos=48943
worker=reply(group,{ok=true,shop=live})
assert(action(worker,"shop_buy_group").resume.new_groups==6)
local blocked=init()
assert(maintenance.start(blocked,"move","dialog",200))
game.dialog.dialog_open=true
assert(maintenance.step(blocked,context).kind=="wait" and not blocked.query and blocked.job.id=="dialog")
game.dialog.dialog_open=false
assert(not maintenance.step(blocked,context) and blocked.query and blocked.job.id=="dialog")
game.dialog.dialog_open=true
assert(maintenance.step(blocked,context).kind=="wait" and not blocked.query)
maintenance.cancel(blocked)
game.dialog.dialog_open=false
assert(not maintenance.step(blocked,context) and not blocked.job)

-- 自动传送已经确认落地。遇到探索提示时保留原补给和返程目标；关窗后只走余程。
local function landing()
    local target = {kind="supply",auto=false,id="restock",target=100,npc=11,origin=120,
        pet_reason="active",previous={kind="hunt",request_id="hunt",map_id=120}}
    return reply({operation={kind="teleport",destination=100},resume=target}, {ok=true,status="arrived"})
end
game.dialog={dialog_open=true,npc_id=9000066,dialog_type=0,script_dialog_open=false,
    registered_talk_count=1,focused_talk_dialog_open=true,choices={},lines={"探索说明"}}
local arrival=landing()
local notice=action(arrival,"dismiss_notice")
assert(notice.resume.id=="restock" and notice.resume.previous.request_id=="hunt" and notice.resume.no_teleport)
local pending=reply(notice,{ok=false,reason="agent_notice_unconfirmed"})
assert(maintenance.step(pending,context).kind=="wait" and not pending.handoff)
context.tick.time=context.tick.time+11
assert(maintenance.step(pending,context).status=="agent_notice_unconfirmed" and not pending.job)
context.agent_maintenance=true
assert(not maintenance.step(pending,context) and not pending.handoff, "同一页未确认时不能换主控重发")
local completed=reply(notice,{ok=true,status="dismissed"})
game.dialog.dialog_open=false
local next_step=action(completed,"shop_open")
assert(next_step.operation.npc_id==11 and next_step.resume.id=="restock" and next_step.resume.no_teleport)

game.dialog.dialog_open=true
game.dialog.choices={{link_id=5}}
local other=landing()
assert(maintenance.step(other,context).kind=="wait" and not other.handoff)
game.world.scene_generation=game.world.scene_generation+1
assert(maintenance.step(other,context).status=="dialog_scene_changed")
game.dialog.choices={}
local midway=init()
assert(maintenance.start(midway,"supply","original"))
midway.job.npc,midway.job.target,midway.job.approached=11,100,true
midway.child={request_id="leg"}
assert(maintenance.step(midway,context,{request_id="leg",state="failed",reason="dialog_open"}).kind=="yield")
assert(not midway.child and not midway.job.approached and midway.job.id=="original" and midway.handoff.operation.kind=="dismiss_notice")
game.dialog.dialog_open=false
local offline=init()
offline.catalog=supply.compile({shops={},food_id=2120000,items={catalog.by_id[2000001],catalog.by_id[2000003],catalog.by_id[2120000]}})
offline.pet.done,offline.pet.reason=true,"active"
game.inventory.items[5].quantity=4
game.character.pet_care={character_id=42,inventory_complete=true,active_count=1,
    pets={{item_id=5000001,slot=1,instance="4",active=true,fullness=69}}}
local meal=assert(maintenance.step(offline,context))
assert(meal.kind=="start_care" and meal.request.kind=="pet_feed" and offline.report.hp_item==2000001)
assert(not maintenance.start(offline,"supply","unavailable") and not maintenance.step(offline,context))
print("maintenance: confirmed shop handoff, stock checks and cancellation passed")
