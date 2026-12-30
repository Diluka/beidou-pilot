-- 完整主控接线：已核实的单次交接、终态放键后续启、状态变化与显式取消。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local maintenance = require("lib.agent.maintenance")
local supply = require("lib.supply.plan")
local dir = "tmp/bot-test-build"
local root = dir .. "/agent-operation.request"
local config = require("lib.config")
local function settings(values)
    local read=config.read
    config.read=function() return values or {} end
    config.refresh(dir)
    config.read=read
end
local game = {
    character = {status="ok", id=42, level=20, max_hp=100, max_mp=60, hp=100, x=10, y=20, on_ground=true,
        mesos_checksum_valid=true, mesos=50000},
    world = {map_id=100, ready=true, instance_id="test", scene_generation=5},
    inventory = {status="ok", checksums_valid=true, equipped={}, capacities={["2"]=24}, items={
        {inventory_type=2,slot=1,item_id=2030000,quantity=20},
        {inventory_type=2,slot=2,item_id=2000001,quantity=398},
        {inventory_type=2,slot=3,item_id=2000003,quantity=400},
        {inventory_type=5,slot=1,item_id=5000001},
        {inventory_type=2,slot=4,item_id=2120000,quantity=200},
    }},
    scene = {monsters_complete=true,monsters={},npcs={{template_id=11,object_id=55,x=10,y=21}}},
}
local context = {game=game,state={bot_root=dir},tick={script_id=string.rep("a",32),time=3,index=1},plugins={},
    scene={map_id=100,scene_generation=5,character_id=42,terrain={status="available",monster_spawns={}}}}
local shop = {map_id=100,npc_id=11,items={2030000,2000001,2000003,2120000}}
local catalog = supply.compile({shops={shop},food_id=2120000,items={
    {item_id=2030000,stack_max=100},{item_id=2120000,stack_max=200},
    {item_id=2000001,stack_max=100,recovery={hp=100}}, {item_id=2000003,stack_max=100,recovery={mp=50}},
    {item_id=2000002,stack_max=100,recovery={hp=300}}, {item_id=2000006,stack_max=100,recovery={mp=300}},
    {item_id=2000016,stack_max=100,recovery={hp=300}}, {item_id=2000018,stack_max=100,recovery={mp=300}},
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
    local resume = assert(load(require("lib.serialize")(handoff.resume), "@resume", "t", {}))()
    game.shop = result.shop
    context.agent_resume = {character_id=42, previous_session=context.tick.script_id,
        operation=handoff.operation, result=result, resume=resume}
    local worker = init()
    context.agent_resume = nil
    return worker
end
context.agent_maintenance=true
do
    -- 闲时、无怪、无窗口，或补给已接管目标时，才为缺药角色兑换。
    local original, clock = game.inventory, os.time
    local now = 20000 * 86400 - 8 * 3600 + 30
    os.time = function() return now end
    local caps = {["2"]=24, ["4"]=1, ["5"]=1}
    local bag = {{inventory_type=2,slot=1,item_id=2430033,quantity=30}}
    local function fill(free)
        for i=#bag,2,-1 do bag[i]=nil end
        for i=2,caps["2"]-free do bag[i]={inventory_type=2,slot=i,item_id=2030000,quantity=100} end
    end
    game.inventory = {status="ok", checksums_valid=true, equipped={}, capacities=caps, items=bag}
    game.ui = {status="ok", windows={}}
    local opts = {manage_pet="0", manage_restock="0"}
    settings({manage_pet="0", manage_restock="0", manage_manuals="0"})
    assert(not maintenance.step(init(),context))
    settings(opts)
    assert(not maintenance.step(init(),context,nil,false,"hunt"))
    game.character.on_ground=false
    assert(not maintenance.step(init(),context))
    game.character.on_ground=true
    context.scene.terrain.monster_spawns={{x=1,y=1}}
    assert(not maintenance.step(init(),context))
    context.scene.terrain.monster_spawns={}
    game.ui.windows={{inventory={}}}
    assert(not maintenance.step(init(),context))
    game.ui.windows={}
    game.character.max_hp,game.character.max_mp=751,601
    assert(not maintenance.step(init(),context))
    game.character.max_hp=616
    bag[2]={inventory_type=2,slot=2,item_id=2000018,quantity=99}
    assert(action(init(),"redeem").operation.count==10) -- 蓝药满一组不阻止补红，需留出新槽。
    bag[2].quantity=61
    assert(action(init(),"redeem").operation.count==10)
    fill(2)
    bag[2]={inventory_type=2,slot=2,item_id=2000018,quantity=61}
    assert(action(init(),"redeem").operation.count==3) -- 两格放红药和万能药，蓝药只能合堆三份。
    fill(23)
    bag[2]=nil
    assert(action(init(),"redeem").operation.count==10)
    bag[2]={inventory_type=4,slot=1,item_id=4006001,quantity=95}
    bag[3]={inventory_type=5,slot=1,item_id=5451000,quantity=99.0}
    local one=action(init(),"redeem").operation.count
    assert(one==1 and math.type(one)=="integer")
    bag[3].quantity=100
    assert(not maintenance.step(init(),context))
    bag[2],bag[3]=nil,nil
    game.character.max_hp,game.character.max_mp=100,60
    bag[2],bag[3]=original.items[2],original.items[3]
    assert(not maintenance.step(init(),context)) -- 同等或更强的可用存量足够。
    bag[2],bag[3]=nil,nil
    for free=3,6 do
        fill(free)
        assert(action(init(),"redeem").operation.count==10)
    end
    fill(2)
    opts.manage_expand="0"
    settings(opts)
    assert(not maintenance.step(init(),context)) -- 不能预借扣书释放的槽。
    opts.manage_expand,opts.manage_cash=nil,"0"
    settings(opts)
    assert(not maintenance.step(init(),context))
    opts.manage_cash=nil
    settings(opts)
    local cleanup_catalog=supply.compile({shops={{map_id=100,npc_id=11,items={},accepts={[2]=true}}},
        food_id=2120000,items={catalog.by_id[2120000],catalog.by_id[2030000],
            catalog.by_id[2000016],catalog.by_id[2000018]},
        commerce={items={[2044901]={info={known=true,plain=true}}},item_ids={},reserved={},
            max_count=2000,max_proceeds=100000,equipment_max_cost=0}})
    for free=0,2 do
        fill(free)
        bag[2]={inventory_type=2,slot=2,item_id=2044901,quantity=1}
        local w=init()
        w.catalog=cleanup_catalog
        assert(maintenance.step(w,context).kind=="start_supply" and not w.handoff,"同栏可清，先不付费扩格")
        assert(maintenance.start(w,"supply"))
        maintenance.cancel(w,context)
        context.tick.time=context.tick.time+2
        assert(action(w,"expand").operation.capacity==24,"已尝试同一库存后，不反复出发或阻止扩格")
    end
    fill(2)
    bag[2]={inventory_type=2,slot=2,item_id=2050004,quantity=97}
    assert(action(init(),"redeem").operation.count==3) -- 限量合堆，不为较大批次付费。
    fill(2)
    local changed=init()
    action(changed,"expand")
    fill(23)
    assert(maintenance.release(changed,context,{}).status=="stock_changed")
    local denied=init()
    action(denied,"redeem")
    settings({manage_pet="0", manage_restock="0", manage_manuals="0"})
    assert(maintenance.release(denied,context,{}).status=="management_disabled")
    settings(opts)
    local unpublished=init()
    action(unpublished,"redeem")
    local rename=os.rename
    os.rename=function(src,dst) if dst~=root then return rename(src,dst) end end
    assert(maintenance.release(unpublished,context,{}).status=="handoff_publish_failed")
    os.rename=rename
    local function issue(kind)
        local fresh=init()
        local handoff=action(fresh,kind)
        assert(maintenance.release(fresh,context,{})==handoff)
        assert(os.remove(root))
        return handoff
    end
    local refused=issue("redeem")
    local w=reply(refused,{ok=false,status="rejected",reason="inventory_full"})
    assert(w.report.redeem=="inventory_full" and not w.job and not maintenance.step(w,context))
    now=now+299
    assert(not maintenance.step(init(),context))
    now=now+1
    local exchange=issue("redeem")
    local recovered=reply(exchange,{ok=true,status="redeemed",count=10})
    assert(not recovered.job and recovered.report.redeem=="redeemed" and not maintenance.step(recovered,context))
    now=now+300
    do
        -- 弓手已有 275/296 瓶商店药、237 本书、5 个空位，宠物两栏仍应换成奖励药。
        local c = game.character
        c.max_hp,c.max_mp=616,372
        fill(5)
        for i,id in ipairs({2430033,2430033,2430033,2000002,2000002,2000002,2000006,2000006,2000006,2120000}) do
            bag[i].item_id,bag[i].quantity=id,100
        end
        bag[3].quantity,bag[6].quantity,bag[9].quantity=37,75,96
        caps["5"],bag[20]=2,original.items[4]
        local row={item_id=5000001,slot=1,instance="4",active=true,fullness=90}
        local facts={character_id=42,inventory_complete=true,generation=3,active_count=1,pets={row},
            hp_item=2000002,mp_item=2000006,equipment={["24"]=1812002,["25"]=1812003}}
        c.pet_care=facts
        local function active()
            local worker=init()
            worker.pet.done,worker.pet.reason=true,"active"
            return worker
        end
        for _,key in ipairs({"manage_pet","manage_potions","manage_manuals"}) do
            settings({manage_restock="0",[key]="0"})
            assert(not maintenance.step(active(),context),key)
        end
        settings({manage_restock="0"})
        assert(not maintenance.step(active(),context,nil,false,"follow"))
        row.active,facts.active_count=false,0
        assert(not maintenance.step(active(),context))
        row.active,facts.active_count=true,1
        facts.equipment["25"]=nil
        bag[11].item_id,facts.hp_item=2000016,2000016
        assert(not maintenance.step(active(),context),"只穿红药挂件，不为蓝药开书")
        facts.equipment["25"]=1812003
        c.max_mp=1000
        assert(action(active(),"redeem").operation.count==10,"宠物蓝药不要求恢复半量")
        bag[11].item_id,facts.hp_item,c.max_mp=2030000,2000002,372
        local denied=active()
        action(denied,"redeem")
        settings({manage_restock="0",manage_potions="0"})
        assert(maintenance.release(denied,context,{}).status=="stock_changed")
        settings({manage_restock="0"})
        facts.hp_item=0
        local idle=active()
        local exchange=action(idle,"redeem")
        assert(not idle.care_request and not idle.stock.low and idle.stock.free_slots==5 and exchange.operation.count==10)
        assert(maintenance.release(idle,context,{})==exchange and os.remove(root))
        bag[1].quantity=90
        bag[21]={inventory_type=2,slot=20,item_id=2000016,quantity=100}
        bag[22]={inventory_type=2,slot=21,item_id=2000018,quantity=100}
        local stocked=reply(exchange,{ok=true,status="redeemed",count=10})
        local hp=maintenance.step(stocked,context).request
        assert(hp.kind=="pet_hp" and hp.item_id==2000016 and hp.slot==20)
        stocked.job={kind="potion",auto=true,request=hp}
        local binding=action(stocked,"pet_hp")
        facts.hp_item=2000016
        local bound=reply(binding,{ok=true,status="bound",instance=4,column="hp"})
        assert(maintenance.step(bound,context).status=="bound")
        local mp=maintenance.step(bound,context).request
        assert(mp.kind=="pet_mp" and mp.item_id==2000018 and mp.slot==21)
        now=now+300
        settings()
        bag[22]=nil
        local follower=active()
        local start=maintenance.step(follower,context,nil,false,"follow")
        assert(start.kind=="start_supply" and start.manual_only and not follower.shortage)
        assert(maintenance.start(follower,"supply",nil,nil,100))
        follower.job.previous={kind="follow",character_id=42,target="Leader"}
        follower.job.manual_only=start.manual_only
        local book=action(follower,"redeem")
        assert(maintenance.release(follower,context,{})==book and os.remove(root))
        bag[1].quantity=80
        bag[22]={inventory_type=2,slot=21,item_id=2000018,quantity=100}
        local resumed=reply(book,{ok=true,status="redeemed",count=10})
        -- 收到奖励后只剩两格，此时还有可清理物，不应记成本轮已清过。
        bag[23]={inventory_type=2,slot=22,item_id=2050004,quantity=10}
        bag[12].item_id=2044901
        resumed.catalog=cleanup_catalog
        local outcome=maintenance.step(resumed,context)
        assert(outcome.ok and outcome.previous.target=="Leader" and not resumed.query and #resumed.stock.orders>0)
        assert(resumed.stock.consume_cleanup and not resumed.last_cleanup and not resumed.last_shortage)
        now=now+300
        c.max_hp,c.max_mp,c.pet_care=100,60,nil
        caps["5"],bag[1].quantity=1,30
        fill(23)
    end
    do
        local previous = {kind="follow",character_id=42,target="Leader"}
        settings({manage_pet="0"})
        game.character.mesos=0
        fill(2)
        assert(not maintenance.step(init(),context,nil,false,"follow"),"零金币不可因只能扩格而打断跟随")
        fill(23)
        bag[2]={inventory_type=2,slot=2,item_id=2030000,quantity=20}
        game.character.mesos=800
        local landed=init()
        assert(maintenance.start(landed,"supply",nil,100,120))
        landed.job.npc,game.character.on_ground=11,false
        assert(not maintenance.step(landed,context) and landed.query)
        local quote=assert(io.open(landed.query.path..".result","wb"))
        assert(quote:write(landed.query.header,"\nG\t120\nT\t120\t800\ttown\nend\n")); assert(quote:close())
        game.character.on_ground=true
        assert(action(landed,"redeem").resume.return_fare==800)
        maintenance.cancel(landed,context)
        game.character.mesos=0
        local fresh=init()
        assert(maintenance.step(fresh,context,nil,false,"follow").kind=="start_supply")
        assert(maintenance.start(fresh,"supply",nil,nil,100))
        fresh.job.previous=previous
        local book=action(fresh,"redeem")
        assert(not fresh.query and book.resume.previous==previous and book.resume.manual_attempted)
        settings({manage_pet="0",manage_manuals="0"})
        assert(maintenance.release(fresh,context,{}).status=="management_disabled")
        settings({manage_pet="0"})
        local function exchange_supply(id)
            local w=init()
            assert(maintenance.start(w,"supply",id,nil,100))
            w.job.previous=previous
            local op=action(w,"redeem")
            assert(maintenance.release(w,context,{})==op and os.remove(root))
            return op
        end
        book=exchange_supply()
        bag[1].quantity=20
        bag[3]={inventory_type=2,slot=3,item_id=2000016,quantity=100}
        bag[4]={inventory_type=2,slot=4,item_id=2000018,quantity=100}
        game.character.mesos=10000
        local resumed=reply(book,{ok=true,status="redeemed",count=10})
        local outcome=maintenance.step(resumed,context)
        assert(outcome.ok and outcome.previous.kind=="follow" and outcome.previous.target==previous.target)
        assert(not resumed.query and #resumed.stock.orders==0)
        bag[3],bag[4]=nil,nil
        now=now+300
        local unknown_supply=reply(exchange_supply("manual"),{ok=false,status="unconfirmed"})
        local blocked=maintenance.step(unknown_supply,context)
        assert(not blocked.ok and blocked.status=="redeem_unconfirmed" and not unknown_supply.query)
        assert(os.remove(dir.."/agent-redeem.receipt.lua"))
        settings(opts)
        bag[1].quantity,bag[2],game.character.mesos=30,nil,50000
    end
    local unknown=issue("redeem")
    assert(reply(unknown,{ok=false,status="unconfirmed"}).report.redeem=="unconfirmed")
    now=now+86400
    assert(not maintenance.step(init(),context)) -- 跨日普通重启不重复使用未决的书。
    assert(os.remove(dir.."/agent-redeem.receipt.lua"))
    fill(2)
    local expansion=issue("expand")
    assert(expansion.operation.capacity==24)
    caps["2"]=32
    local after=reply(expansion,{ok=true,status="expanded",capacity_after=32,price=6800})
    assert(after.report.expand=="expanded" and not after.job)
    opts.manage_manuals="0"
    settings(opts)
    fill(3)
    now=20002*86400-8*3600-1
    assert(not maintenance.step(init(),context)) -- 一天一次，普通重启也不能连买。
    now=now+1
    assert(issue("expand"))
    now=now+86400
    assert(not maintenance.step(init(),context)) -- 交接中断，即使次日也不重购。
    assert(os.remove(dir.."/agent-expand.receipt.lua"))
    caps["2"]=92
    fill(2)
    assert(not maintenance.step(init(),context))
    game.inventory,game.ui,os.time=original,nil,clock
    settings()
end
local checking=init()
game.dialog={dialog_open=true}
assert(not maintenance.step(checking,context) and not checking.pet.done)
context.agent_login,game.dialog.npc_id=true,9010000
assert(action(init(),"pet_login").operation.item_id==5000001)
context.agent_login,game.dialog.npc_id=nil,nil
game.dialog.dialog_open=false
local check=action(checking,"pet_check")
assert(check.operation.item_id==5000001 and check.operation.slot==1)
do
    local disabled=init()
    action(disabled,"pet_check")
    settings({manage_pet="0"})
    assert(not maintenance.step(init(),context))
    assert(maintenance.release(disabled,context,{}).status=="management_disabled")
    local pending=reply(check,{ok=true,status="stored"})
    assert(maintenance.step(pending,context).status=="management_disabled" and not pending.handoff)
    settings({manage_cash="0",manage_pet_buy="0"})
    assert(action(reply(check,{ok=true,status="stored"}),"pet_summon"))
    settings()
end
do
    -- 关闭移动避险不应禁止之后在安全城内召唤；关闭宠物托管则不得再切换。
    local row={item_id=5000001,slot=1,instance="4",active=false}
    game.character.pet_care={character_id=42,inventory_complete=true,pets={row},active_count=0}
    context.scene.terrain.monster_spawns={{x=10,y=20}}
    local w=init()
    assert(not maintenance.step(w,context) and w.pet_window.request)
    local follow={kind="follow",target="Leader",character_id=42}
    w.job.previous=follow
    settings({manage_refuge="0"})
    assert(maintenance.step(w,context).status=="deferred" and not w.handoff)
    assert(not maintenance.follow_pet(w,context,follow))
    context.scene.terrain.monster_spawns={}
    local start=assert(maintenance.follow_pet(w,context,follow))
    assert(start.window.operation.kind=="pet_summon")
    w.job,w.pet_window=start.job,start.window
    w.job.previous=follow
    settings({manage_pet="0"})
    assert(maintenance.step(w,context).status=="management_disabled" and not w.handoff)
    settings()
    assert(not maintenance.follow_pet(w,context,follow))
    game.character.pet_care=nil
end
local already=reply(check,{ok=true,status="active"})
assert(maintenance.step(already,context).status=="active" and not already.handoff)
local stored=reply(check,{ok=true,status="stored"})
local summon=action(stored,"pet_summon")
local verified=reply(summon,{ok=true,status="active"})
assert(maintenance.step(verified,context).status=="active" and verified.pet.done)
local uncertain=reply(summon,{ok=true,status="stored"})
assert(maintenance.step(uncertain,context).status=="summon_unconfirmed" and not uncertain.handoff)
do
    -- 真机：组队首购已交付，召唤成功，第一件未双击便因窗口被拒绝。
    local facts={character_id=42,inventory_complete=true,generation=3,active_count=1,equipment={},
        hp_item=0,mp_item=0,pets={{item_id=5000001,slot=1,instance="4",active=true,fullness=92}}}
    game.character.pet_care=facts
    game.ui={status="ok",windows={{vtables={"0xb3c82c","0xb3c7e0","0xb3c7dc"}}}}
    local ids={1812000,1812001,1812002,1812003,1812004,1812005,1812006,1812007,1802006}
    local items=game.inventory.items
    for i,id in ipairs(ids) do items[#items+1]={inventory_type=1,slot=i,item_id=id,quantity=1} end
    local initial=action(init(),"pet_wear_set")
    local w=reply(initial,{ok=false,status="rejected",reason="pet_wear_rejected",cause="window_changed"})
    assert(maintenance.step(w,context).status=="pet_wear_rejected" and w.pet.done)
    local function tick(t,busy)
        context.tick.time=t
        return maintenance.step(w,context,nil,busy,true)
    end
    assert(not tick(12.9) and not tick(13,true))
    game.ui.windows[2]={vtables={"0xb389e8"}}
    assert(not tick(13))
    game.ui.windows[2]=nil
    game.scene.monsters_complete=false
    assert(not tick(23) and not w.job)
    game.scene.monsters_complete=true
    context.scene.terrain.monster_spawns={{x=20,y=20}}
    assert(not tick(33) and not w.pet_window and not w.child)
    context.scene.terrain.monster_spawns={}
    local last=table.remove(items)
    assert(not tick(43) and not w.job)
    items[#items+1]=last
    local resume=assert(tick(53))
    assert(resume.kind=="start_wear" and resume.job.startup.resume_only and not resume.job.startup.manifest)
    assert(resume.window.operation.manifest==initial.operation.manifest and not w.handoff)
    w.job,w.pet_window=resume.job,resume.window
    local retry=action(w,"pet_wear_set")
    local previous={kind="hunt",request_id="before-wear",character_id=42,map_id=100,hp_floor=0.3}
    retry.resume.previous=previous
    local rejected=reply(retry,{ok=false,status="rejected",reason="pet_wear_rejected",cause="inventory_focus_changed"})
    local deferred=maintenance.step(rejected,context)
    assert(deferred.ok and deferred.previous.request_id==previous.request_id and not maintenance.step(rejected,context))
    w=rejected
    local followup=assert(tick(63))
    assert(followup.kind=="start_wear")
    w.job,w.pet_window=followup.job,followup.window
    retry=action(w,"pet_wear_set")
    retry.resume.previous=previous
    for _,reason in ipairs({"equip_unconfirmed","wear_interrupted","cancelled","purchase_unconfirmed"}) do
        local failed=init()
        failed.pet.done,failed.pet.reason=true,reason
        context.tick.time=context.tick.time+15
        assert(not maintenance.step(failed,context) and not failed.job,reason)
        context.tick.time=context.tick.time+15
        assert(not maintenance.step(failed,context) and not failed.job,reason)
    end
    local slots={23,22,24,25,26,27,28,46,14}
    for i,id in ipairs(ids) do facts.equipment[tostring(slots[i])]=id; table.remove(items,6) end
    local equipped=reply(retry,{ok=true,status="equipped",character_id=42,pet_id=5000001,instance=4,
        completed=9,manifest=retry.operation.manifest})
    local done=maintenance.step(equipped,context)
    assert(done.ok and done.status=="ready" and done.previous.request_id==previous.request_id,done.status)
    local hp=assert(maintenance.step(equipped,context))
    assert(hp.kind=="start_care" and hp.request.kind=="pet_hp" and hp.request.item_id==2000001)
    equipped.job={kind="potion",auto=true,request=hp.request}
    local red=action(equipped,"pet_hp")
    facts.hp_item=2000001
    local red_done=reply(red,{ok=true,status="bound",column="hp",instance=4})
    assert(maintenance.step(red_done,context).status=="bound")
    local mp=assert(maintenance.step(red_done,context))
    assert(mp.kind=="start_care" and mp.request.kind=="pet_mp" and mp.request.item_id==2000003)
    game.character.pet_care,game.ui,context.tick.time=nil,nil,3
end
local calls, clears, item, events = 0, 0, {}, {}
local player = {
    status=function() return {slots={item=item}} end,
    use_item=function(...)
        assert(select("#",...)==1)
        local id=...
        if id then
            assert(id==2120000 and not item.input_action)
            calls=calls+1
            item={session_id=context.tick.script_id,input_action="use_item",input_item_id=id}
        else
            assert(item.session_id==context.tick.script_id and item.input_item_id==2120000)
            clears=clears+1
            item={}
        end
        return true
    end,
}
game.player=player
local io_module=require("lib.io")
local event=io_module.event
io_module.event=function(ctx,name,data)
    if name=="agent/feed" then events[#events+1]=data; return true end
    return event(ctx,name,data)
end
do
    local care=init()
    care.pet.done,care.pet.reason=true,"active"
    local row={item_id=5000001,slot=1,instance="4",active=true,fullness=70}
    game.character.pet_care={character_id=42,inventory_complete=true,generation=3,active_count=1,
        login_hp_item=2000001,login_mp_item=0,login_equipment={["24"]=1812002,["25"]=1812003},pets={row}}
    assert(not maintenance.step(care,context) and care.report.fullness==70 and calls==0)
    context.tick.time,row.fullness=13,69
    assert(not maintenance.step(care,context) and calls==1 and not care.job and not care.handoff)
    item.feedback_session_id,item.dispatched,item.effect="other",true,"rejected"
    context.tick.time=13.1
    assert(not maintenance.step(care,context) and calls==1 and clears==0)
    item.feedback_session_id,item.dispatched,item.effect=context.tick.script_id,false,"unknown"
    assert(not maintenance.step(care,context) and calls==1 and clears==0)
    item.dispatched=true
    game.inventory.items[5].quantity=199
    settings({manage_pet="0"})
    assert(not maintenance.step(care,context) and clears==1 and #events==0)
    row.fullness=99
    assert(not maintenance.step(care,context) and calls==1 and care.medicine.checks.feed=="confirmed")
    settings()
    local data=assert(events[1])
    assert(data.status=="fed" and data.slot==4 and data.before==200 and data.after==199)
    assert(data.slot_before==200 and data.slot_after==199 and data.fullness_before==69 and data.fullness_after==99)
    local fed=care
    context.tick.time=14
    assert(not maintenance.step(fed,context))
    context.tick.time=24
    local facts=game.character.pet_care
    facts.hp_item,facts.mp_item=0,2000003
    assert(not maintenance.step(fed,context), "登录装备不能替代当前装备")
    facts.equipment={["24"]=1812002,["25"]=1812003}
    facts.mp_item=nil
    context.tick.time=34
    assert(not maintenance.step(fed,context), "另一栏不可读时不配置")
    context.tick.time,facts.mp_item=44,2000003
    game.scene.monsters_complete=false -- 药栏不弹窗，不要求避险。
    local hp=assert(maintenance.step(fed,context))
    assert(hp.kind=="start_care" and hp.request.kind=="pet_hp" and hp.request.previous==0 and hp.request.slot==2)
    assert(fed.report.current_hp_item==0 and fed.report.current_mp_item==2000003)
    assert(fed.report.login_hp_item==2000001 and fed.report.login_mp_item==0)
    fed.job={kind="potion",auto=true,request=hp.request}
    local binding=action(fed,"pet_hp")
    settings({manage_potions="0"})
    local disabled=init()
    disabled.pet.done=true
    assert(not maintenance.step(disabled,context) and not disabled.care_request)
    settings()
    local stale=reply(binding,{ok=true,status="bound",instance=4,column="hp"})
    assert(maintenance.step(stale,context).status=="potion_unconfirmed")
    facts.hp_item,facts.login_hp_item=2000001,0
    local bound=reply(binding,{ok=true,status="bound",instance=4,column="hp"})
    assert(maintenance.step(bound,context).status=="bound")
    assert(not maintenance.step(bound,context))
    assert(bound.report.medicine.hp=="correct" and bound.report.medicine.mp=="correct")
    context.tick.time,facts.mp_item=54,0
    local mp=assert(maintenance.step(bound,context))
    assert(mp.request.kind=="pet_mp" and mp.request.slot==3 and mp.request.previous==0)
    bound.job={kind="potion",auto=true,request=mp.request}
    local blue=action(bound,"pet_mp")
    facts.mp_item=2000003
    local corrected=reply(blue,{ok=true,status="bound",instance=4,column="mp"})
    assert(maintenance.step(corrected,context).status=="bound")
    game.inventory.items[6]={inventory_type=2,slot=5,item_id=2000016,quantity=1}
    game.inventory.items[7]={inventory_type=2,slot=6,item_id=2000018,quantity=1}
    local function change(w, column, id, slot)
        local request=assert(maintenance.step(w,context)).request
        assert(request.kind=="pet_"..column and request.item_id==id and request.slot==slot)
        w.job={kind="potion",auto=true,request=request}
        local handoff=action(w,request.kind)
        facts[column.."_item"]=id
        local next_worker=reply(handoff,{ok=true,status="bound",instance=4,column=column})
        assert(maintenance.step(next_worker,context).status=="bound")
        return next_worker
    end
    corrected=change(corrected,"hp",2000016,5)
    corrected=change(corrected,"mp",2000018,6)
    game.inventory.items[6],game.inventory.items[7]=nil,nil
    corrected=change(corrected,"hp",2000001,2)
    change(corrected,"mp",2000003,3)
    game.scene.monsters_complete=true
    game.inventory.items[5].quantity,context.tick.time=200,3
    game.character.pet_care=nil
end
context.agent_maintenance=nil
do
    -- 柜台在无法直接跳上的高台，只有场景中的同图门可达。选店后的站位也必须能由移动执行体到达。
    local c, npc, scene = game.character, game.scene.npcs[1], context.scene.terrain
    local x, y, movement, npc_x, npc_y = c.x, c.y, c.movement, npc.x, npc.y
    c.x, c.y, c.movement = 50, 100, {max_speed=125, max_jump_height=75}
    npc.x, npc.y = 150, -300
    local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
    nav.walls, nav.ropes, nav.platforms = {}, {}, {}
    for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
    for i, height in ipairs({100, -300}) do
        nav.platforms[i] = {index=i, left=0, right=300, open_left=false, open_right=false,
            segments={0,300,height,height}}
    end
    scene.navigation = nav
    scene.portals = {
        {index=1,name="below",type=1,x=50,y=100,target_map_id=100,target_name="above"},
        {index=2,name="above",type=0,x=150,y=-300},
    }
    local approaching = init()
    assert(maintenance.start(approaching,"supply","shop",100))
    approaching.job.npc = 11
    local next_step = assert(maintenance.step(approaching,context))
    assert(next_step.kind == "move" and next_step.request.target_kind == "point"
        and next_step.request.y == npc.y and math.abs(next_step.request.x - npc.x) <= 100 and not approaching.handoff)
    scene.navigation, scene.portals = nil, nil
    c.x, c.y, c.movement, npc.x, npc.y = x, y, movement, npc_x, npc_y
end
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
local live = {status="ok",open=true,npc_id=11,busy=false,unavailable={},buy_tab_index=0,
    window_ref="0x500:0xaa:0x0",window={instance_ref="0x500:0xaa:0x0"},
    buy_items={{index=0,item_id=2000001,unit_price=50,raw_price=50,bundle_quantity=1}}}
local function buy(w,slot,count,price)
    local original,tx = game.player,nil
    local row = game.inventory.items[slot]
    game.player = {
        shop_trade=function(op)
            assert(not tx and op.kind=="shop_buy" and op.item_id==row.item_id and op.count==count and op.unit_price==price)
            tx={input_action="shop_trade",input_item_id=op.item_id,feedback_session_id=context.tick.script_id,
                dispatched=true,shop_quote=price}
            return true
        end,
        status=function() return {slots={transaction=tx}} end,
        stop=function(scope) assert(scope=="owned"); tx=nil end,
    }
    assert(not maintenance.step(w,context) and tx and not w.handoff)
    row.quantity,game.character.mesos = row.quantity+count,game.character.mesos-price*count
    assert(not maintenance.step(w,context) and not tx and not w.trade_fence)
    game.player = original
end
local missing=reply(opened,{ok=true,shop=live})
missing.catalog=nil
assert(maintenance.step(missing,context).status=="supply_catalog_unavailable" and not missing.job)
worker=reply(opened,{ok=true,shop=live})
buy(worker,2,2,50)
settings({manage_restock="0"}) -- 已成交仍需对账和关店，不能补下另一单。
local close=action(worker,"shop_close")
settings({manage_return_trip="0"})
local staying=reply(close,{ok=true})
staying.job.origin=120
assert(maintenance.step(staying,context).status=="management_disabled" and not staying.query)
settings()
worker=reply(close,{ok=true})
local done=assert(maintenance.step(worker,context))
assert(done.status=="complete" and done.ok and not worker.job)
do
    -- 本人仍在 120 时先反查 100→120。去程只要 500，不能把这同一笔钱也算进回程。
    local wallet=game.character.mesos
    local function fare(w, goal, price)
        local query=assert(w.query)
        local result=assert(io.open(query.path..".result","wb"))
        assert(result:write(query.header,("\nG\t%d\nT\t%d\t%d\ttown\nend\n"):format(goal,goal,price)))
        assert(result:close())
    end
    local function visit(mesos, quantity)
        game.world.map_id,game.character.mesos,game.inventory.items[2].quantity=120,mesos,quantity
        local w=init()
        assert(maintenance.start(w,"supply",nil,nil,120))
        w.job.previous={kind="follow",target="Leader",character_id=42}
        assert(not maintenance.step(w,context))
        fare(w,100,500) -- 比较各店
        assert(not maintenance.step(w,context))
        fare(w,100,500) -- 规划去程
        assert(not maintenance.step(w,context) and w.query.quote_from==100)
        fare(w,120,800)
        return w
    end
    local short=visit(1299,398)
    assert(not maintenance.step(short,context) and not short.handoff and not short.job.target)
    assert(short.cycle.skipped["100:11"]=="no_return_route")
    maintenance.cancel(short,context)
    -- 当前图可直返，但不足以再跑第二家店。不能在跳店时丢掉原城镇的返程选项。
    game.world.map_id,game.character.mesos,game.inventory.items[2].quantity=110,900,1
    local second=init()
    assert(maintenance.start(second,"supply",nil,nil,120))
    second.job.direct_town,second.job.return_fare=true,800
    assert(not maintenance.step(second,context))
    fare(second,100,500)
    assert(not maintenance.step(second,context))
    fare(second,100,500)
    assert(not maintenance.step(second,context) and second.query.quote_from==100)
    fare(second,120,800)
    assert(not maintenance.step(second,context) and not second.job.target)
    assert(not maintenance.step(second,context))
    fare(second,100,500)
    assert(not maintenance.step(second,context) and second.job.returning)
    assert(not maintenance.step(second,context))
    fare(second,120,800)
    assert(action(second,"teleport").operation.destination==120)
    maintenance.cancel(second,context)
    for _, quantity in ipairs({398, 1}) do
        local visit_shop=visit(1350,quantity)
        local outbound=action(visit_shop,"teleport")
        assert(outbound.operation.destination==100 and outbound.resume.return_fare==800)
        game.world.map_id,game.character.mesos=100,850
        local at_shop=reply(outbound,{ok=true,status="arrived"})
        assert(not maintenance.step(at_shop,context) and not at_shop.query.quote_from)
        fare(at_shop,120,800)
        local opened_shop=action(at_shop,"shop_open")
        assert(opened_shop.resume.return_fare==800)
        local shopping=reply(opened_shop,{ok=true,shop=live})
        buy(shopping,2,1,50)
        local closed=action(shopping,"shop_close")
        assert(closed.resume.out_of_budget and game.character.mesos==800)
        local returning=reply(closed,{ok=true})
        assert(not maintenance.step(returning,context) and returning.job.returning)
        assert(not maintenance.step(returning,context))
        fare(returning,120,800)
        local home=action(returning,"teleport")
        assert(home.operation.destination==120)
        game.world.map_id,game.character.mesos=120,0
        local arrived=maintenance.step(reply(home,{ok=true,status="arrived"}),context)
        assert(arrived.previous.target=="Leader" and arrived.ok==(quantity==398))
        assert(arrived.status==(quantity==398 and "partial_safe" or "partial_unsafe"))
    end
    game.world.map_id,game.character.mesos,game.inventory.items[2].quantity=100,wallet,400
end
game.inventory.items[5].quantity=9
context.tick.time=20
game.dialog={dialog_open=true}
assert(not maintenance.step(worker,context), "不在教程对话中开始移动")
game.dialog.dialog_open=false
settings({manage_restock="0"})
assert(not maintenance.step(worker,context,nil,false,true) and worker.report.short and not worker.query,
    "即使上一拍缓存了短缺，仅狩猎也不能中断任务补货")
settings()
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
    return test,maintenance.step(test,context)
end
local scroll_calls=0
game.player={status=function() return {busy=false,held={},slots={}} end,
    return_scroll=function(id) assert(id==2030000); scroll_calls=scroll_calls+1; return true end}
assert(prepare_scroll(10).handoff.operation.kind=="teleport")
do
    local paid=prepare_scroll(10)
    settings({manage_paid_travel="0"})
    assert(maintenance.release(paid,context,{}).status=="management_disabled")
    local denied,result=prepare_scroll(10)
    assert(not denied.handoff and not denied.job and result.status=="no_route")
    local draft=prepare_scroll(11)
    settings({manage_scroll="0"})
    assert(maintenance.step(draft,context).status=="management_disabled" and scroll_calls==0)
    assert(prepare_scroll(11).handoff.operation.kind=="teleport")
    settings()
end
local scroll=prepare_scroll(11)
assert(scroll.scroll and not maintenance.step(scroll,context) and scroll_calls==1)
settings({manage_scroll="0"})
game.world.map_id,game.world.scene_generation=100000000,8
assert(not maintenance.step(scroll,context) and scroll.job)
game.inventory.items[1].quantity=10
assert(not maintenance.step(scroll,context))
assert(maintenance.step(scroll,context).status=="arrived" and scroll_calls==1)
settings()
local timeout=prepare_scroll(12)
assert(not maintenance.step(timeout,context))
local tx, stops = {session_id=context.tick.script_id, input_action="return_scroll"}, 0
local original_status = game.player.status
game.player.status=function() return {busy=true,held={},slots={transaction=tx}} end
game.player.stop=function(scope) assert(scope=="owned"); stops=stops+1 end
context.tick.time=context.tick.time+9
assert(maintenance.step(timeout,context).status=="scroll_unconfirmed" and scroll_calls==2)
assert(stops==1 and timeout.scroll_used and not timeout.scroll)
game.player.status=original_status
do
    local calls = scroll_calls
    game.scene.players_complete, game.scene.players = true, {}
    local function follow_scroll()
        local worker = prepare_scroll(11)
        worker.job.kind, worker.job.previous = "follow_travel", {kind="follow", target="Alice"}
        return worker
    end
    local draft=follow_scroll()
    game.character.on_ground=false
    assert(not maintenance.step(draft,context) and not draft.scroll.sent)
    game.character.on_ground, game.scene.players = true, {{name="Alice"}}
    assert(maintenance.step(draft,context).status=="relocate" and scroll_calls==calls)
    game.scene.players={}
    for _, owner in ipairs({context.tick.script_id, "other"}) do
        local worker=follow_scroll()
        assert(not maintenance.step(worker,context) and worker.scroll.sent)
        tx.session_id=owner
        game.player.status=function() return {slots={transaction=tx}} end
        maintenance.cancel(worker,context)
        assert(worker.scroll_used and not worker.scroll and not worker.job and stops==2)
        game.player.status=original_status
    end
    local worker=follow_scroll()
    assert(not maintenance.step(worker,context) and worker.scroll.sent)
    game.scene.players, game.world.map_id, game.world.scene_generation = {{name="Alice"}}, 100000000, 8
    assert(not maintenance.step(worker,context) and worker.scroll.sent, "扣卷未确认时不可先追人")
    game.inventory.items[1].quantity=10
    local result=maintenance.step(worker,context)
    assert(result.status=="arrived" and result.previous.target=="Alice" and scroll_calls==calls+3)
    game.scene.players_complete, game.scene.players = nil, nil
    game.world.map_id, game.world.scene_generation, scroll_calls = 100030000, 7, calls
end
do
    -- 有刷点优先走普通直达门，没有门时用已实测的卷；无怪、库存不足或资料不全均不消费。
    local cash=table.remove(game.inventory.items,4)
    game.character.pet_care={character_id=42,generation=5,active_count=0,inventory_complete=true,pets={},equipment={}}
    context.agent_maintenance=true
    context.scene.map_id,context.scene.scene_generation=100030000,7
    local data=context.scene.terrain
    data.return_map=100000000
    data.portals={{name="town",type=2,x=30,y=20,target_map_id=100000000}}
    game.inventory.items[1].quantity=11
    game.scene.monsters={{active=false},{active=true,hp_percent=0},{hp=0}}
    for _,key in ipairs({"manage_pet_buy","manage_cash"}) do
        settings({[key]="0"})
        local disabled=init()
        assert(not maintenance.step(disabled,context) and not disabled.pet_window and not disabled.job)
    end
    settings({manage_rewards="0"})
    local purchase=init()
    local quote=action(purchase,"pet_set")
    local prices=quote.operation.manifest:gsub(":0;",":500;")
    local denied=reply(quote,{ok=true,status="insufficient_credit",character_id=42,credit=0,manifest=prices})
    game.character.pet_care.generation=6
    assert(maintenance.step(denied,context).status=="management_disabled" and not denied.handoff)
    settings()
    assert(action(init(),"pet_set").map_id==100030000 and scroll_calls==2, "无活怪无刷点原地开窗")
    data.monster_spawns={{x=10,y=20}}
    settings({manage_refuge="0"})
    assert(maintenance.step(init(),context).status=="management_disabled" and scroll_calls==2)
    settings()
    local portal=init()
    assert(maintenance.step(portal,context).kind=="move" and not portal.pet_window.scroll)
    assert(portal.child.portal=="town" and not portal.handoff and scroll_calls==2)
    data.portals=nil
    settings({manage_scroll="0"})
    local no_scroll=init()
    assert(not maintenance.step(no_scroll,context) and not no_scroll.pet_window.scroll and no_scroll.pet_window.request)
    settings()
    game.scene.monsters_complete=false
    local unknown=init()
    assert(not maintenance.step(unknown,context) and not unknown.pet_window.scroll and not unknown.handoff)
    game.scene.monsters_complete=true
    game.scene.monsters={}
    game.inventory.items[1].quantity=10
    local reserve=init()
    assert(not maintenance.step(reserve,context) and reserve.pet_window.request and not reserve.pet_window.scroll)
    game.inventory.items[1].quantity=11
    local changed=init()
    assert(not maintenance.step(changed,context) and changed.pet_window.scroll)
    data.monster_spawns={}
    assert(not maintenance.step(changed,context) and not changed.pet_window.scroll and scroll_calls==2)
    assert(action(changed,"pet_set").map_id==100030000)
    game.scene.monsters={{active=true,x=10,y=20}}
    local state=init()
    assert(not maintenance.step(state,context))
    local op=state.pet_window.operation
    assert(state.pet_window.scroll and not state.pet_window.request and op.kind=="pet_set")
    assert(not maintenance.step(state,context) and scroll_calls==3 and not state.handoff)
    game.world.map_id,game.world.scene_generation=100000000,8
    context.scene.map_id,context.scene.scene_generation=100000000,8
    game.scene.monsters={}
    data.return_map=nil
    assert(not maintenance.step(state,context) and not state.handoff)
    game.inventory.items[1].quantity=10
    local next_action=action(state,"pet_set")
    assert(next_action.operation==op and next_action.resume.scroll_used and next_action.map_id==100000000)
    table.insert(game.inventory.items,4,cash)
    game.character.pet_care,context.agent_maintenance,context.shared=nil,nil,nil
end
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
live.buy_items[#live.buy_items+1]={index=1,item_id=2030000,unit_price=400,raw_price=400,bundle_quantity=1}
worker=reply(opened,{ok=true,shop=live})
local charge=action(worker,"shop_recharge")
assert(charge.operation.slot==5 and charge.operation.quantity==0 and charge.operation.cost==157)
assert(charge.resume.tx.groups_before=="5:2070000:0;" and not charge.resume.tx.slots_before)
do
    -- 消费页被明确拒绝时不把窗口问题当成缺货；同店仍可买缺少的卷轴。
    for i=7,13 do game.inventory.items[i]={inventory_type=2,slot=i-1,item_id=2070000,quantity=500} end
    local refused=reply(charge,{ok=false,status="rejected",reason="shop_recharge_rejected",cause="tab_unknown",shop=live})
    buy(refused,1,1,400)
    assert(refused.cycle.recharge_blocked=="tab_unknown")
    local other={map_id=200,npc_id=22,cost=1,reachable=true,recharge=true,items={}}
    local p=supply.plan(game,catalog,false)
    assert(not require("lib.supply.trade").choose(refused.cycle,p,{other}), "不得为了同一笔被拒的充值跨图换店")
    for i=7,13 do game.inventory.items[i]=nil end
end
game.character.mesos,game.inventory.items[6].quantity,game.inventory.items[1].quantity=49843,500,19
worker=reply(charge,{ok=true,shop=live})
buy(worker,1,1,400)
local group=action(worker,"shop_buy_group")
assert(group.resume.new_groups==7 and group.operation.capacity==500 and group.operation.slot==nil)
game.inventory.items[7]={inventory_type=2,slot=6,item_id=2070000,quantity=500}
game.character.mesos=48943
worker=reply(group,{ok=true,shop=live})
assert(action(worker,"shop_buy_group").resume.new_groups==6)
game.shop=nil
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
assert(not maintenance.step(completed,context) and completed.query)
local back=assert(io.open(completed.query.path..".result","wb"))
assert(back:write(completed.query.header,"\nG\t120\nT\t120\t800\ttown\nend\n")); assert(back:close())
local next_step=action(completed,"shop_open")
assert(next_step.resume.return_fare==800 and next_step.resume.direct_town)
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
game.player=player
game.character.pet_care={character_id=42,inventory_complete=true,generation=4,active_count=1,
    pets={{item_id=5000001,slot=1,instance="4",active=true,fullness=69}}}
assert(not maintenance.step(offline,context) and calls==2 and offline.report.hp_item==2000001)
assert(not maintenance.start(offline,"supply","unavailable") and not maintenance.step(offline,context))
maintenance.cancel_feed(offline,context)
assert(clears==2 and events[2].status=="unconfirmed")
local care=game.character.pet_care
local pet,food=care.pets[1],game.inventory.items[5]
local function run()
    local state=init()
    state.catalog,state.pet.done=offline.catalog,true
    assert(not maintenance.step(state,context))
    return state
end
local function poll(state,seconds)
    context.tick.time=context.tick.time+seconds
    assert(not maintenance.step(state,context) and not state.handoff)
end
local function dispatch()
    item.feedback_session_id,item.dispatched=context.tick.script_id,true
end
poll(offline,10)
item={protection_releasing=true}
run()
item={session_id="other",input_action="use_item",input_item_id=2000001}
run()
item={}
care.inventory_complete=false
run()
care.inventory_complete=true
care.active_count=2
care.pets[2]={item_id=5000002,slot=2,instance="5",active=true,fullness=69}
run() -- 缺少匹配的现金栏槽位
game.inventory.items[8]={inventory_type=5,slot=2,item_id=5000002}
run() -- 最低值并列
assert(calls==2 and clears==2)
care.pets[2].fullness=71
food.quantity=1
local multi=run()
dispatch()
pet.fullness=98
poll(multi,0.1)
assert(calls==3 and #events==2 and clears==3)
table.remove(game.inventory.items,5)
poll(multi,0.1)
assert(events[3].status=="fed" and events[3].fullness_after==98 and events[3].slot_after==0)
table.insert(game.inventory.items,5,food)
care.pets[2],game.inventory.items[8],care.active_count=nil,nil,1
food.quantity,pet.fullness=4,29
local rejected=run()
item.feedback_session_id,item.dispatched,item.reason=context.tick.script_id,false,"item_use_blocked"
poll(rejected,0.1)
assert(clears==4 and events[4].status=="not_dispatched")
poll(rejected,10)
assert(calls==5)
item.session_id="other"
poll(rejected,0.1)
poll(rejected,10)
assert(calls==5 and clears==4 and events[5].status=="unconfirmed")
item={}
-- SetActionIntent 在准入阶段拒绝后不持有物品槽，只有反馈会话和原因。
local denied=run()
item={feedback_session_id=context.tick.script_id,dispatched=false,reason="item_use_blocked"}
poll(denied,0.1)
assert(events[6].status=="not_dispatched" and events[6].reason=="item_use_blocked" and clears==4)
poll(denied,10)
assert(calls==7 and denied.feeding)
maintenance.cancel_feed(denied,context)
item={}
game.inventory.items[8]={inventory_type=2,slot=8,item_id=2120000,quantity=10}
for _,change in ipairs({"wrong_slot","wrong_total","partial","scene","pet","inventory","character"}) do
    local before,logged=calls,#events
    local state=run()
    assert(calls==before+1,change)
    dispatch()
    local other_food=game.inventory.items[8]
    food.quantity,pet.fullness=3,59
    if change=="wrong_slot" then food.quantity,other_food.quantity=4,9 end
    if change=="wrong_total" then other_food.quantity=9 end
    if change=="partial" then pet.fullness=29 end
    if change=="scene" then game.world.scene_generation=game.world.scene_generation+1 end
    if change=="pet" then pet.instance="6" end
    if change=="inventory" then game.inventory.checksums_valid=false end
    if change=="character" then game.character.id=43 end
    poll(state,0.1)
    poll(state,4)
    assert(#events==logged+1 and events[#events].status=="unconfirmed" and state.report.supply~="cancelled",change)
    food.quantity,other_food.quantity,pet.fullness,pet.instance,game.character.id=4,10,29,"4",42
    game.inventory.checksums_valid=true
    poll(state,10)
    assert(calls==before+1,change)
end
print("maintenance: confirmed shop handoff, stock checks and cancellation passed")
