package.path = "bot/?.lua;" .. package.path
local field = require("lib.hunt.battlefield")
local mailbox = require("lib.io")
local root = assert(arg[1])
local graph = {model = {stand_height = 8}, platforms = {}}
for _, y in ipairs({10, 30}) do
    table.insert(graph.platforms, {left = 0, right = 100, segments = {0, 100, y, y}})
end
local a = {id = 7, x = 50, y = 10, on_ground = true, hp = 90, max_hp = 100, mp = 20, max_mp = 30,
    buffs_status = "ok", buffs = {}}
local sample = {policy = "auto", character_id = a.id, terrain_version = "t1-1234abcd", party_id = 42,
    party_generation = 1, party_status = "joined", party_member_ids = {7, 8}, sample_seq = 5, players_complete = true,
    visible_ids = {8}}
local ctx = {state = {bot_root = root, coordination = sample, field_graph = graph, support_activity = "hunt"},
    tick = {script_id = "self", time = 1}, game = {character = a}}
local function mob(id, y, fly)
    return {object_id = id, active = true, x = 50, y = y, template_id = 12.0, can_fly = fly}
end
local world = {ready = true, character = a, map_id = 10.0, scene_generation = 2.0, monsters_complete = true,
    mobs = {mob(1,10,false),mob(1,10,false),mob(2,10,false),mob(3,10,true)}}
local stamp = 1800000000000
os.time = function() return stamp // 1000 end
local function write(name, text)
    local file = assert(io.open(root .. "/" .. name .. ".conf", "wb"))
    assert(file:write(text)); file:close()
end
local function snapshot(seq, data, partial, version, generation, observed, layer)
    local base = ("v1 self 7 10 2 42 1 %d %d\n"):format(sample.sample_seq, stamp + 2400)
    local p = ("8 friend %d 9 %d %d %d "):format(generation or 3, seq, observed or stamp - 100, (observed or stamp - 100) + 2500)
    write("support", base .. "peer " .. p .. "70 30 hunt 100 100 20 30 0\n")
    write("battlefield", base .. "field " .. p .. (version or sample.terrain_version) .. (partial and " 0 " or " 1 ") .. (layer or 2) .. " " .. data .. "\n")
    ctx.state.force_publish = true
    assert(mailbox.publish(ctx, world, ctx.tick.time, "agent"))
    local file = assert(io.open(root .. "/state.json"))
    local body = file:read("a"); file:close()
    assert(body:find('"battlefield":') and not body:find('"object_id"'))
    ctx.tick.time, stamp = ctx.tick.time + 1, stamp + 1000
    return ctx.state.field_previous.sources, body
end
local s, text = snapshot(99, "1,12,2;-1,12,1")
assert(s["7"].counts["1"] == 2 and s["8"].platform == 2 and s["7"].platform == 1)
assert(text:find('"1":{"complete":true,"disputed":false,"max":2,"min":2,"source":"7","visible":2}', 1, true))
world.mobs = {mob(3,10,true),mob(4,30,false)}
s, text = snapshot(100, "1,12,1;2,12,1;-1,12,1")
assert(s["7"].change.entered["2:12"] == 1 and s["7"].change.left["1:12"] == 2)
assert(s["8"].change.net_visible["1"] == -1 and text:find('"disputed":true'))
s, text = snapshot(98,"1,12,10")
assert(not s["8"] and ctx.state.field_water["8"].seq == 100, "旧序号不能重放或降低水位")
assert(not snapshot(99,"1,12,10")["8"], "缺报不能重置水位")
assert(not snapshot(101,"1,12,10",false,nil,2)["8"], "同号重入不能退回旧场景代次")
world.monsters_complete = false
s, text = snapshot(102,"2,12,3")
assert(text:find('"2":{"complete":true,"disputed":true,"max":3,"min":1,"source":"8","visible":3}',1,true))
assert(not s["7"].change and not s["8"].change)
assert(not snapshot(102,"2,12,4",false,nil,3,stamp-1100)["8"], "同一序号不能改写内容")
world.mobs = {}
s, text = snapshot(103,"2,12,3",true)
assert(text:find('"2":{"complete":false,"disputed":false,"max":3,"min":3,"source":"8","visible":3}',1,true))
assert(not s["7"].complete and not s["7"].change)
world.mobs, world.monsters_complete = {mob(5,20,false),mob(6,30),mob(7,10,true)}, true
s = snapshot(104,"-",false,"t1-aaaa0000")
assert(not s["8"] and s["7"].counts["0"] == 2 and s["7"].counts["-1"] == 1)
assert(not snapshot(105,"1,12,1;1,12,1")["8"])
sample.visible_ids = {}
assert(not snapshot(106,"1,12,2")["8"])
sample.visible_ids, world.scene_generation = {8}, 4
world.mobs = {mob(5,30,false)}
s = snapshot(107,"1,12,2")
assert(not s["8"] and not s["7"].change)
-- 前后两端投向同一层同一窗口；自己的在途和到达都只算一次，另一端的输出不能填平补血缺口。
world.scene_generation=2
world.mobs={mob(8,10,false)}
world.mobs[1].attack_rect={left=41,right=59,top=-30,bottom=10}
world.mobs[1].x=50
a.x,a.skills_complete,a.magic_origin_is_caster,a.job=0,true,true,200
a.skills={[2001005]={level=20,resource={mpCon=20,mad=40}}}
sample.request_id,sample.goal_id,sample.eligible="mine","g1",true
ctx.state.field_order={phase="travel",version=3,map_id=10,scene_generation=2,request_id="mine",goal_id="g1",
    platform=1,x=-55,y=10,eta_ms=900,region_left=0,region_right=100,region_top=-100,region_bottom=110}
ctx.state.agent_manager={active_request={kind="hunt",request_id="mine",hp_floor=0.4},condition={actor=7}}
local travel="1,12,1 first,goal:2,9,travel,1,0,100,500,1,0"
local start=stamp-100
s,text=snapshot(108,travel)
assert(s["7"].intent.phase=="travel" and s["7"].intent.damage==1 and s["8"].intent.version==9)
local demand=s["7"].demand
assert(demand.travel==1 and demand.arrived==0 and demand.covered==1 and demand.targets==1
    and demand.additional_damage==0 and not demand.damage_open and demand.heal_open)
-- 同一个来源、同一个序号，单独撤回意向不能污染战场，重放旧尾部不能复活。
local function repeat_report(data)
    stamp=start+100
    local sources=snapshot(108,data,false,nil,3,start)
    assert(sources["8"].counts["1"]==1 and not sources["8"].intent)
    assert(sources["7"].demand.additional_damage==1 and sources["7"].demand.travel==0)
end
repeat_report("1,12,1"); repeat_report(travel)
s=snapshot(109,"1,12,1 first,goal:2,10,arrived,1,0,100,0,1,1",false,nil,3,nil,1)
assert(s["7"].demand.arrived==1 and s["7"].demand.travel==0 and not s["7"].demand.heal_open)
s=snapshot(110,"1,12,1 first,goal:2,11,travel,2,0,100,1000,1,0")
assert(s["7"].demand.damage_open and s["7"].demand.additional_damage==1 and s["7"].demand.heal_open)
s=snapshot(111,"1,12,1 first,goal:2,12,arrived,1,0,100,0,1,1")
assert(not s["8"].intent and s["7"].demand.damage_open, "不在目标层，不能宣告抵达")
s=snapshot(112,"1,12,1 first,goal:2,13,travel,1,0,100,9000,1,0")
assert(s["8"].intent and s["7"].demand.travel==0, "远期不影响当前投入")
ctx.state.field_order.eta_ms,ctx.state.field_order.x,ctx.state.field_order.count=8900,-600,1
s=snapshot(113,"1,12,1 first,goal:2,13,travel,1,0,100,9000,1,0")
assert(s["7"].demand.travel==1 and s["7"].demand.additional_damage==0, "同时在途，不因旧落点和预计接战较远而漏计")
ctx.state.field_order.x,ctx.state.field_order.count=-55,nil
ctx.state.field_order.phase="fight"
world.mobs[1].x,world.mobs[1].attack_rect=95,{left=85,right=105,top=-30,bottom=10}
s=snapshot(114,"1,12,1")
assert(s["7"].intent.phase=="arrived" and s["7"].demand.arrived==0 and s["7"].demand.additional_damage==1)
a.skills={[2001004]={level=1,resource={mpCon=6,mad=20}}}
ctx.game.attack_terrain=function(id,object,side) return id==2001004 and object==8 and side=="right" end
assert(snapshot(114,"1,12,1")["7"].intent.damage==1)
ctx.game.attack_terrain=function() return false end
assert(not snapshot(115,"1,12,1")["7"].intent)
ctx.state.field_order.phase="travel"
ctx.game.attack_terrain=function() error("途中不从脚下校验远端弹道") end
assert(snapshot(116,"1,12,1")["7"].intent.damage==1)
-- 同一角色同时学有普通单攻和混合攻击。只有落地时才知道当前选人占位。
do
    local manager,order=ctx.state.agent_manager,ctx.state.field_order
    a.job,a.mp,a.max_mp,a.action_idle,a.on_rope=231,100,100,true,false
    a.skills={[2001005]={level=20,resource={mpCon=20,mad=40}},
        [2301002]={level=30,resource={mpCon=24,mobCount=6}}}
    a.party={status="joined",id=42,generation=1,member_ids={7,8}}
    manager.condition={actor=7,unknown={},cooldown={},catalog={skills={[2301002]={[30]={mpCon=24}}}}}
    ctx.tick.index=100
    ctx.game.world={ready=true,map_id=10,scene_generation=2,instance_id="local"}
    world.mobs={}
    for i=1,5 do
        local m=mob(i,10,false)
        m.undead=true
        m.x=50+i*10
        m.attack_rect={left=m.x-4,right=m.x+4,top=-20,bottom=10}
        world.mobs[i]=m
    end
    local peer={character_id=8,x=20,y=10}
    ctx.game.scene={monsters_complete=true,monsters=world.mobs,players_complete=true,players={peer}}
    local seq=116
    local function capacity()
        seq=seq+1
        local source=snapshot(seq,"1,12,1")["7"]
        return source.intent and source.intent.damage,source.demand
    end
    assert(capacity()==1,"在途不预支落地时才知道的伤害名额")
    order.phase="fight"
    assert(capacity()==1,"战斗仍在等朝向，不能先报新增覆盖")
    ctx.game.world.facing="Right"
    local damage,work=capacity()
    assert(damage==4 and work.additional_damage==4,"本人和一名队友预留 2，群疗剩 4，不能只报普通单攻或与单攻相加")
    peer.x=350
    assert(capacity()==5)
    order.region_right=85
    assert(capacity()==3,"框内另两只不在主攻窗口，不能算作本区投入")
    world.mobs[1].y=30
    assert(capacity()==2,"即使攻击框相交，另一平台也不归同层投入")
    world.mobs[1].y=10
    a.action_idle=false
    assert(capacity()==1,"姿态不允许原地施放时不增加混合攻击覆盖")
    ctx.state.field_attack={mixed_at=ctx.tick.time-0.2,mixed_targets="1:12,2:12,3:12,4:12"}
    assert(capacity()==3,"收招时只保留仍在窗口内的已投入对象")
    assert(capacity()==1,"同一条反馈不得延长原提交时间")
    ctx.state.field_attack.mixed_at=ctx.tick.time-0.1
    world.mobs[1].template_id,world.mobs[1].undead=14,nil
    assert(capacity()==2,"替换对象不能沿用先前的投入")
    world.mobs[1].template_id,world.mobs[1].undead,ctx.state.field_attack=12,true,nil
    a.action_idle=true
    order.skip_ids="1"
    assert(capacity()==2)
    world.mobs[2].template_id,world.mobs[2].undead=14,nil
    assert(capacity()==1,"未核实的亡灵不能计入")
    world.mobs[2].template_id,world.mobs[2].undead,order.skip_ids=12,true,nil
    manager.active_request.skill_id=2001005
    local manual=capacity()
    assert(manual==1,"手选关闭混合候选："..tostring(manual))
    manager.active_request.skill_id=nil
    a.mp=20
    assert(capacity()==1)
    a.mp,ctx.game.scene.players_complete=100,false
    assert(capacity()==1)
    ctx.game.scene.players_complete,a.buffs=true,{{stat="ZOMBIFY",disease=true}}
    assert(capacity()==1)
    a.buffs={}
    assert(capacity()==3)
    manager.active_request.mob_ids="14"
    assert((capacity() or 0)==0,"指定模板之外不计入")
    manager.active_request.mob_ids="12"
    order.target_scope="edge"
    assert(capacity()==1,"边缘补位不扩大常规投入")
    order.target_scope="primary"
    a.party.member_ids={7,8,9,10,11,12}
    peer.x=10
    for id=9,12 do ctx.game.scene.players[id-7]={character_id=id,x=id,y=10} end
    assert(capacity()==1,"六人占满不猜测选怪上限，常规单攻仍有效")
    a.skills[2001005]=nil
    assert((capacity() or 0)==0,"只剩名额未知的伤害分支，不承诺有输出")
    peer.x,ctx.game.scene.players[2].x=400,410
    assert(capacity()==2,"只剩混合攻击时，选人名额与有效主攻目标都要重查")
end
ctx.state.field_order=nil
s=snapshot(140,"1,12,1")
assert(not s["7"].intent and not s["7"].demand)
world.mobs = nil
assert(not field.observe(ctx, world, sample, root, {}, graph, stamp))
assert(not ctx.state.field_previous)
print("battlefield: ok")
