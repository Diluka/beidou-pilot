package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local motion = require("lib.movement.displacement")
local handler = require("lib.agent.navigate_handler")
local nav = dofile("bot/test/fixtures/synthetic.lua").navigation
nav.walls, nav.ropes = {}, {}
for kind in pairs(nav.candidates) do nav.candidates[kind] = {} end
nav.platforms = {{index = 1, left = 0, right = 1200, open_left = false, open_right = false, segments = {0,1200,100,100}}}
local g = assert(require("lib.movement.graph").build({navigation=nav}))
local c = {x=100,y=100,hp=1200,mp=100,job=221,skills_complete=true,skills={},action_idle=true,on_ground=true,on_rope=false,
    buffs_status="ok",buffs={},movement={model="v17_normal_continuous_v1",max_speed=125,max_jump_height=77,effective_speed=100,effective_jump=100}}
local function plan() return motion.estimate(g,c,1,700,{},true) end
local sample = {monsters_complete=true,mobs={{x=1400,y=100}}}
assert(motion.clear(sample,100,700,100))
sample.mobs[1].x=600; assert(not motion.clear(sample,700,100,100))
sample.mobs={}; sample.monsters_complete=false; assert(not motion.clear(sample,700,100,100))
assert(not plan().skill_id)
local entry = {level=20,resource={range=150,mpCon=13}}
c.skills["2201002"]=entry
assert(not motion.estimate(g,c,1,700,{},false).skill_id)
local t = plan()
assert(t.out_ms==3780 and t.total_ms==7560 and t.mp==26 and t.walk_ms==4800 and t.direction=="right")
c.x=700
assert(motion.estimate(g,c,1,100,{},true).direction=="left")
c.x=100
for _,field in ipairs({"mpCon","range"}) do
    local old=entry.resource[field]; entry.resource[field]=nil; assert(not plan().skill_id); entry.resource[field]=old
end
entry.level=19; assert(not plan().skill_id); entry.level=20
c.mp=12; assert(not plan().skill_id); c.mp=26
assert(plan().mp==26)
c.mp,c.x=13,700
local back = motion.estimate(g,c,1,100,{},true)
assert(back.mp==13 and back.out_ms==t.back_ms and back.back_ms==4800)
c.mp,c.x=26,100
c.buffs={{stat="SEAL"}}; assert(not plan().skill_id); c.buffs={}
g.walls={300,0,100}; assert(not plan().skill_id); g.walls={}
assert(not motion.estimate(g,c,1,1190,{},true).skill_id)
assert(not motion.estimate(g,c,1,1300,{},true))
c.job,c.skills=411,{["4111006"]={level=20,resource={mpCon=13}}}
assert(plan().span==269)
local m=c.movement
m.max_speed,m.max_jump_height,m.effective_speed,m.effective_jump=175,110.889,140,120
c.buffs={{stat="SPEED",remaining_ms=8000},{stat="JUMP",remaining_ms=8000}}
t=plan(); assert(t.span==324 and t.out_ms==2428)
c.buffs[1].remaining_ms=6000; assert(plan().total_ms==4856)
c.buffs[1].remaining_ms=1000; assert(not plan().total_ms); c.buffs[1].remaining_ms=8000
local target={kind="platform",platform=1,avoid_damage=true}
local function tasks() return handler.start({spec={target=target,kind="navigate",request_id="go"}}) end
assert(tasks()[1].params.auto_motion and tasks()[2].slots[1]=="skill")
target.combat_skill_id=4001344; assert(not tasks()[1].params.auto_motion)
local sent,jumped,held=0,false,nil
local env={now=0,real_now=4,character=c,facing=function() return "right" end,player={
    jump=function(v) jumped=v~=false end, move=function(v) held=v end,
    skill=function(id) assert(id==4111006); sent=sent+1; return true end}}
t.start,t.x,t.speed,t.height=0,c.x,m.max_speed,m.max_jump_height
c.platform=1
assert(motion.step(t,env,c) and not jumped and held=="right")
env.now,c.x=0.3,140
assert(not motion.step(t,env,c,false,false) and not jumped)
assert(motion.step(t,env,c,false,true) and jumped and not t.ready)
env.now,c.x,c.y,c.on_ground=0.43,165,46,false
assert(motion.step(t,env,c) and not jumped and t.ready)
local move={task_id="go",motion_skill=t.skill_id,motion_ready=t.ready,direction=t.direction,launch_hp=1200,
    speed=t.speed,height=t.height,sample=3.7,x=165,y=46,floor_y=100}
local state={}
assert(not motion.submit(state,env,move)); move.sample=4
c.hp=1199; assert(not motion.submit(state,env,move)); c.hp=1200
assert(motion.submit(state,env,move)); assert(not motion.submit(state,env,move) and sent==1)
assert(not motion.step(t,env,c,true) and not held and not jumped)
print("verified displacement round trips ok")
