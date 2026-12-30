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
        player={status=function() return {slots={transaction=feedback,item={}}} end,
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
    assert(not step() and not w.trade_fence)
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
        assert(not step() and not w.trade_fence)
    end
    assert(step().kind=="yield" and w.handoff.operation.kind=="shop_close")
    assert(g.character.mesos==849 and w.stock.complete and not w.trade_fence and w.stock.roles.ammo.have==8000)
end

for _, rejection in ipairs({"shop_sell_proceeds_limit", "shop_sell_item_changed"}) do
    local w,ctx,orders,step,dispatch=fixture()
    ctx.game.character.mesos=0
    assert(not step() and orders[1].slot==2)
    local slot=dispatch(0)
    slot.effect,slot.dispatched,slot.reason="rejected",false,rejection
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
    ctx.game.shop=nil
    ctx.game.character.hp=100
    ctx.game.inventory.items[1].quantity=1
    assert(not maintenance.step(restart,ctx,nil,false,true) and restart.stock.low,
        "未决交易不能触发自动补给而打断正在进行的目标")
    assert(restart.trade_error=="trade_unconfirmed" and maintenance.start(restart,"supply","again"))
    assert(maintenance.step(restart,ctx).status=="trade_unconfirmed" and #orders==1)
end

-- 新指令与成交反馈交错：只等在途一笔，关店时带走最后意图，空档里的新件仍可替换它。
local manager = require("lib.agent.manager")
for _, scenario in ipairs({"follow", "stop", "replace", "late-stop", "unknown"}) do
    configure("target_job=112\nmanage_rewards=0\nmanage_pet=0\nmanage_equip=0\n")
    local w,ctx,orders,step,dispatch=fixture()
    local g=ctx.game
    g.character.name,g.character.job,g.character.level,g.character.x,g.character.y="Bot",112,120,10,15
    g.scene={players_complete=true,players={{name="Alice",character_id=21,x=210,y=15},
        {name="Bob",character_id=22,x=230,y=15}}}
    w.job.previous={kind="follow",target="Old",character_id=42,request_id="old-command"}
    assert(not step() and #orders==1)
    dispatch(3)
    local state=manager.new()
    state.maintenance=w
    local inbox,replies,facts={},{},{}
    ctx.chat={poll=function() local batch=inbox; inbox={}; return batch end,
        whisper=function(_,line) replies[#replies+1]=line; return true end}
    ctx.shared={publish=function(k,v) facts[k]=v; return true end,read=function() end}
    ctx.plugin_root,ctx.plugin_package_root="bot","bot"
    ctx.plugins={start=function(id) return id end}
    ctx.events={publish=function() end}
    ctx.tick.session_status=function() return {status="running",control_released=true} end
    local function tick(text,dt)
        ctx.tick.time=ctx.tick.time+(dt or 0.1)
        if text then
            inbox[1]={id=scenario..ctx.tick.time,text=text,bytes=#text,channel="whisper",sender="Alice",
                created_ms=math.floor(ctx.tick.time*1000)}
        end
        return assert(manager.step(ctx,state))
    end
    tick("#跟随")
    assert(not state.active_request and not w.job.previous and maintenance.trading(w) and #replies==0)
    table.remove(g.inventory.items,5)
    tick(scenario=="stop" and "#停止" or nil)
    assert(maintenance.trading(w) and #orders==1)
    if scenario=="unknown" then
        tick(nil,2.1)
        assert(w.trade_error=="trade_unconfirmed" and not w.job and #orders==1)
        tick()
        assert(not state.active_request and #replies==0)
        g.shop.open=false
        tick()
        assert(state.active_request.target=="Alice" and #orders==1 and #replies==1)
    else
        g.character.mesos=9600
        tick(scenario=="replace" and "#停止" or nil)
        assert(not w.trade_fence and w.job.sold==200 and #orders==1)
        tick(scenario=="replace" and "#跟随 Bob" or nil)
        local request=tick()
        assert(request.operation.kind=="shop_close" and not request.resume.previous and #orders==1)
        assert((request.resume.pending_chat~=nil)==(scenario~="stop"))
        ctx.agent_resume={previous_session="shop",character_id=42,operation=request.operation,resume=request.resume,
            result={ok=true,map_id=100,scene_generation=7}}
        ctx.handoff_from,ctx.tick.script_id="shop","next"
        state,ctx.state=manager.new(),{bot_root=root}
        g.shop.open=false
        tick(scenario=="late-stop" and "#停止" or nil)
        assert(not state.active_request and not state.maintenance.job)
        assert(state.maintenance.report.supply=="superseded")
        tick()
        if scenario=="stop" or scenario=="late-stop" then
            assert(not state.active_request and #replies==2 and replies[2]:find("停止请求已受理"))
        else
            assert(state.active_request.target==(scenario=="replace" and "Bob" or "Alice"))
            assert(#replies==(scenario=="replace" and 3 or 1) and replies[#replies]:find("跟随请求已受理"))
        end
        assert(#orders==1 and not state.pending_command)
    end
end
os.remove(path)
os.remove(root .. "/config.conf")
print("shop session: one window, zero-price cleanup, sequential trades and no replay passed")
