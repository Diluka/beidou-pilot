-- 主控在同店清包，交接定向购装，换下的装备只按单件证明出售。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local maintenance = require("lib.agent.maintenance")
local protocol = require("lib.agent.protocol")
local outfit = require("lib.agent.outfit")
local supply = require("lib.supply.plan")
local commerce = require("lib.supply.commerce")
local config = require("lib.config")
local observe = require("lib.world").observe
local root = "tmp/bot-test-build/commerce"
assert(os.execute("mkdir -p tmp/bot-test-build/commerce"))
local function reset()
    os.remove(root .. "/config.conf")
    os.remove(root .. "/equipment.receipt.lua")
    os.remove(root .. "/equipment-proofs.log")
    os.remove(root .. "/agent-trade.receipt.lua")
end
local function configure(values)
    local f = assert(io.open(root .. "/config.conf", "wb"))
    assert(f:write(values))
    assert(f:close())
    config.refresh(root)
end
reset()
local function hat(id, slot, pointer, defense)
    local fp = ("%032x"):format(id)
    return {inventory_type=1.0, slot=slot, item_id=id, quantity=1, info={known=true}, equipment={
        facts_complete=true, ordinary=true, body_slots={-1}, destination_slot=-1,
        instance_fingerprint=fp, object_ref=("eq1|client|run|42|7|1|%d|%s|%s"):format(slot, fp, pointer),
        requirements_known=true, requirements={job=0, level=5, strength=0, dexterity=0, intelligence=0, luck=0, pop=0},
        expiration="150842304000000000", remaining_upgrade_slots=7, upgrade_count=0,
        strength=0,dexterity=0,intelligence=0,luck=0,max_hp=0,max_mp=0,weapon_attack=0,magic_attack=0,
        weapon_defense=defense,magic_defense=0,accuracy=0,avoidability=0,hands=0,speed=0,jump=0,
    }}
end
local items = {
    {inventory_type=2,slot=1,item_id=2000000,quantity=400},
    {inventory_type=2,slot=2,item_id=2000003,quantity=400},
    {inventory_type=2,slot=3,item_id=2030000,quantity=20},
    {inventory_type=4.0,slot=1.0,item_id=4000003,quantity=1}, -- 明确保留
    {inventory_type=4.0,slot=2.0,item_id=4000000,quantity=3},
    hat(1002008,1,"aa",5),
}
local held, submitted = {}, {}
local game = {
    world={instance_id="client",map_id=100,scene_generation=7,ready=true},
    character={status="ok",id=42,job=100,level=15,x=0,y=0,hp=100,max_hp=100,max_mp=50,
        str=50,dex=5,int=4,luk=4,action_idle=true,on_ground=true,mesos_checksum_valid=true,mesos=999},
    inventory={status="ok",checksums_valid=true,unavailable={},capacities={["1"]=24,["2"]=24,["4"]=3},items=items,equipped={}},
    scene={monsters_complete=true,monsters={},npcs={{template_id=11,object_id=55,x=10,y=0}}},
    player={status=function() return {slots={transaction={}}} end,stop=function(scope) assert(scope=="owned") end,
        equip=function(ref,dest) assert(dest==-1); submitted[#submitted+1]=ref; return true end},
}
local ctx = {game=game,agent_maintenance=true,state={bot_root=root},tick={time=4,script_id=("a"):rep(32)},
    scene={terrain={status="available",monster_spawns={}}},
    shared={publish=function(key,v) held[key]=v; return true end, read=function(key) return {value=held[key]} end}}
local shop = {map_id=100,npc_id=11,items={},accepts={[1]=true,[2]=true,[4]=true},equipment={1002033}}
local policy = {item_ids={},max_count=3,max_proceeds=10,equipment_max_cost=500,equipment_mesos_reserve=500,reserved={},
    items={[4000003]={info={known=true}},[4000000]={info={known=true}},[1002008]=hat(1002008,1,"aa",5),
        [1002033]=hat(1002033,2,"bb",8)}}
local catalog = supply.compile({shops={shop},commerce=policy,food_id=2120000,items={
    {item_id=2030000,stack_max=100},{item_id=2000000,stack_max=100,recovery={hp=50}},
    {item_id=2000003,stack_max=100,recovery={mp=50}},
}})
local function create(resume)
    ctx.agent_resume=resume
    local worker=maintenance.new(ctx)
    worker.pet.done,worker.pet.reason,worker.catalog=true,"active",catalog
    ctx.agent_resume=nil
    return worker
end
local worker=create()
-- 实际盘点决定主力药与安全量。同号按最大一堆保留，顺序不影响保留的槽号。
do
    local original = game.inventory
    local bag = {items[1],items[2],items[3]}
    game.inventory = {status="ok",checksums_valid=true,unavailable={},items=bag,equipped={},
        capacities={["1"]=24,["2"]=36,["3"]=5,["4"]=24}}
    local stock = {items={},item_ids={},reserved={},max_count=2000,max_proceeds=100000,equipment_max_cost=0}
    local test = create()
    test.catalog = supply.compile({shops={{map_id=100,npc_id=11,items={2000000,2000003},accepts={[2]=true,[3]=true,[4]=true}}},
        commerce=stock,items={catalog.by_id[2000000],catalog.by_id[2000003],catalog.by_id[2030000],
            {item_id=2020012,stack_max=100,recovery={hp=4000}}, {item_id=2000005,stack_max=100,recovery={hpR=100,mpR=100}}}})
    local function add(id,slot,n,spec,info)
        bag[#bag+1]={inventory_type=id//1000000,slot=slot,item_id=id,quantity=n}
        stock.items[id]={info=info or {known=true,plain=true},spec=spec}
    end
    local known = {known=true}
    stock.items[2000000]={info=known,spec={hp=50}}
    stock.items[2000003]={info=known,spec={mp=50}}
    add(2020012,4,2,{hp=4000},known)
    add(2000016,5,5,{hp=300},known)
    add(2000005,6,1,{hpR=100,mpR=100},known)
    add(2022182,7,1,{stat=true},known)
    add(2022182,8,20,{stat=true},known)
    add(2022273,9,1,{stat=true},known)
    add(2022179,10,1,{hpR=90,buff=true},known)
    add(2022282,11,1,{stat=true},{known=true,notSale=1})
    add(2040804,12,1)
    add(2040804,13,100)
    add(2044901,14,1)
    add(2049003,15,1)
    add(2049100,16,1)
    add(2340000,17,1)
    add(2101001,18,1)
    add(2030007,19,1)
    add(2070006,20,1)
    add(2044902,21,1,nil,known)
    add(2044907,22,1,nil,{known=true,plain=true,tradeBlock=1})
    add(2044906,23,1,nil,{known=true,plain=true,tradeBlock=1})
    add(3010019,2,1,nil,{known=true,plain=true,tradeBlock=1})
    add(3010019,1,1,nil,{known=true,plain=true,tradeBlock=1})
    add(4001007,1,1,nil,known)
    add(4001008,2,1,nil,known)
    add(4006000,3,1,nil,known)
    add(4006001,4,1,nil,known)
    add(4000123,5,1,nil,{known=true,pquest=1})
    add(4004004,6,1,nil,known)
    local function sales(p)
        commerce.plan(test,game,p)
        local slots={}
        for _,entry in ipairs(p.sales) do
            slots[#slots+1]=("%d:%d"):format(entry.category,entry.op.slot)
        end
        return table.concat(slots,",")
    end
    local p = supply.plan(game,test.catalog,false)
    assert(p.roles.hp.safe and p.roles.mp.safe)
    assert(sales(p)=="3:2,2:4,2:7,2:12,2:14,2:18,2:19,2:22,4:6",sales(p))
    assert(p.pressure=="3:2:3010019" and test.report.setup_free==3 and p.consume_cleanup)
    stock.item_ids={[2020012]=true,[2049100]=true,[4006001]=true}
    assert(sales(p)=="2:4" and not p.pressure)
    p.pet_hp=2020012
    assert(sales(p)=="")
    p.pet_hp,p.pet_medicine_unknown=nil,true
    assert(sales(p)=="")
    p.pet_medicine_unknown,p.roles.hp.safe=nil,false
    assert(sales(p)=="")
    stock.item_ids={[2040804]=true}
    bag[13].quantity=nil
    assert(sales(supply.plan(game,test.catalog,false))=="")
    -- 混合药有恢复数值，但自动自救不会吃。不能因此把唯一一组可用纯恢复药清掉。
    game.inventory.items={{inventory_type=2,slot=1,item_id=2022179,quantity=20},
        {inventory_type=2,slot=2,item_id=2020012,quantity=10}, {inventory_type=2,slot=3,item_id=2030000,quantity=20}}
    stock.item_ids={}
    test.catalog=supply.compile({shops={{map_id=100,npc_id=11,items={2022179},accepts={[2]=true}}},commerce=stock,
        items={{item_id=2022179,stack_max=100,recovery={hpR=90,mpR=90},mixed=true},
            {item_id=2020012,stack_max=100,recovery={hp=4000}}}})
    p=supply.plan(game,test.catalog,false)
    assert(not p.safe_to_resume and p.hp_item==2020012 and not p.mp_item and not p.items[2022179] and sales(p)=="")
    game.inventory=original
end
-- 只有紧张的栏位自己有候选才预警；其他栏即使有可卖物品也不能借此触发。
do
    local p={mesos=999,safe_to_resume=true}
    game.inventory.equipped[1]=hat(1002033,-1,"bb",8)
    policy.items[2044901]={info={known=true,plain=true}}
    items[7]={inventory_type=2,slot=4,item_id=2044901,quantity=1}
    local caps=game.inventory.capacities
    caps["4"]=24
    for _,case in ipairs({{"1",1,"1:1:1002008"},{"2",4,"2:4:2044901"},{"4",2,"4:2:4000000"}}) do
        local bag,used,key=table.unpack(case)
        caps[bag]=used+4
        commerce.plan(worker,game,p)
        assert(not p.pressure and #p.sales==3)
        caps[bag]=used+3
        commerce.plan(worker,game,p)
        assert(p.pressure==key)
        caps[bag]=24
    end
    caps["1"], caps["2"], caps["4"] = 4, 7, 5
    configure("manage_sell_items=0\nmanage_equip=0\n")
    commerce.plan(worker,game,p)
    assert(p.pressure=="1:1:1002008" and #p.sales==1 and p.sales[1].op.kind=="shop_sell_equipment")
    local old = p.sales[1].op
    configure("manage_sell_equipment=0\n")
    assert(not commerce.needs_shop(worker,p) and commerce.stage(worker,ctx,old)=="management_disabled")
    commerce.plan(worker,game,p)
    assert(p.pressure=="4:2:4000000,2:4:2044901" and #p.sales==2)
    configure("manage_sell_items=0\nmanage_sell_equipment=0\n")
    commerce.plan(worker,game,p)
    assert(not p.pressure and #p.sales==0 and not commerce.needs_shop(worker,p))
    configure("")
    caps["1"], caps["2"] = 24, 24
    caps["4"],items[5].quantity=5,200
    commerce.plan(worker,game,p)
    assert(not p.pressure and #p.sales==2, "超出显式额度的整槽不能触发；保护物品也不能触发")
    caps["4"],items[5].quantity=3,3
    game.inventory.equipped[1],items[7],policy.items[2044901]=nil,nil,nil
end

do
    local p = {mesos=999}
    local h = hat(1002121,2,"bb",14)
    h.equipment.requirements.job = 4
    items[7], policy.items[1002121] = h, hat(1002121,2,"bb",15)
    local template = policy.items[1002121]
    template.equipment.requirements.job = 4
    local function candidate()
        commerce.plan(worker,game,p)
        for _,entry in ipairs(p.sales) do
            if entry.op.item_id==1002121 then return entry.op end
        end
    end
    local op=assert(candidate())
    assert(op.kind=="shop_sell_incompatible" and op.subject_fingerprint==h.equipment.instance_fingerprint)
    configure("manage_sell_equipment=0\n")
    assert(not candidate() and commerce.stage(worker,ctx,op)=="management_disabled")
    configure("")
    template.info.cash=1
    assert(not candidate())
    template.info.cash=nil
    h.equipment.remaining_upgrade_slots=6
    assert(not candidate(),"失败的强化也可能没有成功次数")
    h.equipment.remaining_upgrade_slots=7
    template.equipment.requirements.job=8
    assert(not candidate(),"静态资料与实物职业不一致")
    items[7],policy.items[1002121]=nil,nil
end
local function dress()
    ctx.tick.time=ctx.tick.time+1
    return outfit.step(worker,ctx,observe(ctx),{},false)
end
-- 站在未核验野图时不暂停。安全区先放键，交易受理也不代表已经换装。
ctx.scene.terrain.monster_spawns={{x=1,y=2}}
assert(not dress() and not held[protocol.EQUIPMENT_TOPIC])
ctx.scene.terrain.monster_spawns={}
assert(dress() and held[protocol.EQUIPMENT_TOPIC] and #submitted==0)
configure("manage_equip=0\n")
assert(not dress() and not held[protocol.EQUIPMENT_TOPIC] and #submitted==0)
configure("")
assert(dress() and held[protocol.EQUIPMENT_TOPIC])
assert(not protocol.active_time(ctx))
assert(dress() and submitted[1]==items[6].equipment.object_ref)
configure("manage_equip=0\n")
game.inventory.equipped[1]=hat(1002008,-1,"aa",5)
items[6]=nil
assert(dress() and not held[protocol.EQUIPMENT_TOPIC] and #submitted==1 and worker.report.equipment=="confirmed")
configure("")
local function step() return maintenance.step(worker,ctx) end
local function request(kind)
    local action=assert(step())
    assert(action.kind=="yield" and worker.handoff.operation.kind==kind,worker.handoff and worker.handoff.operation.kind or action.status)
    local handoff=assert(maintenance.release(worker,ctx,{}))
    os.remove(root .. "/agent-operation.request")
    return handoff.operation
end
local live={npc_id=11,open=true,busy=false,window_ref="0x500:0xaa:0x0",buy_tab_index=0,
    buy_items={{item_id=1002033,unit_price=500,bundle_quantity=1,body_slots={-1}}}}
local sale, feedback
game.player.shop_trade = function(order)
    assert(not sale and order.window_ref == live.window_ref and order.npc_id == live.npc_id)
    sale = order
    feedback = {input_action="shop_trade",input_item_id=order.item_id,feedback_session_id=ctx.tick.script_id,dispatched=false}
    return true
end
game.player.status = function() return {slots={transaction=feedback or {}}} end
game.player.stop = function(scope) assert(scope=="owned"); sale,feedback=nil,nil end
local function sold(price)
    feedback.dispatched, feedback.shop_quote = true, price
    assert(not step() and not feedback and not worker.trade_fence)
end
local function reply(result)
    local h=worker.handoff
    result.scene_generation,result.map_id=7,100
    if h.operation.kind=="shop_close" then
        game.shop=nil
    else
        result.shop=live
        game.shop={status="ok",open=true,npc_id=11,busy=false,buy_tab_index=0,window={instance_ref=live.window_ref},
            unavailable={},buy_items=live.buy_items}
    end
    local response={character_id=42,previous_session=ctx.tick.script_id,resume=h.resume,operation=h.operation,result=result}
    ctx.tick.script_id=("%032x"):format(ctx.tick.time)
    ctx.tick.time=ctx.tick.time+1
    worker=create(response)
end
local function visit()
    assert(maintenance.start(worker,"supply","supply"))
    assert(not step())
    local q=assert(worker.query)
    local f=assert(io.open(q.path..".result","wb"))
    f:write(q.header,"\nG\t100\nend\n");f:close()
    assert(request("shop_open").npc_id==11)
    reply({ok=true})
end
-- 只缺药时禁补货不出发；同一库存允许清包时，按清包权限选店。
do
    local previous = worker
    items[1].quantity = 1
    configure("manage_restock=0\nmanage_sell_items=0\n")
    worker = create()
    assert(not step() and worker.stock.low and not worker.stock.pressure)
    configure("manage_restock=0\n")
    assert(step().kind=="start_supply" and worker.stock.pressure)
    visit()
    assert(worker.job.shop_permission=="sell_items")
    configure("manage_restock=0\nmanage_sell_items=0\n")
    request("shop_close")
    assert(not sale and not worker.trade_fence)
    reply({ok=true})
    worker, items[1].quantity = previous, 400
    configure("")
end
-- 购装不要求允许换装。买入已发出后再关购装，核实到货和钱包、关店，保留背包中的新件。
do
    local previous = worker
    configure("manage_sell_items=0\nmanage_sell_equipment=0\nmanage_equip=0\n")
    game.character.mesos = 1000
    worker = create()
    visit()
    assert(request("shop_buy_equipment").item_id == 1002033)
    configure("manage_buy_equipment=0\nmanage_sell_items=0\nmanage_sell_equipment=0\nmanage_equip=0\n")
    items[6] = hat(1002033,2,"bb",8)
    local bought = items[6].equipment
    game.character.mesos = 500
    reply({ok=true,status="bought",object_ref=bought.object_ref,fingerprint=bought.instance_fingerprint,slot=2})
    request("shop_close")
    reply({ok=true})
    assert(not step() and worker.job.purchased_ref and worker.trade_fence)
    assert(not dress() and worker.job.equip_skipped and not worker.job.equipped)
    assert(step().status=="partial_safe" and not worker.trade_fence and worker.report.purchased==1002033)
    assert(#submitted==1 and items[6].equipment==bought and worker.report.equipment=="disabled")
    worker, items[6], game.character.mesos = previous, nil, 999
    configure("")
end
-- 同店累计到上限后不拆堆，也不因相同剩余候选立即重新出发。
do
    local previous=worker
    policy.equipment_max_cost=0
    policy.max_proceeds=100000
    for _,case in ipairs({{limit=2000,stacks=11},{limit=250,stacks=2}}) do
        policy.max_count=case.limit
        local stacks=case.stacks
        game.inventory.capacities["4"]=stacks+3
        for i=1,stacks do items[4+i]={inventory_type=4,slot=i+1,item_id=4000000,quantity=200} end
        worker=create()
        assert(step().kind=="start_supply")
        visit()
        for i=1,stacks-1 do
            assert(not step() and sale.kind=="shop_sell" and not worker.handoff)
            assert(sale.item_id==4000000 and sale.count==200 and sale.max_proceeds==100000-(i-1)*600)
            for index,row in ipairs(items) do
                if row.item_id==sale.item_id and row.slot==sale.slot then table.remove(items,index); break end
            end
            game.character.mesos=game.character.mesos+600
            sold(3)
        end
        request("shop_close")
        reply({ok=true})
        assert(step().status=="partial_safe" and worker.report.sold==(stacks-1)*200)
        assert(worker.report.proceeds==(stacks-1)*600 and items[5].quantity==200)
        ctx.tick.time=ctx.tick.time+2
        assert(not step() and not worker.job)
        if case.limit==250 then
            assert(worker.report.etc_free==3 and worker.stock.pressure and worker.report.cleanup_candidates==1)
            items[6]={inventory_type=4,slot=4,item_id=4000000,quantity=1}
            ctx.tick.time=ctx.tick.time+2
            assert(step().kind=="start_supply", "新占用槽位后重新判断")
            items[6]=nil
        end
    end
    worker,game.character.mesos=previous,999
    game.inventory.capacities["4"],items[5].slot,items[5].quantity=3,2,3
    policy.equipment_max_cost,policy.max_count,policy.max_proceeds=500,3,10
end
assert(step().kind=="start_supply" and not worker.stock.low and worker.report.etc_free==1)
visit()
assert(not step() and sale.kind=="shop_sell")
assert(sale.item_id==4000000 and sale.count==3 and sale.max_proceeds==10 and sale.slot==2)
assert(create().trade_error=="trade_unconfirmed", "中断后的普通重启没有本笔回执")
items[5]=nil
game.character.mesos=1008
sold(3)
local op=request("shop_buy_equipment")
assert(op.current_fingerprint==game.inventory.equipped[1].equipment.instance_fingerprint and op.destination_slot==-1)
assert(op.unit_price==500 and op.mesos_reserve==500)
items[5]=hat(1002033,2,"bb",8)
local bought=items[5].equipment
game.character.mesos=508
reply({ok=true,status="bought",object_ref=bought.object_ref,fingerprint=bought.instance_fingerprint,slot=2})
request("shop_close")
reply({ok=true})
assert(not step() and worker.job.purchased_ref and worker.trade_fence)
assert(dress() and dress() and submitted[2]==bought.object_ref)
game.inventory.equipped[1],items[5]=hat(1002033,-1,"bb",8),hat(1002008,2,"aa",5)
items[6]=hat(1002008,3,"cc",5) -- 另一件内容相同的掉落
assert(dress() and worker.job.equipped and not dress())
-- 无法确认是否有宠物时，核心补给安全但不宣称全部补齐。
assert(step().status=="partial_safe" and not worker.trade_fence and worker.report.purchased==1002033)
assert(worker.report.sold==3 and worker.report.proceeds==9 and #submitted==2)
-- 旧证明保留的指纹覆盖同内容副本；即使本轮有换下证明，也不得借新证明重复出售。
do
    local p = {mesos=game.character.mesos,safe_to_resume=true}
    local protected = items[5].equipment.instance_fingerprint
    assert(items[6].equipment.instance_fingerprint == protected)
    policy.reserved[protected] = true
    commerce.plan(worker,game,p,{})
    assert(#p.sales == 0 and policy.reserved[protected], "历史证明保护的两件装备均不可卖")
    policy.reserved[protected] = nil
    commerce.plan(worker,game,p,{})
    assert(#p.sales == 1 and p.sales[1].proof, "未保留时仍只允许按本次换装证明卖一件")
end
visit()
assert(not step() and sale.kind=="shop_sell_equipment" and worker.job.sale_proof)
assert(sale.item_id==1002008 and sale.slot==2 and sale.count==1 and sale.dominator_slot==-1)
assert(sale.subject_fingerprint==items[5].equipment.instance_fingerprint)
assert(sale.dominator_fingerprint==bought.instance_fingerprint)
items[5],items[6]=items[6],nil
game.character.mesos=758
sold(250)
request("shop_close") -- 不得再次派发同指纹副本。
reply({ok=true})
assert(step().status=="partial_safe" and worker.report.proofs==1 and not worker.trade_fence)

-- 非装备物品：只售普通整槽；未知、任务、药、增益和超量堆栈均保留。
local p={mesos=1000,safe_to_resume=true}
for i, spec in ipairs({{hp=1},{moveTo=1},{buff=1},{special=true}}) do
    local id=2010000+i
    items[i+5]={item_id=id,slot=i+3,inventory_type=2,quantity=1}
    policy.items[id]={info={known=true},spec=spec}
end
items[10]={item_id=2101001,slot=8,inventory_type=2,quantity=1}
policy.items[2101001]={info={known=true,plain=true}}
items[11]={item_id=4000998,slot=2,inventory_type=4,quantity=1}
policy.items[4000998]={info={known=true,quest=1}}
items[12]={item_id=2002000,slot=9,inventory_type=2,quantity=1}
policy.items[2002000]={info={known=true},spec={stat=true}} -- 角色状态管理实际使用的药
items[13]={item_id=2020003,slot=10,inventory_type=2,quantity=1}
policy.items[2020003]={info={known=true},spec={other=true}} -- 未识别效果
commerce.plan(worker,game,p,{})
assert(#p.sales==1 and p.sales[1].op.item_id==2101001)
items[10].quantity=4
commerce.plan(worker,game,p,{})
assert(#p.sales==0)
items[10].quantity=2
commerce.plan(worker,game,p,{sold=2})
assert(#p.sales==0)
policy.blocked="legacy_cleanup_pending"
commerce.plan(worker,game,p,{})
assert(not p.sales and not p.can_buy_equipment)
policy.blocked=nil
-- 新拾取的未投影普通装备可触发一次到店刷新，但本身不足以授权出售。
local previous=items[5]
items[5]=hat(1002009,1,"dd",3)
game.inventory.capacities["1"]=2
commerce.plan(worker,game,p,{sales_done=true})
assert(p.refresh_gear and p.pressure and #p.sales==0 and commerce.needs_shop(worker,p))
configure("manage_sell_equipment=0\n")
commerce.plan(worker,game,p,{sales_done=true,purchase_attempted=true})
assert(not p.refresh_gear and not p.pressure and not commerce.needs_shop(worker,p))
configure("")
commerce.plan(worker,game,p,{gear_checked=true,sales_done=true})
assert(not p.refresh_gear and #p.sales==0)
items[5],game.inventory.capacities["1"]=previous,24
-- 一次性购买机会和保留金额只用本轮真实余额判断。
game.inventory.equipped[1],items[5]=hat(1002008,-1,"aa",5),hat(1002008,3,"cc",5)
worker.job,worker.live,worker.stock={},live,p
p.map_id,p.mesos=100,999
commerce.plan(worker,game,p,worker.job)
assert(not commerce.order(worker,shop,true))
p.mesos=1000
live.buy_items[1].body_slots={}
assert(not commerce.order(worker,shop,true), "静态槽位不能替代当前角色的真实可穿位置")
live.buy_items[1].body_slots={-1}
assert(commerce.order(worker,shop,true))
configure("manage_buy_equipment=0\n")
assert(not commerce.order(worker,shop,true))
commerce.plan(worker,game,p,worker.job)
assert(not p.can_buy_equipment and commerce.order(worker,shop,false))
configure("")
worker.job.purchase_attempted=true
commerce.plan(worker,game,p,worker.job)
assert(not commerce.order(worker,shop,true))
reset()
print("agent commerce: protected cleanup, single upgrade, purchase and proof settlement passed")
