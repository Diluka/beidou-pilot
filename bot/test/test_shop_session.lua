-- 原版商店动作的 Lua 闭环：同店清包→逐笔补差→只交接关店。替换客户端，不替换交易策略。
package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local maintenance = require("lib.agent.maintenance")
local config = require("lib.config")
local commerce = require("lib.supply.commerce")
local supplies = require("lib.supply.plan")
local root = "tmp/bot-test-build/shop-session"
assert(os.execute("mkdir -p " .. root))
local path = root .. "/agent-trade.receipt.lua"
local function configure(values)
    local f = assert(io.open(root .. "/config.conf", "wb"))
    assert(f:write(values))
    assert(f:close())
    config.refresh(root)
end
os.remove(root .. "/config.conf")
local function fixture()
    os.remove(path)
    local tab, ref = 1, "0x500:0xaa:0x0"
    local stock = {
        {inventory_type=2,slot=1,item_id=2000001,quantity=399},
        {inventory_type=2,slot=2,item_id=2000003,quantity=400},
        {inventory_type=2,slot=3,item_id=2030000,quantity=20},
        {inventory_type=4,slot=1,item_id=4000016,quantity=200}, -- 保护
        {inventory_type=4.0,slot=2.0,item_id=4000000.0,quantity=200.0},
        {inventory_type=4.0,slot=3.0,item_id=4000000.0,quantity=3.0},
        {inventory_type=5,slot=1,item_id=5000004},
        {inventory_type=2,slot=4,item_id=2120000,quantity=200},
    }
    local rows = {{index=0.0,item_id=2060000.0,unit_price=1.0,raw_price=1.0,bundle_quantity=1.0},
        {index=1.0,item_id=2000001.0,unit_price=160.0,raw_price=160.0,bundle_quantity=1.0}}
    local ctx = {state={bot_root=root},tick={script_id="shop",time=12},agent_maintenance=true}
    local requests, feedback = {}, {}
    local g = {world={ready=true,map_id=100,scene_generation=7},
        character={id=42,status="ok",level=10,hp=139,max_hp=139,max_mp=100,mesos=9000,mesos_checksum_valid=true},
        inventory={status="ok",checksums_valid=true,unavailable={},capacities={["2"]=24,["4"]=24},
            equipped={{slot=-11,item_id=1452002}},items=stock},
        shop={status="ok",open=true,npc_id=11,busy=false,buy_tab_index=tab,window={instance_ref=ref},
            unavailable={},buy_items=rows},
        player={status=function() return {slots={transaction=feedback}} end,
            stop=function(scope) assert(scope=="owned"); feedback={} end}}
    ctx.game=g
    g.player.shop_trade=function(op)
        assert(not feedback.input_action and op.window_ref==ref and op.npc_id==11)
        for _,v in pairs(op) do if type(v)=="number" then assert(math.type(v)=="integer") end end
        local file=assert(io.open(path,"r")); file:close()
        requests[#requests+1]=op
        feedback={input_action="shop_trade",input_item_id=op.item_id,feedback_session_id="shop",dispatched=false}
        return true
    end
    ctx.agent_resume={character_id=42,previous_session="old",operation={kind="shop_open",npc_id=11},
        resume={kind="supply",id="test",target=100,npc=11,pet_reason="absent"},
        result={ok=true,scene_generation=7,map_id=100,shop={npc_id=11,open=true,busy=false,buy_tab_index=tab,
            window_ref=ref,buy_items=rows}}}
    local worker=maintenance.new(ctx)
    ctx.agent_resume=nil
    worker.catalog=supplies.compile({food_id=2120000,shops={{npc_id=11,map_id=100,accepts={[4]=true},items={2060000,2000001,2000003}}},
        items={{item_id=2120000,stack_max=200},{item_id=2000001,stack_max=100,recovery={hp=150}},{item_id=2000003,stack_max=100,recovery={mp=100}},
            {item_id=2030000,stack_max=100},{item_id=2060000,stack_max=2000}},
        commerce={items={[4000000]={info={known=true}},[4000016]={info={known=true}}},item_ids={},
            reserved={},max_count=2000,max_proceeds=100000,equipment_max_cost=0}})
    local function step(dt)
        ctx.tick.time=ctx.tick.time+(dt or 0.05)
        return maintenance.step(worker,ctx)
    end
    local function dispatch(price)
        feedback.dispatched,feedback.shop_quote=true,price
        return feedback
    end
    return worker,ctx,requests,step,dispatch
end

-- 同店累计清包额度。最后一格超过剩余额度时不拆堆，仍可继续补货。
for _,case in ipairs({{limit=250, stacks=2, sell=1}, {limit=2000, stacks=11, sell=10}}) do
    local w,ctx,orders,step,dispatch = fixture()
    w.catalog.commerce.max_count = case.limit
    local g,items = ctx.game,ctx.game.inventory.items
    items[6].quantity = 200 -- 将原有两格可售材料都补满。
    for slot=4,case.stacks+1 do
        items[#items+1] = {inventory_type=4,slot=slot,item_id=4000000,quantity=200}
    end
    for i=1,case.sell do
        assert(not step() and #orders==i and not w.handoff)
        local op = orders[i]
        assert(op.kind=="shop_sell" and op.item_id==4000000 and op.count==200 and op.max_proceeds==100000-(i-1)*600)
        dispatch(3)
        -- 按实际请求扣原槽，不要求同种材料按特定顺序出售。
        for index,row in ipairs(items) do
            if row.item_id==op.item_id and row.slot==op.slot then table.remove(items,index); break end
        end
        g.character.mesos = g.character.mesos+600
        assert(not step() and not w.trade_fence)
    end
    assert(w.job.sold==case.sell*200 and w.job.proceeds==case.sell*600)
    assert(not step() and #orders==case.sell+1 and orders[#orders].kind=="shop_buy")
end

-- 本拍已经提交的一笔仍须核对；关闭清包后允许补货，关闭补货后只关店。
do
    local w,ctx,orders,step,dispatch=fixture()
    local g=ctx.game
    assert(not step() and orders[1].kind=="shop_sell")
    configure("manage_sell_items=0\n")
    dispatch(0)
    table.remove(g.inventory.items,5)
    assert(not step() and not w.trade_fence and w.job.sold==200)
    assert(not step() and orders[2].kind=="shop_buy")
    local op=orders[2]
    configure("manage_sell_items=0\nmanage_restock=0\n")
    for _,kind in ipairs({"shop_buy","shop_recharge","shop_buy_group"}) do
        assert(not commerce.allowed(root,kind))
    end
    dispatch(op.unit_price)
    table.insert(g.inventory.items,{inventory_type=2,slot=5,item_id=op.item_id,quantity=op.count})
    g.character.mesos=g.character.mesos-op.count*op.unit_price
    assert(not step() and not w.trade_fence and w.job.batches==1)
    assert(step().kind=="yield" and w.handoff.operation.kind=="shop_close" and #orders==2)
    configure("")
end

do
    local w,ctx,orders,step,dispatch=fixture()
    local g=ctx.game
    local items=g.inventory.items
    assert(not step() and orders[1].count==200 and orders[1].slot==2 and not w.handoff)
    assert(not step() and #orders==1)
    -- 零价商品只要腾格也卖。旧回执、仅钱包未变都不能确认。
    local slot=dispatch(0)
    assert(not step() and w.trade_fence)
    table.remove(items,5)
    slot.feedback_session_id="other"
    assert(not step() and w.trade_fence)
    slot.feedback_session_id="shop"
    assert(not step() and not w.trade_fence and w.job.sold==200 and w.job.proceeds==0)
    assert(not step() and orders[2].slot==3 and orders[2].count==3)
    dispatch(3)
    table.remove(items,5)
    assert(not step() and w.trade_fence and #orders==2)
    g.character.mesos=9009
    g.shop.busy=true
    assert(not step() and w.trade_fence)
    g.shop.busy=false
    assert(not step() and not w.trade_fence and w.job.sold==203 and w.job.proceeds==9)
    assert(items[4].item_id==4000016)
    for i=1,10 do
        assert(not step() and #orders==i+2 and not w.handoff)
        local op=orders[#orders]
        assert(op.kind=="shop_buy" and op.buy_tab_index==1)
        if i==2 then
            assert(op.index==1 and op.item_id==2000001 and op.count==1)
            items[1].quantity=400
        else
            assert(op.index==0 and op.item_id==2060000 and op.count==(i==1 and 400 or i==10 and 600 or 1000))
            items[#items+1]={inventory_type=2,slot=#items+1,item_id=op.item_id,quantity=op.count}
        end
        g.character.mesos=g.character.mesos-op.count*op.unit_price
        dispatch(op.unit_price)
        assert(not step() and not w.trade_fence and w.job.batches==i)
    end
    assert(step().kind=="yield" and w.handoff.operation.kind=="shop_close")
    assert(g.character.mesos==849 and w.stock.complete and not w.trade_fence and w.stock.roles.ammo.have==8000)
end

do
    local w,ctx,orders,step,dispatch=fixture()
    ctx.game.character.mesos=0
    assert(not step() and orders[1].slot==2)
    local slot=dispatch(0)
    slot.effect,slot.dispatched,slot.reason="rejected",false,"shop_sell_proceeds_limit"
    assert(not step() and not w.trade_fence and not w.job.sold)
    assert(not step() and orders[2].slot==3)
    dispatch(0)
    table.remove(ctx.game.inventory.items,6)
    assert(not step() and w.job.sold==3 and w.job.proceeds==0)
    assert(step().kind=="yield" and w.handoff.operation.kind=="shop_close")
end

-- 原版遇过单拍超时：第十格已到账、收据已清，写事件被跳过。下一拍应按新库存接着清。
do
    local w,ctx,orders,step,dispatch=fixture()
    assert(not step() and maintenance.trading(w))
    dispatch(0)
    table.remove(ctx.game.inventory.items,5)
    local log=require("lib.io")
    local event=log.event
    log.event=function() error("tick execution budget exceeded") end
    local ok,message=pcall(step)
    log.event=event
    assert(not ok and message:find("budget exceeded") and not maintenance.trading(w))
    assert(not step() and #orders==2 and orders[2].slot==3 and w.job.sold==200)
end

for _,change in ipairs({"window","actor","scene","quantity","wallet","cancel","purchase","interrupted"}) do
    local w,ctx,orders,step,dispatch=fixture()
    local g=ctx.game
    if change=="purchase" then table.remove(g.inventory.items,6); table.remove(g.inventory.items,5) end
    assert(not step() and #orders==1)
    dispatch(change=="purchase" and 1 or 3)
    if change=="cancel" then
        maintenance.cancel(w,ctx)
        assert(not w.job and not g.player.status().slots.transaction.input_action)
    else
        if change=="window" then g.shop.window.instance_ref="other" end
        if change=="actor" then g.character.id=43 end
        if change=="scene" then g.world.scene_generation=8 end
        if change=="quantity" then g.inventory.items[5].slot=7; g.character.mesos=9600 end
        if change=="wallet" then table.remove(g.inventory.items,5) end
        if change=="purchase" then g.character.mesos=8600 end
        if change=="interrupted" then w.trade_fence.settling=true end
        local result=assert(step(2.1))
        assert(not result.ok and not w.job)
    end
    assert(#orders==1 and not w.handoff and w.trade_error=="trade_unconfirmed",change)
    local restart=maintenance.new(ctx)
    restart.catalog=w.catalog
    restart.pet.done=true
    assert(restart.trade_error=="trade_unconfirmed" and maintenance.start(restart,"supply","again"))
    assert(maintenance.step(restart,ctx).status=="trade_unconfirmed" and #orders==1)
end
os.remove(path)
os.remove(root .. "/config.conf")
print("shop session: one window, zero-price cleanup, sequential trades and no replay passed")
