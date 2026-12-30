package.path = "bot/?.lua;bot/?/init.lua;" .. package.path

local terrain = require("lib.terrain")

local fixture = dofile("bot/test/fixtures/synthetic.lua")
local graph = assert(terrain.build(fixture.navigation))

local function plan_edges(from, to)
    local list, reason = terrain.plan(graph, from, to)
    assert(list and #list > 0, "plan " .. from .. "->" .. to .. " unavailable: " .. tostring(reason))
    return list
end

local list = plan_edges(3, 4)
assert(#list == 3, "synthetic rope plan should have three edges")
local grab, climb, leave = list[1], list[2], list[3]
assert(grab.kind == "rope_grab" and climb.kind == "rope_climb" and leave.kind == "rope_leave",
    "unexpected synthetic rope plan")

local training = assert(require("lib.movement.graph").build({navigation = dofile("bot/test/fixtures/map_104040000.lua")}, 104040000))
local high = assert(terrain.plan(training, 1, 6, {start_x = 630, goal_x = 630}))[1]
assert(high.kind == "rope_grab" and high.destination == 675)

-- 长绳跳向较低的窄台，再从台沿跳抓另一根绳。镜像和整体平移都不影响选择。
for _, sign in ipairs({1, -1}) do
    local function platform(i, a, b, y)
        if sign < 0 then a, b = -b, -a end
        return {index = i, left = a, right = b, open_left = true, open_right = true, segments = {a,b,y,y}}
    end
    local nav = {model = graph.model, terrain_left = -1400, terrain_right = 1400, walls = {90*sign,-95,-53},
        platforms = {platform(1,-1300,100,540), platform(2,90,166,205), platform(3,270,470,20)},
        ropes = {{index=1,x=0,y1=0,y2=480,platforms={1,540}},
            {index=2,x=230*sign,y1=-80,y2=400,platforms={}}},
        candidates = {walk={},step={},drop={},jumpup={},rope={}}}
    local g = assert(require("lib.movement.graph").build({navigation=nav}, 1))
    local options = {start_x=-1200*sign, speed=125, max_jump_height=77, current_attributes=true}
    local path = assert(terrain.plan(g,1,3,options))
    local side
    for i, e in ipairs(path) do
        if e.kind == "rope_grab" and e.from == 2 then
            assert(path[i-1].kind == "rope_leave" and path[i-1].to == 2)
            side = e
        end
    end
    assert(side and side.directional_launch)
    nav.walls = {20*sign,-95,-53}
    local blocked = assert(require("lib.movement.graph").build({navigation=nav}, 1))
    assert(not terrain.plan(blocked,1,3,options), "同样的悬墙移近，离绳时尚未落到墙底以下")
end

local function across(left, axis, target_x, target_y)
    local nav = {model=graph.model, terrain_left=-300, terrain_right=400, walls={},
        platforms={{index=1,left=left,right=0,open_left=true,open_right=true,segments={left,0,0,0}},
            {index=2,left=target_x,right=target_x+140,open_left=true,open_right=true,
                segments={target_x,target_x+140,target_y,target_y}}},
        ropes={{index=1,x=axis,y1=-20,y2=60,platforms={}}},
        candidates={walk={},step={},drop={},jumpup={},rope={}}}
    return assert(require("lib.movement.graph").build({navigation=nav}, 1))
end
local normal = {speed=125,max_jump_height=77,current_attributes=true}
local path = assert(terrain.plan(across(-150,50,110,100),1,2,normal))
assert(path[1].kind=="rope_grab", "有合理的下降绳通路时不能先尝试超程横跳")
local narrow = across(-16,50,110,100)
assert(not terrain.plan(narrow,1,2,{blocked={["1:2"]=true}}), "助跑距离不足不能按绳节点反复选边")

print("movement M3 rope tests passed")
