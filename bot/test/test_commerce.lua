-- 独立清包与购装规划：不运行主控或派发交易。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local supply = require("lib.supply.plan")
local commerce = require("lib.supply.commerce")
local config = require("lib.config")
local root = "tmp/bot-test-build/commerce"
assert(os.execute("mkdir -p tmp/bot-test-build/commerce"))
local full = "manage_sell_items=1\nmanage_sell_equipment=1\nmanage_buy_equipment=1\n"
local function configure(values)
    local f = assert(io.open(root .. "/management.state", "wb"))
    assert(f:write(values))
    assert(f:close())
    config.refresh(root)
end
configure(full)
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
local game = {
    world={instance_id="client",map_id=100,scene_generation=7,ready=true},
    character={status="ok",id=42,job=100,level=15,x=0,y=0,hp=100,max_hp=100,max_mp=50,
        str=50,dex=5,int=4,luk=4,action_idle=true,on_ground=true,mesos_checksum_valid=true,mesos=999},
    inventory={status="ok",checksums_valid=true,unavailable={},capacities={["1"]=24,["2"]=24,["4"]=3},items=items,equipped={}},
}
local shop = {map_id=100,npc_id=11,items={},accepts={[1]=true,[2]=true,[4]=true},equipment={1002033}}
local policy = {item_ids={},max_count=3,max_proceeds=10,equipment_max_cost=500,equipment_mesos_reserve=500,reserved={},
    items={[4000003]={info={known=true}},[4000000]={info={known=true}},[1002008]=hat(1002008,1,"aa",5),
        [1002033]=hat(1002033,2,"bb",8)}}
local catalog = supply.compile({shops={shop},commerce=policy,food_id=2120000,items={
    {item_id=2000000,stack_max=100,recovery={hp=50}},
    {item_id=2000003,stack_max=100,recovery={mp=50}},
}})
local function create()
    return {root=root, gear={state={proofs={}}}, report={}, catalog=catalog}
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
    local apple = 2010000
    test.catalog = supply.compile({shops={{map_id=100,npc_id=11,items={2000000,2000003},accepts={[2]=true,[3]=true,[4]=true}}},
        commerce=stock,items={catalog.by_id[2000000],catalog.by_id[2000003],
            {item_id=apple,stack_max=100,recovery={hp=30}},
            {item_id=2020012,stack_max=100,recovery={hp=4000}}, {item_id=2000005,stack_max=100,recovery={hpR=100,mpR=100}}}})
    local function add(id,slot,n,spec,info)
        bag[#bag+1]={inventory_type=id//1000000,slot=slot,item_id=id,quantity=n}
        stock.items[id]={info=info or {known=true,plain=true},spec=spec}
    end
    local known = {known=true}
    stock.items[2000000]={info=known,spec={hp=50}}
    stock.items[2000003]={info=known,spec={mp=50}}
    stock.items[2030000]={info={known=true,plain=true}}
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
    add(2030004,26,3)
    add(2030008,27,1) -- 咖啡牛奶也有 moveTo，不能当成通用卷。
    add(2030100,28,1)
    add(2030001,29,1,nil,{known=true,plain=true,quest=1})
    add(2030019,30,1,nil,{known=true,plain=true,notSale=1})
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
    -- 只有紧张时才卖备用小药；仍需满足原有的药量安全和宠物保护条件。
    add(apple,24,100,{hp=30},known)
    stock.item_ids = {[apple]=true}
    local function plan() return supply.plan(game,test.catalog,false,nil,nil,false,{hp=400,mp=400}) end
    assert(plan().free_slots > 3 and sales(plan()) == "")
    game.inventory.capacities["2"] = 36 - plan().free_slots + 3
    local tight = plan()
    assert(tight.free_slots == 3 and sales(tight) == "2:24" and tight.consume_cleanup)
    tight.pet_hp = apple
    assert(sales(tight) == "")
    items[1].quantity = 1
    assert(not plan().roles.hp.safe and sales(plan()) == "")
    items[1].quantity, game.inventory.capacities["2"], stock.item_ids = 400, 36, {}
    table.remove(bag)
    local p = supply.plan(game,test.catalog,false)
    assert(p.roles.hp.safe and p.roles.mp.safe)
    assert(sales(p)=="3:2,2:3,2:4,2:7,2:12,2:14,2:18,2:19,2:22,2:26,4:6",sales(p))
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
    stock.item_ids={[2070006]=true,[2060000]=true,[2330000]=true}
    stock.items[2070006].info={known=true,ammo=true,base_price=20000,unit_ticks=26}
    add(2060000,24,2000,nil,{known=true,arrow=true})
    add(2330000,25,800,nil,{known=true,ammo=true,base_price=250,unit_ticks=10})
    p=supply.plan(game,test.catalog,false)
    for job,expected in pairs({[0]="",[300]="2:20,2:25",[411]="2:24,2:25",[520]="2:20,2:24",[999]=""}) do
        game.character.job=job
        assert(sales(p)==expected,job)
    end
    game.character.job=100
    -- 齿轮镖 50 枚按 26/32 计，真实收入 20041；不能因原版只显示 20040 而越过额度。
    bag[20].quantity=50
    p=supply.plan(game,test.catalog,false)
    stock.max_proceeds=20041
    commerce.plan(test,game,p,{proceeds=1})
    assert(#p.sales==2 and p.sales[1].op.item_id==2060000 and p.sales[2].op.item_id==2330000)
    commerce.plan(test,game,p,{proceeds=0})
    assert(#p.sales==3 and p.sales[1].op.item_id==2070006)
    p.weapon_id=1472063
    assert(sales(p)=="2:25")
    p.weapon_id=nil
    assert(sales(p)=="")
    -- 混合药有恢复数值，但自动自救不会吃。不能因此把唯一一组可用纯恢复药清掉。
    game.inventory.items={{inventory_type=2,slot=1,item_id=2022179,quantity=20},
        {inventory_type=2,slot=2,item_id=2020012,quantity=10}}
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
    configure("manage_sell_equipment=1\n")
    commerce.plan(worker,game,p)
    assert(p.pressure=="1:1:1002008" and #p.sales==1 and p.sales[1].op.kind=="shop_sell_equipment")
    configure("manage_sell_items=1\n")
    assert(not commerce.needs_shop(worker,p))
    commerce.plan(worker,game,p)
    assert(p.pressure=="4:2:4000000,2:4:2044901" and #p.sales==2)
    configure("")
    commerce.plan(worker,game,p)
    assert(not p.pressure and #p.sales==0 and not commerce.needs_shop(worker,p))
    configure(full)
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
    h.equipment.body_slots={-5}
    assert(not candidate(),"实物有部位时仍须与静态资料一致")
    h.equipment.body_slots,h.equipment.destination_slot={},nil
    op=assert(candidate())
    assert(op.kind=="shop_sell_incompatible" and op.slot==2 and op.subject_fingerprint==h.equipment.instance_fingerprint)
    assert(not op.dominator_slot and not op.destination_slot)
    policy.reserved[op.subject_fingerprint]=true
    assert(not candidate())
    policy.reserved[op.subject_fingerprint]=nil
    template.equipment.facts_complete=false
    assert(not candidate())
    template.equipment.facts_complete=true
    template.equipment.destination_slot=nil
    assert(not candidate(),"实物空部位不能放宽静态模板要求")
    template.equipment.destination_slot=-1
    configure("manage_sell_items=1\nmanage_buy_equipment=1\n")
    assert(not candidate())
    configure(full)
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
game.inventory.equipped[1]=hat(1002033,-1,"bb",8)
items[5]=hat(1002008,3,"cc",5)
items[6]=nil
policy.reserved[items[5].equipment.instance_fingerprint]=true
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
commerce.plan(worker,game,p)
assert(not p.refresh_gear and not p.pressure, "不紧张时不为新掉落单独出门")
commerce.plan(worker,game,p,{kind="supply",id="explicit"})
assert(p.refresh_gear and not p.pressure and commerce.needs_shop(worker,p), "主动补给时也刷新新拾取的淘汰装备")
game.inventory.capacities["1"]=2
commerce.plan(worker,game,p,{sales_done=true})
assert(p.refresh_gear and p.pressure and #p.sales==0 and commerce.needs_shop(worker,p))
configure("manage_sell_items=1\nmanage_buy_equipment=1\n")
commerce.plan(worker,game,p,{sales_done=true,purchase_attempted=true})
assert(not p.refresh_gear and not p.pressure and not commerce.needs_shop(worker,p))
configure(full)
commerce.plan(worker,game,p,{gear_checked=true,sales_done=true})
assert(not p.refresh_gear and #p.sales==0)
items[5],game.inventory.capacities["1"]=previous,24
policy.reserved={}
local live={npc_id=11,open=true,busy=false,window_ref="0x500:0xaa:0x0",buy_tab_index=0,
    buy_items={{item_id=1002033,unit_price=500,bundle_quantity=1,body_slots={-1}}}}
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
configure("manage_sell_items=1\nmanage_sell_equipment=1\n")
assert(not commerce.order(worker,shop,true))
commerce.plan(worker,game,p,worker.job)
assert(not p.can_buy_equipment and commerce.order(worker,shop,false))
configure(full)
worker.job.purchase_attempted=true
commerce.plan(worker,game,p,worker.job)
assert(not commerce.order(worker,shop,true))
assert(os.remove(root .. "/management.state"))
print("commerce planning: ok")
