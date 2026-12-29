local terrain = require("lib.terrain")
local synthetic = dofile("bot/test/fixtures/synthetic.lua")
local function assert_provenance(path, label)
    for index,edge in ipairs(path) do
        assert(type(edge.provenance)=="string" and edge.provenance~="",
            string.format("%s edge %d (%s) must identify its source",label,index,tostring(edge.kind)))
    end
end
local real = dofile("bot/test/fixtures/map_102000000.lua")
local route_map = assert(terrain.build(dofile("bot/test/fixtures/map_100030000.lua").navigation))
assert(terrain.platform_at(route_map, -947, -865, 70) == 33, "east00 must resolve to platform 33")
for _, from in ipairs({5, 69, 71}) do
    local route = assert(terrain.plan(route_map, from, 33, {speed=125, max_jump_height=77.00625}))
    assert(#route > 0 and route[1].from == from and route[#route].to == 33)
    assert_provenance(route,"route_map "..from.."->33")
end
local route69 = assert(terrain.plan(route_map, 69, 33, {speed=125, max_jump_height=77.00625}))
assert(route69[1].kind == "jumpup" and route69[1].from == 69 and route69[1].to == 67
    and route69[1].x == -3285 and route69[1].destination == -3269)
assert(route69[1].directional_launch and route69[1].directional_launch.mode=="jumpup"
    and route69[1].directional_launch.source.platform==69
    and route69[1].directional_launch.source.x==route69[1].x
    and route69[1].directional_launch.target.platform==67
    and route69[1].directional_launch.target.node==67
    and route69[1].directional_launch.target.x==route69[1].destination
    and route69[1].directional_launch.model_speed==125
    and route69[1].directional_launch.min_speed==100,
    "native directional jumpups must carry the planner launch contract")
-- Read-only GUI captures contain only navigation and scene identity. Check that
-- each requested travel map is accepted by the production planner.
for _,map_id in ipairs({100000000,100000100,100010000,100040000,103020000,104040001}) do
    local fixture=dofile("bot/test/fixtures/map_"..map_id..".lua")
    assert(fixture.map_id==map_id)
    local captured=assert(terrain.build(fixture.navigation))
    assert(#captured.platforms>0 and terrain.plan(captured,1,1))
end

-- Current-main counterexamples are retained as static planner facts, not claimed movement outcomes.
local town=assert(terrain.build(dofile("bot/test/fixtures/map_100040000.lua").navigation))
local town_landing,town_match=terrain.platform_at(town,85,1037,20,true)
assert(town_landing==15 and town_match.distance<0.1 and #town_match.candidates==1)
local town_jump=assert(terrain.plan(town,25,27,{speed=125,max_jump_height=77.00625}))
assert(#town_jump==1 and town_jump[1].kind=="horizontal_jump" and town_jump[1].from==25
    and town_jump[1].to==27 and town_jump[1].provenance=="derived_horizontal")
local town_launch=town_jump[1].directional_launch
assert(town_launch and town_launch.mode=="horizontal_jump" and town_launch.sign==-1
    and town_launch.source.platform==25 and town_launch.source.x==town_jump[1].x
    and math.abs(town_launch.source.y-893.61538461538)<0.001
    and town_launch.target.platform==27 and town_launch.target.node==27
    and town_launch.target.x==town_jump[1].destination
    and math.abs(town_launch.target.y-885.76595744681)<0.001
    and town_launch.direction=="left" and town_launch.launch_x==182 and town_launch.start_x==282
    and town_launch.corridor_left==174 and town_launch.corridor_right==484
    and town_launch.available_distance==294 and town_launch.runup_distance==100
    and town_launch.model_speed==125 and town_launch.min_speed==100,
    "town horizontal geometry and movement model must be carried by the planned edge")
local forest=assert(terrain.build(dofile("bot/test/fixtures/map_103020000.lua").navigation))
assert(terrain.platform_at(forest,2412,575,70)==3 and terrain.platform_at(forest,4618,334,70)==5)
local forest_path=assert(terrain.plan(forest,3,5,{speed=125,max_jump_height=77.00625}))
local forest_rejected={}
local forest_safe=assert(terrain.plan(forest,3,5,{speed=125,max_jump_height=77.00625,
    drop_policy="conservative",drop_rejections=forest_rejected}))
local function forest_bridge(path)
    for _,edge in ipairs(path) do
        if edge.from==1 and edge.to==4 then return edge end
    end
end
for _,path in ipairs({forest_path,forest_safe}) do
    local bridge=assert(forest_bridge(path))
    assert(path[1].from==3 and path[#path].to==5 and bridge.kind=="horizontal_jump"
        and bridge.x==3541 and bridge.destination==3583.5 and bridge.rise==-180
        and bridge.provenance=="native_drop_promoted" and bridge.directional_launch
        and bridge.directional_launch.mode=="horizontal_jump"
        and bridge.directional_launch.source.platform==1
        and bridge.directional_launch.target.platform==4,
        "the captured deep native fall must become an evidenced directional bridge")
    assert_provenance(path,"forest 3->5")
end
assert(forest_rejected.count==1 and forest_rejected.first.from==13 and forest_rejected.first.to==11,
    "conservative planning still rejects the unproven 13->11 drop")
-- #986: exercise the movement graph, not the legacy planner's whole-rope edges.
do
    local fixture = dofile("bot/test/fixtures/map_103020000.lua")
    local graph = assert(require("lib.movement.graph").build(fixture, fixture.map_id))
    local east, west = terrain.platform_at(graph, 4618, 335, 20), terrain.platform_at(graph, 2412, 575, 20)
    assert(east == 5 and west == 3)
    local options = {allow_overhead_drop = true, allow_walkoff_drop = true, action_penalty = 0.75,
        current_attributes = true, blocked = {}, max_jump_height = 77.00625}
    for _, speed in ipairs({125, 140, 160, 175}) do
        options.speed = speed
        for _, from in ipairs({east, west}) do
            local to = from == east and west or east
            options.start_x, options.goal_x = from == east and 4618 or 2412, to == east and 4618 or 2412
            local path = assert(terrain.plan(graph, from, to, options))
            local node, bridge = from, nil
            for _, edge in ipairs(path) do
                assert(edge.from == node and graph.supported_edges[edge.kind])
                node = edge.to
                local launch = edge.directional_launch
                if edge.kind == "horizontal_jump" then
                    assert(launch and not launch.unavailable and launch.start_x and launch.launch_x)
                end
                if edge.from == 6 and edge.to == 1 then bridge = edge end
            end
            assert(node == to)
            if from == east then
                assert(bridge and bridge.kind == "horizontal_jump" and bridge.rise == -240
                    and bridge.directional_launch.carry and bridge.directional_launch.direction == "left")
            else
                assert(forest_bridge(path), "the established west-to-east bridge must remain available")
            end
        end
    end
    options.start_x, options.goal_x = 4618, 2412
    local function rejected(label)
        local path, reason = terrain.plan(graph, east, west, options)
        assert(not path and reason == "no_path", label)
    end
    options.blocked["6:1"] = true
    rejected("a failed bridge cannot be used again")
    options.blocked["6:1"] = nil
    options.speed = nil
    rejected("do not substitute the fallback speed")
    options.speed, options.max_jump_height = 125, nil
    rejected("do not substitute the static jump height")
    options.max_jump_height = 77.00625
    -- All three obstacles are past the steering point (3522.5), but within the flight.
    local landing, source = graph.platforms[1], graph.platforms[6]
    local segments = landing.segments
    landing.segments = {3490, 3549, 575, 575}
    rejected("the native steering point alone is not a landing strip")
    landing.segments = segments
    local walls = graph.walls
    graph.walls = {3460, 380, 490, table.unpack(walls)}
    rejected("a wall in the descent must block the bridge")
    graph.walls = walls
    -- A new platform may supply a detour, but the direct fall cannot skip it.
    local extra = #graph.platforms + 1
    graph.platforms[extra] = {index=extra, left=3450, right=3470, segments={3450,3470,450,450}}
    for _, edge in ipairs(terrain.plan(graph, east, west, options) or {}) do
        assert(edge.from ~= 6 or edge.to ~= 1, "an intermediate platform can intercept the descent")
    end
    graph.platforms[extra] = nil
    source.segments = {3561, 3584, 335, 335, 3590, 4179, 335, 335}
    rejected("a disconnected runup cannot launch")
end
-- A native deep-fall candidate is not executable when a third platform at the
-- source height intercepts the jump before the declared target.
local market=assert(terrain.build(dofile("bot/test/fixtures/map_100030000.lua").navigation))
local intercepted=assert(terrain.plan(market,33,31,{speed=125,max_jump_height=77.00625,
    blocked={["35:31"]=true}}))
for _,edge in ipairs(intercepted) do
    assert(not (edge.from==33 and edge.to==31 and edge.provenance=="native_drop_promoted"),
        "P35 must intercept the captured P33->P31 deep-fall candidate")
end
assert(terrain.platform_at(market,-1697.5,-865,20)==35)

local construction=assert(terrain.build(dofile("bot/test/fixtures/map_103010000.lua").navigation))
assert(terrain.platform_at(construction,445,696,20)==32)
assert(terrain.platform_at(construction,1530,1618,70)==39)
local direct=assert(terrain.plan(construction,32,39,{blocked={}}))
assert(#direct==3 and direct[1].from==32 and direct[1].to==31
    and direct[2].from==31 and direct[2].to==5
    and direct[3].from==5 and direct[3].to==39,
    "an 810px downjump must use the existing chain of shallower landings")
local alternative=assert(terrain.plan(construction,32,39,{blocked={["32:39"]=true}}))
assert(#alternative==#direct)
for index,edge in ipairs(alternative) do
    assert(edge.kind=="downjump" and edge.provenance=="derived_downjump"
        and edge.from==direct[index].from and edge.to==direct[index].to and edge.rise<600)
end

-- #719: the captured Perion P12 source formerly selected two rejected 612px
-- and 685px drops. Both targets now begin with the same shallower P75 landing,
-- and the real in02-to-in01 leg remains routable without a deep downjump.
do
    local perion=assert(terrain.build(dofile("bot/test/fixtures/map_102000000.lua").navigation))
    for _,target in ipairs({49,53}) do
        local path=assert(terrain.plan(perion,12,target,{speed=125,max_jump_height=77.00625,
            drop_policy="conservative"}))
        assert(path[1].kind=="downjump" and path[1].from==12 and path[1].to==75
            and path[1].x==1527 and math.abs(path[1].rise-518.64736546636)<0.001,
            "captured Perion deep target must start through the supported intermediate floor")
        for _,edge in ipairs(path) do
            assert(edge.kind~="downjump" or edge.rise<600,
                "captured Perion replacement path must exclude deep downjumps")
        end
    end
    local perion_portal=assert(terrain.plan(perion,17,47,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative"}))
    assert(#perion_portal==6 and perion_portal[5].from==12 and perion_portal[5].to==75
        and perion_portal[6].from==75 and perion_portal[6].to==47
        and math.abs(perion_portal[6].rise-374.40740740741)<0.001,
        "Perion in02-to-in01 keeps a fully supported replacement route")
end
-- From narrow P14 the old route to the real east00 portal tried to jump to
-- P15 even though that jump's planner contract already rejected its runup.
local east00 = assert(terrain.plan(construction,14,39,{speed=125,max_jump_height=77.00625,
    drop_policy="conservative"}))
assert(east00[1].from == 14 and east00[#east00].to == 39)
for _, edge in ipairs(east00) do
    assert(not edge.directional_launch or not edge.directional_launch.unavailable,
        "routing to east00 must not choose a known non-executable jump")
end
-- Exercise ordinary exit approaches from the entrance and plausible later
-- landings. All paths must connect and avoid known-impossible launch contracts.
for _, sample in ipairs({
    {100030000, -947, -865, {5, 69, 71}},
    {103010000, 1530, 1618, {14, 24, 32, 50, 5}},
    {103020000, 4618, 334, {3, 8, 4}},
}) do
    local map, x, y, starts = table.unpack(sample)
    local graph = assert(terrain.build(dofile("bot/test/fixtures/map_" .. map .. ".lua").navigation))
    local goal = assert(terrain.platform_at(graph, x, y, graph.model.stand_height))
    for _, start in ipairs(starts) do
        local label = string.format("map=%d, exit=(%d,%d), from=%d", map, x, y, start)
        local path = assert(terrain.plan(graph, start, goal, {speed=125,max_jump_height=77.00625,
            drop_policy="conservative"}), label)
        local cursor = start
        for _, edge in ipairs(path) do
            assert(edge.from == cursor, label)
            if edge.kind == "jumpup" or edge.kind == "horizontal_jump" then
                assert(not edge.directional_launch or not edge.directional_launch.unavailable, label)
            end
            cursor = edge.to
        end
        assert(cursor == goal, label)
    end
end
local shop = dofile("bot/test/fixtures/map_100000102.lua")
local shop_graph = assert(terrain.build(shop.navigation))
local old_shop = assert(terrain.plan(shop_graph, 6, 23, {speed = 125, max_jump_height = 77.00625}))
local rejected = {}
local safe_shop = assert(terrain.plan(shop_graph, 6, 23, {speed = 125, max_jump_height = 77.00625,
    drop_policy = "conservative", drop_rejections = rejected}))
assert(#old_shop == 4 and old_shop[2].kind == "drop" and old_shop[2].from == 15 and old_shop[2].to == 18,
    "the known unproven edge remains in default planning")
assert(#safe_shop == 6 and rejected.count > 0, "opt-in policy plans the known alternate route")
for _, edge in ipairs(safe_shop) do
    assert(not (edge.kind == "drop" and edge.from == 15 and edge.to == 18), "reject unproven shop drop")
end
for from=1,#shop_graph.platforms do
    for to=1,#shop_graph.platforms do
        if from ~= to then
            local default = terrain.plan(shop_graph, from, to, {speed=125,max_jump_height=77.00625})
            local conservative = terrain.plan(shop_graph, from, to, {speed=125,max_jump_height=77.00625,drop_policy="conservative"})
            assert(not default or conservative, string.format("shop path regression %d->%d",from,to))
        end
    end
end
local shop_path = assert(terrain.plan(shop_graph, 6, 13, {speed = 125, max_jump_height = 77.00625}))
assert(#shop_path > 1, "shop route must avoid the intercepted direct drop")
for _, edge in ipairs(shop_path) do
    assert(not (edge.kind == "drop" and edge.from == 6 and edge.to == 13 and edge.x == 99),
        "shop platform 14 intercepts the observed 6->13 drop")
end

local graph, reason = terrain.build(synthetic.navigation)
assert(graph and reason == nil, "synthetic navigation must build: " .. tostring(reason))
assert(graph.navigation == synthetic.navigation, "graph must retain the original navigation reference")
assert(graph.platforms == synthetic.navigation.platforms, "platforms must retain the native 1-based array")
assert(graph.walls == synthetic.navigation.walls and graph.ropes == synthetic.navigation.ropes
    and graph.candidates == synthetic.navigation.candidates and graph.model == synthetic.navigation.model,
    "graph must retain native navigation fields")
assert(terrain.platform_at(graph, 50, 100, 0) == 1, "flat platform position must match")
assert(terrain.platform_at(graph, 100, 100, 0) == 1, "platform edge must be inclusive")
assert(terrain.platform_at(graph, -1, 100, 25) == nil, "position outside all platforms must not match")
assert(terrain.platform_at(graph, 260, 90, 5) == nil, "position above the rope must not be mistaken for a platform")
assert(terrain.platform_at(graph, 50, 100, -1) == nil, "negative tolerance must not match")

local function navigation_with_platforms(platforms)
    return {
        model = synthetic.navigation.model,
        terrain_left = synthetic.navigation.terrain_left,
        terrain_right = synthetic.navigation.terrain_right,
        platforms = platforms,
        walls = synthetic.navigation.walls,
        ropes = {},
        candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}},
    }
end

do
    assert(next(graph.foothold_platform) == nil, "legacy navigation has no authoritative foothold IDs")
    local platforms = {
        {index=1,left=629,right=950,open_left=true,open_right=true,
            segments={629,811,598,594,811,900,594,590,900,950,590,588},foothold_ids={83,108,113}},
        {index=2,left=631,right=813,open_left=true,open_right=true,
            segments={631,813,598,594},foothold_ids={84}},
        {index=3,left=631,right=813,open_left=true,open_right=true,
            segments={631,813,598,594},foothold_ids={85}},
        {index=4,left=0,right=80,open_left=true,open_right=true,
            segments={0,20,0,0,20,40,0,0,40,60,0,0,60,80,0,0},foothold_ids={0,-3,1.5,9007199254740992}},
        {index=5,left=0,right=60,open_left=true,open_right=true,
            segments={0,30,10,10,30,60,10,10},foothold_ids={202,202}},
        {index=6,left=0,right=60,open_left=true,open_right=true,
            segments={0,30,20,20,30,60,20,20},foothold_ids={201,203}},
        {index=7,left=0,right=60,open_left=true,open_right=true,
            segments={0,30,30,30,30,60,30,30},foothold_ids={201,204}},
    }
    local mapped = assert(terrain.build(navigation_with_platforms(platforms))).foothold_platform
    assert(mapped[83] == 1 and mapped[108] == 1 and mapped[113] == 1)
    assert(mapped[84] == 2 and mapped[85] == 3, "coincident segments retain distinct source IDs")
    assert(mapped[0] == nil and mapped[-3] == nil and mapped[1.5] == nil and mapped[9007199254740992] == nil)
    assert(mapped[201] == nil and mapped[202] == nil and mapped[203] == 6 and mapped[204] == 7,
        "a repeated source ID must stay unknown without discarding unrelated unique IDs")
    platforms[1].foothold_ids = {[2]=83}
    local rebuilt = assert(terrain.build(navigation_with_platforms(platforms))).foothold_platform
    assert(rebuilt[83] == nil and rebuilt[84] == 2 and mapped[83] == 1,
        "malformed optional metadata neither becomes an ID map nor reuses an earlier graph's IDs")
end

local match_graph=assert(terrain.build(navigation_with_platforms({
    {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
    {index=2,left=0,right=100,open_left=true,open_right=true,segments={0,100,120,120}},
})))
local matched_index,matched_detail=terrain.platform_at(match_graph,50,110,20,true)
assert(matched_index==1 and matched_detail.index==1 and matched_detail.distance==10
    and matched_detail.ambiguous and #matched_detail.candidates==2
    and matched_detail.candidates[2].index==2,
    "platform_at must keep the lowest-index tie while exposing match details")
local invalid_index,invalid_detail=terrain.platform_at(match_graph,50,110,-1,true)
assert(invalid_index==nil and invalid_detail==nil, "invalid platform queries remain compatible")
local plain_index,plain_detail=terrain.platform_at(match_graph,50,110,20)
local nontrue_index,nontrue_detail=terrain.platform_at(match_graph,50,110,20,"details")
assert(plain_index==1 and plain_detail==nil and nontrue_index==1 and nontrue_detail==nil,
    "only the internal true flag may request details; ordinary callers retain the old return shape")

local segmented_match=assert(terrain.build(navigation_with_platforms({
    {index=1,left=0,right=100,open_left=true,open_right=true,
        segments={0,50,100,100,50,100,112,112}},
    {index=2,left=0,right=100,open_left=true,open_right=true,segments={0,100,130,130}},
})))
local segmented_index,segmented_detail=terrain.platform_at(segmented_match,50,110,25,true)
assert(segmented_index==1 and segmented_detail.distance==2 and segmented_detail.height==112
    and segmented_detail.segment_index==5 and #segmented_detail.candidates==2
    and segmented_detail.candidates[1].index==1 and segmented_detail.candidates[1].distance==2
    and segmented_detail.candidates[2].index==2 and segmented_detail.candidates[2].distance==20,
    "details sort platforms by distance and retain only the closest segment per platform")

local function graph_for_candidate(kind, values)
    local platforms = synthetic.navigation.platforms
    if kind == "drop" then
        platforms = {
            {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
            {index=2,left=100,right=180,open_left=true,open_right=true,segments={100,180,140,140}},
        }
    end
    local navigation = navigation_with_platforms(platforms)
    navigation.ropes = kind == "drop" and {} or synthetic.navigation.ropes
    navigation.candidates[kind] = values
    return assert(terrain.build(navigation))
end

-- 废都楼梯：P117→P111 只高 13 像素，但 x=438 是封闭台沿。可原地跳到上层 P109。
do
    local nav = navigation_with_platforms({
        {index=1,left=438,right=478,open_left=false,open_right=true,segments={438,478,-465,-465}},
        {index=2,left=361,right=426,open_left=true,open_right=true,segments={361,426,-478,-478}},
        {index=3,left=340,right=458,open_left=true,open_right=true,segments={340,404,-502,-502,404,419,-502,-486,419,458,-486,-486}},
    })
    nav.walls = {438,-485,-465}
    nav.candidates.step = {1,2,444,416,13}
    nav.candidates.jumpup = {1,3,448,448,21}
    local stairs = assert(terrain.build(nav))
    local path = assert(terrain.plan(stairs, 1, 3, {start_x=438, speed=125, max_jump_height=77.00625}))
    assert(path[1].kind == "jumpup" and path[1].to == 3)
    for _, edge in ipairs(terrain.plan(stairs, 1, 2, {}) or {}) do
        assert(edge.kind ~= "step" or edge.from ~= 1, "walking into a closed lip cannot reach a higher stair")
    end
end

-- A lower platform reachable by drop must not use a cheaper rope shortcut.
local descent_nav = navigation_with_platforms({
    {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
    {index=2,left=100,right=180,open_left=true,open_right=true,segments={100,180,140,140}},
})
descent_nav.walls = {}
descent_nav.ropes = {{index=1,x=100,y1=100,y2=140,platforms={1,100,2,140}}}
descent_nav.candidates.drop = {1,2,100,120,40}
descent_nav.candidates.rope = {1,2,100,100,40,1}
local descent_graph = assert(terrain.build(descent_nav))
local descent = assert(terrain.plan(descent_graph,1,2))
assert(#descent==1 and descent[1].kind=="drop", "prefer a direct drop to rope descent")
local rope_fallback = assert(terrain.plan(descent_graph,1,2,{blocked={["1:2:drop"]=true}}))
assert(#rope_fallback>0 and rope_fallback[1].kind:match("rope"), "retain rope fallback")

local candidate_examples = {
    walk = {1, 2, 100, 120, 20},
    step = {1, 2, 100, 120, 20},
    jumpup = {1, 2, 90, 150, 20},
    drop = {1, 2, 90, 150, 40},
    rope = {3, 4, 260, 260, 40, 1},
}
for kind, values in pairs(candidate_examples) do
    local from, to = values[1], values[2]
    local candidate_graph = graph_for_candidate(kind, values)
    if kind == "rope" then
        -- 绳节点通道会生成更便宜的上下绳路径；这里只校验原生 rope 候选本身。
        candidate_graph.rope_nodes = nil
    end
    local planned = assert(terrain.plan(candidate_graph, from, to))
    assert(#planned == 1 and planned[1].kind == kind, kind .. " candidate must be plannable")
    assert(planned[1].from == from and planned[1].to == to
        and planned[1].x == values[3] and planned[1].destination == values[4]
        and planned[1].rise == values[5] and planned[1].provenance == "native_" .. kind,
        kind .. " edge metadata must be retained")
    if kind == "rope" then assert(planned[1].rope_index == values[6], "rope index must be retained") end
end
local high_step = assert(terrain.plan(graph_for_candidate("step", {1, 2, 100, 120, 63}), 1, 2))[1]
do
-- 同一平台多条绳时必须按实际起点 x 计费；只按平台中心会让规划绕到地图另一端的绳。
local rope_choice_nav = navigation_with_platforms({
    {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
    {index=2,left=1000,right=1100,open_left=true,open_right=true,segments={1000,1100,160,160}},
})
rope_choice_nav.walls = {}
rope_choice_nav.candidates.rope = {1,2,20,20,60,1, 1,2,80,80,60,2}
rope_choice_nav.ropes = {
    {index=1,x=20,y1=100,y2=160,platforms={1,100,2,160}},
    {index=2,x=80,y1=100,y2=160,platforms={1,100,2,160}},
}
local rope_choice_graph = assert(terrain.build(rope_choice_nav))
rope_choice_graph.rope_nodes = nil
local near_rope = assert(terrain.plan(rope_choice_graph,1,2,{start_x=95}))
assert(near_rope[1].kind == "rope" and near_rope[1].rope_index == 2,
    "planning must charge rope approach distance from the actual start x")
end
assert(high_step.kind == "jumpup" and high_step.rise == 63 and high_step.provenance == "native_step_promoted",
    "a native step above the step landing tolerance must use the supported jump executor")
local filtered_high_step, filtered_high_step_reason = terrain.plan(
    graph_for_candidate("step", {1, 2, 100, 120, 63}), 1, 2, {max_jump_height=50})
assert(filtered_high_step == nil and filtered_high_step_reason == "no_path",
    "a converted high step must retain jump-height filtering")
local portal_navigation = navigation_with_platforms({
    {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
    {index=2,left=1000,right=1100,open_left=true,open_right=true,segments={1000,1100,100,100}},
    {index=3,left=2000,right=2100,open_left=true,open_right=true,segments={2000,2100,100,100}},
})
portal_navigation.walls = {}
portal_navigation.candidates.walk = {1,2,100,1000,0, 2,3,1100,2000,0}
local portal_graph = assert(terrain.build(portal_navigation))
portal_graph.shortcuts = {{kind="portal", shortcut_id="verified", from=1.0, to=3.0, x=50, y=100,
    destination=2050, target_y=100, map_id=1, name="source", target_name="target",
    activation="up", trigger_cost=0.2, timeout=3, landing_radius=40}}
local portal_path = assert(terrain.plan(portal_graph, 1, 3, {speed=100}))
assert(#portal_path == 1 and portal_path[1].kind == "portal" and portal_path[1].shortcut_id == "verified"
    and portal_path[1].provenance=="verified_shortcut",
    "a verified low-cost shortcut must be preferred")
local portal_fallback = assert(terrain.plan(portal_graph, 1, 3,
    {speed=100, blocked={["1:3:portal"]=true}}))
assert(#portal_fallback == 2 and portal_fallback[1].kind == "walk" and portal_fallback[2].kind == "walk"
    and portal_fallback[1].provenance=="native_walk" and portal_fallback[2].provenance=="native_walk",
    "blocking a portal must retain ordinary physical edges")
local raw_portal_fallback = assert(terrain.plan(portal_graph, 1, 3,
    {speed=100, blocked={["1.0:3.0:portal"]=true}}))
assert(#raw_portal_fallback == 2 and raw_portal_fallback[1].kind == "walk",
    "kind-specific blocked keys retain float navigation compatibility")
portal_graph.shortcuts[1].trigger_cost = 30
local physical_path = assert(terrain.plan(portal_graph, 1, 3, {speed=100}))
assert(#physical_path == 2 and physical_path[1].kind == "walk",
    "portal cost includes approach and must not force an unnecessary detour")

-- Identical topology and portal, opposite decisions based on the two actual ends.
do
    local wide_navigation = navigation_with_platforms({
        {index=1,left=0,right=3000,open_left=true,open_right=true,segments={0,3000,100,100}},
        {index=2,left=3000,right=6000,open_left=true,open_right=true,segments={3000,6000,100,100}},
        {index=3,left=6000,right=9000,open_left=true,open_right=true,segments={6000,9000,100,100}},
    })
    wide_navigation.walls = {}
    wide_navigation.candidates.walk = {1,2,3000,3000,0, 2,3,6000,6000,0}
    local wide = assert(terrain.build(wide_navigation))
    wide.shortcuts = {{kind="portal",shortcut_id="verified_wide",from=1,to=3,x=100,y=100,
        destination=8900,target_y=100,map_id=1,name="source",target_name="landing",
        activation="up",trigger_cost=0.2}}
    local near_portal = assert(terrain.plan(wide, 1, 3, {speed=100,start_x=100,goal_x={[3]=8900}}))
    assert(#near_portal == 1 and near_portal[1].shortcut_id == "verified_wide",
        "standing at a verified shortcut must not pay the two platform-center approaches")
    local near_seams = assert(terrain.plan(wide, 1, 3, {speed=100,start_x=2990,goal_x={[3]=6010}}))
    assert(#near_seams == 2 and near_seams[1].kind == "walk" and near_seams[2].kind == "walk",
        "count the distance to each next action and the final exit before choosing a shortcut")
    local fallback = assert(terrain.plan(wide, 1, 3,
        {speed=100,start_x=100,goal_x={[3]=8900},blocked={["1:3:portal"]=true}}))
    assert(#fallback == 2 and fallback[1].kind == "walk", "positioned routing honors the existing blocked-edge policy")
    local ranked, _, chosen = terrain.plan(wide, 1, nil,
        {speed=100,start_x=100,goal_x={[2]=3100,[3]=8900},target_platforms={[2]=1,[3]=2}})
    assert(chosen == 2 and #ranked == 1 and ranked[1].kind == "walk",
        "endpoint costs must not replace an explicitly preferred safe landing platform with another target tier")
end

local horizontal_navigation = navigation_with_platforms({
    {index=1,left=0,right=40,open_left=true,open_right=true,segments={0,40,100,100}},
    {index=2,left=64,right=104,open_left=true,open_right=true,segments={64,104,100,100}},
})
horizontal_navigation.walls = {}
local horizontal_graph = assert(terrain.build(horizontal_navigation))
local horizontal_path = assert(terrain.plan(horizontal_graph, 1, 2))
assert(#horizontal_path == 1 and horizontal_path[1].kind == "horizontal_jump"
    and horizontal_path[1].from == 1 and horizontal_path[1].to == 2
    and horizontal_path[1].destination > horizontal_graph.platforms[2].left
    and horizontal_path[1].provenance=="derived_horizontal",
    "a clear 24px horizontal gap must create a supported jump edge")
local horizontal_launch=horizontal_path[1].directional_launch
assert(horizontal_launch and horizontal_launch.mode=="horizontal_jump"
    and horizontal_launch.launch_x==32 and horizontal_launch.start_x==8
    and horizontal_launch.runup_distance==24 and horizontal_launch.available_distance==24,
    "derived horizontal edges must select their runup inside the same source corridor")

-- 废都末段几何：普通速度从台内起跳跨不过 64px 且高 33px 的缺口，也不能从相同
-- 台沿走落到仅低 24px 的窄台。存在通往上层的其它路线时不优先尝试这两种动作。
do
    local nav = navigation_with_platforms({
        {index=1,left=675,right=800,open_left=true,open_right=true,segments={675,800,-54,-54}},
        {index=2,left=864,right=885,open_left=true,open_right=true,segments={864,885,-87,-87}},
        {index=3,left=865,right=886,open_left=true,open_right=true,segments={865,886,-30,-30}},
    })
    nav.walls = {}
    nav.candidates.drop = {1,3,792,865,24}
    nav.candidates.jumpup = {3,2,875,875,57}
    local g = assert(terrain.build(nav))
    g.shortcuts = {{kind="portal", shortcut_id="detour", from=1, to=2, x=700, y=-54,
        destination=875, target_y=-87, name="lower", target_name="upper", map_id=1, activation="up", trigger_cost=30}}
    local o = {speed=125, max_jump_height=77.00625, allow_walkoff_drop=true}
    assert(terrain.plan(g,1,2,o)[1].kind == "portal")
    o.speed, o.max_jump_height = 175, 110.889
    assert(terrain.plan(g,1,2,o)[1].kind == "horizontal_jump")
end

-- Ellinia #730 reduced to the original end segments. The 73px uphill
-- gap falls outside the ordinary reference, but is still a legal fallback.
for _, sign in ipairs({1, -1}) do
    local function strip(index,x1,x2,y1,y2)
        if sign < 0 then x1,x2,y1,y2=-x2,-x1,y2,y1 end
        return {index=index,left=x1,right=x2,open_left=true,open_right=true,segments={x1,x2,y1,y2}}
    end
    local function portal(from,to,x,destination,source_y,target_y)
        return {kind="portal",shortcut_id="reference_detour",from=from,to=to,x=x*sign,y=source_y,
            destination=destination*sign,target_y=target_y,map_id=1,name="source",target_name="target",
            activation="up",trigger_cost=30}
    end
    local nav=navigation_with_platforms({strip(1,-475,-439,7,-6),strip(2,-660,-548,-52,-53),
        strip(3,-200,-100,110,110)})
    local graph=assert(terrain.build(nav))
    graph.shortcuts={portal(1,2,-463,-560,2.66666666667,-52.892857142857),
        portal(2,1,-560,-463,-52.892857142857,2.66666666667)}
    local options={speed=125,max_jump_height=77.00625,drop_policy="conservative"}
    local uphill=assert(terrain.plan(graph,1,2,options))
    assert(#uphill==1 and uphill[1].kind=="portal", "prefer avoiding the uphill gap over its lower old cost")
    local downhill=assert(terrain.plan(graph,2,1,options))
    assert(#downhill==1 and downhill[1].provenance=="derived_horizontal" and downhill[1].rise<0,
        "a downhill jump across the same gap keeps its old cost preference")
    options.blocked={["1:2:portal"]=true}
    local fallback=assert(terrain.plan(graph,1,2,options))
    assert(#fallback==1 and fallback[1].provenance=="derived_horizontal"
        and fallback[1].x==-467*sign and fallback[1].destination==-556*sign,
        "fall back to the unchanged edge when no reference-preferred path exists")
    options.blocked["1:2:horizontal_jump"]=true
    local blocked,reason=terrain.plan(graph,1,2,options)
    assert(blocked==nil and reason=="no_path", "fallback cannot resurrect a blocked edge")
    options.blocked["1:2:horizontal_jump"]=nil
    graph.walls={-510*sign,-150,120}
    local walled,wall_reason=terrain.plan(graph,1,2,options)
    assert(walled==nil and wall_reason=="no_path", "fallback still respects geometric clearance")
    graph.walls={}

    graph.shortcuts={portal(1,3,-463,-150,2.66666666667,110)}
    options.start_x=-463*sign
    options.goal_x={[2]=-556*sign,[3]=-150*sign}
    options.target_platforms={[2]=1,[3]=2}
    local ranked,_,target=terrain.plan(graph,1,nil,options)
    assert(ranked and target==2 and ranked[1].provenance=="derived_horizontal",
        "reference preference cannot replace a better-ranked reachable target")
    options.target_platforms[3]=1
    local tied,_,same_rank=terrain.plan(graph,1,nil,options)
    assert(tied and same_rank==3 and tied[1].kind=="portal",
        "avoid the gap when another target of the same rank is reachable")

    local source=strip(1,-475,-375,100,160)
    source.segments=sign>0 and {-475,-455,100,100,-455,-435,100,160,-435,-375,160,160}
        or {375,435,160,160,435,455,160,100,455,475,100,100}
    local boosted_graph=assert(terrain.build(navigation_with_platforms({source,strip(2,-660,-548,45,45)})))
    boosted_graph.shortcuts={portal(1,2,-463,-560,100,45)}
    local boosted=assert(terrain.plan(boosted_graph,1,2,{speed=125,max_jump_height=77.00625,
        drop_policy="conservative"}))
    assert(#boosted==1 and boosted[1].provenance=="derived_horizontal",
        "keep the old cost preference when an earlier runup slope could increase flight speed")
end

-- For a lower goal, a rope-free route keeps priority even when its uphill
-- hop exceeds the ordinary reference. Descending on a rope is still a fallback.
do
    local nav=navigation_with_platforms({
        {index=1,left=0,right=80,open_left=true,open_right=true,segments={0,80,100,100}},
        {index=2,left=156,right=240,open_left=true,open_right=true,segments={156,240,45,45}},
        {index=3,left=0,right=80,open_left=true,open_right=true,segments={0,80,160,160}},
    })
    nav.ropes={{index=1,x=40,y1=100,y2=160,platforms={1,100,3,160}}}
    nav.candidates.rope={1,3,40,40,60,1}
    local graph=assert(terrain.build(nav))
    graph.ropes={} -- isolate the native rope edge from derived climb chains
    graph.shortcuts={{kind="portal",shortcut_id="lower_goal",from=2,to=3,x=180,y=45,
        destination=40,target_y=160,map_id=1,name="source",target_name="target",activation="up",trigger_cost=30}}
    local options={speed=125,max_jump_height=77,drop_policy="conservative",blocked={["1:3:downjump"]=true}}
    local preferred=assert(terrain.plan(graph,1,3,options))
    assert(#preferred==2 and preferred[1].provenance=="derived_horizontal" and preferred[1].to==2
        and preferred[2].kind=="portal", "jump reference cannot outrank the original preference against descending rope")
    options.blocked["1:2:horizontal_jump"]=true
    local fallback=assert(terrain.plan(graph,1,3,options))
    assert(#fallback==1 and fallback[1].kind=="rope" and fallback[1].rise>0,
        "use the descending rope when there is no other path")
end

do
    local perion=assert(terrain.build(dofile("bot/test/fixtures/map_102000000.lua").navigation))
    local terrace=assert(terrain.platform_at(perion,1716,668.82417582418,20))
    for _, pair in ipairs({{123,114},{27,17},{75,terrace}}) do
        local path=assert(terrain.plan(perion,pair[1],pair[2],{speed=125,max_jump_height=77.00625,
            drop_policy="conservative"}))
        assert(#path==1 and path[1].provenance=="derived_horizontal",
            "keep the Perion #724 and #721 direct jumps using captured terrain")
    end
end
local narrow_navigation=navigation_with_platforms({
    {index=1,left=0,right=24,open_left=true,open_right=true,segments={0,24,100,100}},
    {index=2,left=48,right=88,open_left=true,open_right=true,segments={48,88,100,100}},
})
narrow_navigation.walls={}
local narrow_path, narrow_reason = terrain.plan(assert(terrain.build(narrow_navigation)), 1, 2)
assert(narrow_path == nil and narrow_reason == "no_path",
    "an approach that the jump executor always rejects must not certify reachability")

-- With a lower launch strip, downjump then jump across instead of selecting the
-- cheaper direct edge that has only 8px of usable runup.
narrow_navigation.platforms[3] = {
    index=3,left=-60,right=44,open_left=true,open_right=true,segments={-60,44,135,135},
}
narrow_navigation.terrain_left = -60
local detour_graph = assert(terrain.build(narrow_navigation))
local detour = assert(terrain.plan(detour_graph, 1, 2, {drop_policy="conservative"}))
assert(#detour == 2 and detour[1].kind == "downjump" and detour[1].to == 3
    and detour[2].kind == "horizontal_jump" and detour[2].to == 2
    and detour[2].directional_launch and not detour[2].directional_launch.unavailable,
    "a feasible detour must beat a direct jump with no usable runup")
local blocked_detour, blocked_detour_reason = terrain.plan(detour_graph, 1, 2,
    {drop_policy="conservative", blocked={["1:3:downjump"]=true}})
assert(blocked_detour == nil and blocked_detour_reason == "no_path",
    "blocking the feasible detour must not resurrect the non-executable jump")

-- The native candidate's geometry does not override the directional executor's
-- approach requirement, whether it was originally a jump or promoted from a step.
narrow_navigation.platforms[3] = nil
narrow_navigation.platforms[2].segments = {48,88,55,55}
for _, kind in ipairs({"jumpup", "step"}) do
    narrow_navigation.candidates[kind] = {1,2,18,54,45}
    local path, reason = terrain.plan(assert(terrain.build(narrow_navigation)), 1, 2)
    assert(path == nil and reason == "no_path", "native " .. kind .. " must also require a usable runup")
    narrow_navigation.candidates[kind] = {}
end
local ceiling_navigation = navigation_with_platforms({
    {index=1,left=0,right=40,open_left=true,open_right=true,segments={0,40,100,100}},
    {index=2,left=64,right=104,open_left=true,open_right=true,segments={64,104,100,100}},
    {index=3,left=40,right=64,open_left=true,open_right=true,segments={40,64,50,50}},
})
ceiling_navigation.walls = {}
local ceiling_path, ceiling_reason = terrain.plan(assert(terrain.build(ceiling_navigation)), 1, 2)
assert(ceiling_path == nil and ceiling_reason == "no_path",
    "a platform intruding into the jump clearance envelope must prevent the edge")

-- Shop capture: the higher floor intercepts the planned descent to the lower floor.
local drop_occlusion = navigation_with_platforms({
    {index=1,left=91,right=174,open_left=true,open_right=true,segments={91,174,57,57}},
    {index=2,left=61,right=108,open_left=true,open_right=true,segments={61,108,120,120}},
    {index=3,left=59,right=109,open_left=true,open_right=true,segments={59,109,72,73}},
})
drop_occlusion.walls = {}
drop_occlusion.candidates.drop = {1,2,99,74,63}
local drop_graph = assert(terrain.build(drop_occlusion))
local shadowed_drop = terrain.plan(drop_graph, 1, 2, {blocked={["1:3"]=true}})
assert(not shadowed_drop, "intermediate floor must reject a drop even when its bounding corridor overlaps")
drop_occlusion.platforms[3] = {index=3,left=0,right=50,open_left=true,open_right=true,segments={0,50,72,73}}
local open_drop = assert(terrain.plan(drop_graph, 1, 2))[1]
assert(open_drop.kind == "drop" and open_drop.from == 1 and open_drop.to == 2,
    "a floor outside the drop corridor must not reject the candidate")

local plan_graph = assert(terrain.build(synthetic.navigation))
local planned = assert(terrain.plan(plan_graph, 1, 4, {speed = 125, blocked = {}}))
assert(#planned >= 3, "synthetic path must use at least three edges")
assert(planned[1].kind == "walk" and planned[2].kind == "step"
    and planned[3].kind == "rope_grab" and planned[#planned].kind == "rope_leave",
    "A* must route through the rope channel instead of the native rope candidate")
assert(planned[1].from == 1 and planned[#planned].to == 4, "path endpoints must match the request")
for index = 1, #planned - 1 do
    assert(planned[index].to == planned[index + 1].from, "path edges must be continuous")
end
local repeated = assert(terrain.plan(plan_graph, 1, 4, {speed = 125, blocked = {}}))
assert(#repeated == #planned, "repeated planning must return the same edge count")
for index, edge in ipairs(planned) do
    assert(repeated[index].kind == edge.kind and repeated[index].from == edge.from
        and repeated[index].to == edge.to, "repeated planning must return the same edge sequence")
end
local nearest, nearest_reason, nearest_platform = terrain.plan(plan_graph, 1, nil,
    {speed = 125, target_platforms = {[2] = true, [4] = true}})
assert(nearest and nearest_reason == nil and nearest_platform == 2 and nearest[#nearest].to == 2,
    "multi-target planning must build one graph and stop at the cheapest reachable platform")
local ranked, _, ranked_platform = terrain.plan(plan_graph, 1, nil,
    {target_platforms = {[1] = 3, [2] = 2, [4] = 1}})
assert(ranked_platform == 4 and ranked[#ranked].to == 4, "a better rank outranks a cheaper reachable path")
ranked, _, ranked_platform = terrain.plan(plan_graph, 1, nil,
    {target_platforms = {[1] = 3, [2] = 2, [4] = 1}, blocked = {["2:3"] = true}})
assert(ranked_platform == 2 and ranked[#ranked].to == 2, "an unreachable better rank yields to a reachable target")
ranked, _, ranked_platform = terrain.plan(plan_graph, 1, nil,
    {target_platforms = {[1] = 3, [4] = 1}, blocked = {["1:2"] = true}})
assert(ranked_platform == 1 and #ranked == 0, "stay when only the current candidate is reachable")
local same_platform, same_reason = terrain.plan(plan_graph, 2, 2)
assert(same_platform and #same_platform == 0 and same_reason == "same_platform",
    "planning on one platform returns a successful zero-edge path")
local no_path, no_path_reason = terrain.plan(plan_graph, 1, 4, {blocked = {["1:2"] = true}})
assert(no_path == nil and no_path_reason == "no_path", "blocking all first-hop edges must report no_path")
local unreachable_path, unreachable_reason = terrain.plan(graph_for_candidate("walk", {}), 1, 2)
assert(unreachable_path == nil and unreachable_reason == "no_path", "a disconnected graph must report no_path")
local out_of_range_candidates = {walk = {999, 2, 0, 0, 0}, step = {}, jumpup = {}, drop = {}, rope = {}}
local out_of_range_path, out_of_range_reason = terrain.plan({
    model = synthetic.navigation.model,
    platforms = synthetic.navigation.platforms,
    candidates = out_of_range_candidates,
}, 1, 2)
assert(out_of_range_path == nil and out_of_range_reason == "no_path",
    "candidate edges with out-of-range platform indexes must be skipped")
local invalid_path, invalid_reason = terrain.plan(plan_graph, 0, 2)
assert(invalid_path == nil and invalid_reason == "invalid_platform", "invalid platform indices must be rejected")
invalid_path, invalid_reason = terrain.plan(plan_graph, 1, #plan_graph.platforms + 1)
assert(invalid_path == nil and invalid_reason == "invalid_platform", "out-of-range goal must be rejected")
local model_path, model_reason = terrain.plan({model = nil}, 1, 1)
assert(model_path == nil and model_reason == "model_unavailable", "missing model must report model_unavailable")

local filtered_path, filtered_reason = terrain.plan(
    graph_for_candidate("jumpup", {1, 2, 90, 150, 76}), 1, 2)
assert(filtered_path == nil and filtered_reason == "no_path", "jumpup above the model limit must be filtered")
filtered_path, filtered_reason = terrain.plan(
    graph_for_candidate("jumpup", candidate_examples.jumpup), 1, 2, {max_jump_height = 10})
assert(filtered_path == nil and filtered_reason == "no_path", "max_jump_height must filter jumpup edges")
filtered_path, filtered_reason = terrain.plan(
    graph_for_candidate("drop", {1, 2, 90, 150, 66}), 1, 2)
assert(filtered_path == nil and filtered_reason == "no_path", "drop above the model limit must be filtered")
filtered_path, filtered_reason = terrain.plan(
    graph_for_candidate("drop", {1, 2, 90, 150, 3}), 1, 2)
assert(filtered_path == nil and filtered_reason == "no_path", "drop below the model limit must be filtered")
local native_rope_graph = graph_for_candidate("rope", {3, 4, 260, 260, 96, 1})
native_rope_graph.rope_nodes = nil
filtered_path, filtered_reason = terrain.plan(native_rope_graph, 3, 4)
assert(filtered_path and filtered_path[1].kind == "rope" and filtered_path[1].rise == 96,
    "long rope climbs must not be filtered by grab tolerance")
native_rope_graph = graph_for_candidate("rope", {3, 4, 260, 260, -96, 1})
native_rope_graph.rope_nodes = nil
filtered_path, filtered_reason = terrain.plan(native_rope_graph, 3, 4)
assert(filtered_path and filtered_path[1].kind == "rope" and filtered_path[1].rise == -96,
    "long descending rope climbs must not be filtered by grab tolerance")

local overlap_navigation = navigation_with_platforms({
    {index = 1, left = 0, right = 100, open_left = true, open_right = true, segments = {0, 100, 100, 100}},
    {index = 2, left = 0, right = 100, open_left = true, open_right = true, segments = {0, 100, 90, 90}},
})
local overlap_graph = assert(terrain.build(overlap_navigation))
assert(terrain.platform_at(overlap_graph, 50, 91, 10) == 2,
    "overlapping platforms must choose the nearest height")
assert(terrain.platform_at(overlap_graph, 50, 95, 10) == 1,
    "equidistant overlapping platforms must choose the lower index")

-- A stationary vertical jump first touches the highest reachable surface on descent,
-- not necessarily the pair used to generate the native candidate.
local stacked = navigation_with_platforms({
    {index=1, left=0, right=100, open_left=true, open_right=true, segments={0,100,100,100}},
    {index=2, left=0, right=100, open_left=true, open_right=true, segments={0,100,60,60}},
    {index=3, left=0, right=100, open_left=true, open_right=true, segments={0,100,35,35}},
})
stacked.candidates.jumpup = {1,2,50,50,40}
local stacked_graph = assert(terrain.build(stacked))
local shadowed, why = terrain.plan(stacked_graph,1,2)
assert(not shadowed and why == "no_path", "a higher landing surface intercepts this candidate across its entire width")
assert(terrain.plan(stacked_graph,1,2,{max_jump_height=55}), "a platform above the apex does not intercept")
stacked.platforms[3].left = 47
stacked.platforms[3].segments = {47,100,35,35}
local clear = assert(terrain.plan(stacked_graph,1,2))[1]
assert(clear.kind=="jumpup" and clear.x==clear.destination and clear.x+8<47 and clear.to==2,
    "use an unobstructed column of the same pair, including approach tolerance")
assert(stacked.candidates.jumpup[3]==50, "alternate launch columns must not modify the native snapshot")
stacked.platforms[2].segments = {0,5,60,60, 45,48,60,60, 52,55,60,60, 95,100,60,60}
shadowed, why = terrain.plan(stacked_graph,1,2,{max_jump_height=55})
assert(not shadowed and why=="no_path", "a platform's bounding box alone cannot support a landing strip")

local down_navigation = navigation_with_platforms({
    {index=1, left=0, right=100, open_left=true, open_right=true, segments={0,100,100,100}},
    {index=2, left=0, right=100, open_left=true, open_right=true, segments={0,100,160,160}},
})
local down_graph = assert(terrain.build(down_navigation))
local down = assert(terrain.plan(down_graph, 1, 2))[1]
assert(down.kind == "downjump" and down.x == down.destination
    and down.provenance=="derived_downjump", "overlapping lower floor supports downjump")
do
    for _,fall in ipairs({599,600,601}) do
        local boundary=navigation_with_platforms({
            {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,100}},
            {index=2,left=0,right=100,open_left=true,open_right=true,segments={0,100,100+fall,100+fall}},
        })
        local path,reason=terrain.plan(assert(terrain.build(boundary)),1,2)
        if fall<600 then
            assert(path and #path==1 and path[1].kind=="downjump" and path[1].rise==fall,
                "a 599px first-ground gap remains downjumpable")
        else
            assert(path==nil and reason=="no_path",
                ("a %dpx first-ground gap must be rejected"):format(fall))
        end
    end
    local function sloped_downjump(target_y)
        return navigation_with_platforms({
            {index=1,left=0,right=100,open_left=true,open_right=true,segments={0,100,100,200}},
            {index=2,left=0,right=100,open_left=true,open_right=true,segments={0,100,target_y,target_y}},
        })
    end
    local sloped_path=assert(terrain.plan(assert(terrain.build(sloped_downjump(741))),1,2))
    assert(sloped_path[1].rise==591,
        "the entire accepted x window may stay below the 600px downjump limit")
    local sloped_rejected,sloped_reason=terrain.plan(assert(terrain.build(sloped_downjump(742))),1,2)
    assert(sloped_rejected==nil and sloped_reason=="no_path",
        "the conservative x window rejects a slope when its deepest accepted point reaches 600px")
end
down_navigation.walls = {50, 0, 200}
assert(not terrain.plan(assert(terrain.build(down_navigation)), 1, 2), "wall blocks downjump")
down_navigation.walls = {}
down_navigation.platforms[3] = {index=3, left=0, right=100, open_left=true, open_right=true, segments={0,100,70,70}}
assert(not terrain.plan(assert(terrain.build(down_navigation)), 1, 2, {blocked={["1:3"]=true}}), "ceiling blocks downjump")
do
local overhead_down = assert(terrain.plan(assert(terrain.build(down_navigation)), 1, 2,
    {blocked={["1:3"]=true}, allow_overhead_drop=true}))
assert(overhead_down[1].kind == "downjump", "movement planning ignores overhead platforms outside the drop corridor")

-- 走到平台边缘走出去的通用下落边：只有 movement 显式开启时派生。
local walkoff_navigation = navigation_with_platforms({
    {index=1,left=0,right=100,open_left=false,open_right=true,segments={0,100,100,100}},
    {index=2,left=120,right=190,open_left=true,open_right=false,segments={120,190,160,160}},
    {index=3,left=60,right=150,open_left=true,open_right=true,segments={60,150,40,40}},
})
local walkoff_graph = assert(terrain.build(walkoff_navigation))
assert(terrain.plan(walkoff_graph, 1, 2) == nil, "walkoff drop is opt-in")
local walkoff_path = assert(terrain.plan(walkoff_graph, 1, 2, {allow_walkoff_drop=true}))[1]
assert(walkoff_path.kind == "drop" and walkoff_path.provenance == "derived_walkoff_drop"
    and walkoff_path.from == 1 and walkoff_path.to == 2,
    "movement planning derives a walk-off drop edge")
end
down_navigation.platforms[3] = nil
down_navigation.platforms[2].segments = {0,40,160,160, 60,100,160,160}
assert(not terrain.plan(assert(terrain.build(down_navigation)), 1, 2), "unsupported landing strip blocks downjump")
down_navigation.platforms[2].left, down_navigation.platforms[2].right = 300, 400
down_navigation.platforms[2].segments = {300,400,160,160}
assert(not terrain.plan(assert(terrain.build(down_navigation)), 1, 2), "no overlapping landing rejects downjump")

local sloped_navigation = navigation_with_platforms({
    {index = 1, left = 0, right = 100, open_left = true, open_right = true, segments = {0, 100, 100, 50}},
})
local sloped_graph = assert(terrain.build(sloped_navigation))
assert(terrain.platform_at(sloped_graph, 50, 75, 0) == 1, "sloped segment height must be interpolated")

local bad_graph, bad_reason = terrain.build(nil)
assert(bad_graph == nil and bad_reason == "navigation_unavailable", "nil navigation reason must be stable")
bad_graph, bad_reason = terrain.build({model = synthetic.navigation.model, candidates = synthetic.navigation.candidates})
assert(bad_graph == nil and bad_reason == "navigation_invalid:platforms", "missing platforms reason must be stable")
local missing_candidates = navigation_with_platforms(synthetic.navigation.platforms)
missing_candidates.candidates = nil
bad_graph, bad_reason = terrain.build(missing_candidates)
assert(bad_graph == nil and bad_reason == "navigation_invalid:candidates", "missing candidates reason must be stable")
local missing_model = navigation_with_platforms(synthetic.navigation.platforms)
missing_model.model = nil
bad_graph, bad_reason = terrain.build(missing_model)
assert(bad_graph == nil and bad_reason == "navigation_invalid:model", "missing model reason must be stable")
local sparse_platforms = navigation_with_platforms({
    [1] = synthetic.navigation.platforms[1],
    [3] = synthetic.navigation.platforms[3],
})
bad_graph, bad_reason = terrain.build(sparse_platforms)
assert(bad_graph == nil and bad_reason == "navigation_invalid:platforms", "sparse platforms must be rejected")
local sparse_segments = navigation_with_platforms({
    {index = 1, left = 0, right = 100, open_left = true, open_right = true,
        segments = {[1] = 0, [2] = 100, [4] = 100, [5] = 100}},
})
bad_graph, bad_reason = terrain.build(sparse_segments)
assert(bad_graph == nil and bad_reason == "navigation_invalid:platforms", "sparse segments must be rejected")
local sparse_walls = navigation_with_platforms(synthetic.navigation.platforms)
sparse_walls.walls = {[1] = 100, [3] = 80}
bad_graph, bad_reason = terrain.build(sparse_walls)
assert(bad_graph == nil and bad_reason == "navigation_invalid:walls", "sparse walls must be rejected")
local invalid_candidate = navigation_with_platforms(synthetic.navigation.platforms)
invalid_candidate.candidates.walk = {999, 1, 0, 0, 0}
bad_graph, bad_reason = terrain.build(invalid_candidate)
assert(bad_graph == nil and bad_reason == "navigation_invalid:candidates",
    "candidate platform references must be validated")
local invalid_rope_candidate = navigation_with_platforms(synthetic.navigation.platforms)
invalid_rope_candidate.candidates.rope = {1, 2, 0, 0, 0, 999}
bad_graph, bad_reason = terrain.build(invalid_rope_candidate)
assert(bad_graph == nil and bad_reason == "navigation_invalid:candidates",
    "rope candidate references must be validated")
local sparse_candidates = navigation_with_platforms(synthetic.navigation.platforms)
sparse_candidates.candidates.walk = {[1] = 1, [3] = 1}
bad_graph, bad_reason = terrain.build(sparse_candidates)
assert(bad_graph == nil and bad_reason == "navigation_invalid:candidates", "sparse candidates must be rejected")
local sparse_rope_platforms = navigation_with_platforms(synthetic.navigation.platforms)
sparse_rope_platforms.ropes = {{index = 1, x = 100, y1 = 0, y2 = 10, platforms = {[1] = 1, [3] = 100}}}
bad_graph, bad_reason = terrain.build(sparse_rope_platforms)
assert(bad_graph == nil and bad_reason == "navigation_invalid:ropes", "sparse rope platform pairs must be rejected")

assert(real.map_id == 102000000 and real.scene_generation == 3, "character sample must match the captured map fixture")
local real_graph = assert(terrain.build(real.navigation))
-- The captured p87 starts at x=1200 and intercepts the old p125->86 column.
-- There is a clear overlap to its left; p85->87 still has a direct jump too.
local movement = {speed=125, max_jump_height=77.01}
local first = assert(terrain.plan(real_graph,125,86,movement))[1]
assert(first.kind=="jumpup" and first.to==86 and first.x==first.destination
    and first.x-8>=real_graph.platforms[86].left and first.x+8<real_graph.platforms[87].left)
first = assert(terrain.plan(real_graph,85,87,movement))[1]
assert(first.kind=="jumpup" and first.to==87)
-- Observed in the existing dev/observer record for map 102000000, scene generation 3.
local character_x, character_y = 2452, 1935
local character_platform = terrain.platform_at(real_graph, character_x, character_y, 25)
assert(character_platform == 125, "observed development character position must map to platform 125")
local candidate_count = 0
for kind, values in pairs(real.navigation.candidates) do
    candidate_count = candidate_count + #values / (kind == "rope" and 6 or 5)
end
assert(#real_graph.platforms > 0 and candidate_count > 0, "real fixture must contain platforms and candidates")
local real_candidates = real.navigation.candidates
local api_edges, api_error = terrain.plan(real_graph, 3, 9, {blocked = {}})
assert(api_edges, api_error)
local real_path = assert(terrain.plan(real_graph, character_platform, 1))
assert(#real_path >= 3, "real fixture must produce a path with at least three edges")
for index = 1, #real_path - 1 do
    assert(real_path[index].to == real_path[index + 1].from, "real fixture path must be continuous")
end
assert(real_path[1].from == character_platform and real_path[#real_path].to == 1,
    "real fixture path endpoints must match the request")
assert(real_graph.navigation == real.navigation and real.navigation.candidates == real_candidates,
    "planning must not modify the navigation snapshot")
local real_path_kinds = {}
assert_provenance(real_path,"real fixture path")
for _, edge in ipairs(real_path) do real_path_kinds[#real_path_kinds + 1] = edge.kind end

local map10000 = dofile("bot/test/fixtures/map_10000.lua")
assert(map10000.map_id == 10000, "tutorial fixture must retain the captured map identity")
local tutorial_graph = assert(terrain.build(map10000.navigation))
local rope_path = assert(terrain.plan(tutorial_graph, 4, 1))
assert_provenance(rope_path,"tutorial rope path")
assert(rope_path[1].kind == "rope_grab" and rope_path[1].from == 4
    and rope_path[1].rope_index == 1 and rope_path[1].x == 975
    and rope_path[#rope_path].kind == "rope_leave" and rope_path[#rope_path].to == 1
    and rope_path[#rope_path].rise == -2,
    "map 10000 p4-to-p1 must climb the long rope channel")
local tutorial_jump = assert(terrain.plan(tutorial_graph, 4, 10, {speed = 125}))
assert(#tutorial_jump == 1 and tutorial_jump[1].kind == "horizontal_jump"
    and tutorial_jump[1].from == 4 and tutorial_jump[1].to == 10
    and tutorial_jump[1].destination > tutorial_graph.platforms[10].left
    and tutorial_jump[1].destination < tutorial_graph.platforms[10].right
    and tutorial_jump[1].provenance=="derived_horizontal",
    "the supported p4-to-p10 gap must plan a horizontal jump onto the target platform")
for _, pair in ipairs({{3, 4}, {9, 10}, {7, 8}, {7, 9}}) do
    local no_route, no_route_reason = terrain.plan(tutorial_graph, pair[1], pair[2], {speed = 125})
    assert(no_route == nil and no_route_reason == "no_path",
        ("blocked or unreachable tutorial route %d->%d must remain no_path"):format(pair[1], pair[2]))
end

-- 绳通道：斜面平台抓绳、攀爬、绳间跳跃与跳离。
local rope_fixture = dofile("bot/test/fixtures/rope_terrain.lua")
local rope_graph = assert(terrain.build(rope_fixture.navigation))
assert(#rope_graph.rope_nodes > 0 and rope_graph.rope_nodes[1].node == #rope_graph.platforms + 1,
    "rope nodes must be appended after the platform nodes")
assert(rope_graph.rope_nodes[1].rope == 1 and rope_graph.rope_nodes[1].y < rope_graph.rope_nodes[2].y,
    "rope nodes must carry the rope index and rise along the rope")
assert(terrain.platform_at(rope_graph, 130, 60, 0) == 1,
    "sloped platform height must be interpolated for the rope launch point")
local climb_path = assert(terrain.plan(rope_graph, 1, 2))
assert(#climb_path == 7, "sloped platform -> rope -> upper platform must plan grab, five climbs and leave")
local rope_grab = climb_path[1]
assert(rope_grab.kind == "rope_grab" and rope_grab.from == 1
    and rope_grab.to == rope_graph.rope_nodes[6].node
    and rope_grab.x == 260 and rope_grab.destination == 330
    and rope_grab.directional_launch.launch_x==252
    and rope_grab.grab_y == -60 and math.abs(rope_grab.rise+63.692307692308)<0.001
    and rope_grab.rope_index == 1 and rope_grab.provenance=="derived_rope_grab"
    and rope_grab.directional_launch.source.platform==1
    and rope_grab.directional_launch.target.platform==nil
    and rope_grab.directional_launch.target.node==rope_grab.to
    and rope_grab.directional_launch.source.x==rope_grab.x
    and rope_grab.directional_launch.source.y==0
    and rope_grab.directional_launch.target.x==rope_grab.destination
    and rope_grab.directional_launch.target.y==rope_grab.grab_y
    and rope_grab.directional_launch.start_x==152
    and rope_grab.directional_launch.model_speed==100,
    "rope_grab keeps the native probe but plans its safe runup launch inside the sloped edge")
for index = 2, #climb_path - 1 do
    local edge = climb_path[index]
    assert(edge.kind == "rope_climb" and edge.x == 330 and edge.destination == 330
        and edge.rise == -40 and edge.target_y == rope_grab.grab_y - 40 * (index - 1),
        "rope_climb must step between adjacent 40px rope nodes")
end
local rope_leave = climb_path[#climb_path]
assert(rope_leave.kind == "rope_leave" and rope_leave.to == 2 and rope_leave.x == 330
    and rope_leave.destination == 330 and rope_leave.rise == -10,
    "rope_leave must jump onto a platform above the rope node")
local rope_only_blocked = {}
for from = 1, #rope_graph.platforms do
    for to = 1, #rope_graph.platforms do
        for _, kind in ipairs({"drop", "downjump", "jumpup", "horizontal_jump", "walk", "step"}) do
            rope_only_blocked[("%d:%d:%s"):format(from, to, kind)] = true
        end
    end
end
local descend_path = assert(terrain.plan(rope_graph, 1, 3, {blocked=rope_only_blocked}))
assert(#descend_path == 2 and descend_path[1].kind == "rope_grab"
    and descend_path[1].from == 1 and descend_path[1].rope_index == 1
    and descend_path[2].kind == "rope_leave" and descend_path[2].to == 3,
    "rope_leave must also support landing below the rope node")

-- 抓绳判定边界：水平 71px 与整体高于起跳窗口的绳都不可抓。
local farther_rope = dofile("bot/test/fixtures/rope_terrain.lua").navigation
farther_rope.ropes[1].x = 331
local farther_path, farther_reason = terrain.plan(assert(terrain.build(farther_rope)), 1, 2)
assert(farther_path == nil and farther_reason == "no_path", "a rope 71px away must not be grabbable")
local high_rope = dofile("bot/test/fixtures/rope_terrain.lua").navigation
high_rope.ropes[1].y1, high_rope.ropes[1].y2 = -500, -400
local high_path, high_reason = terrain.plan(assert(terrain.build(high_rope)), 1, 3)
assert(high_path == nil and high_reason == "no_path", "a rope entirely above the grab window must not be grabbable")
local boundary_rope = dofile("bot/test/fixtures/rope_terrain.lua").navigation
boundary_rope.ropes[1].y1, boundary_rope.ropes[1].y2 = -75, 100
assert(terrain.plan(assert(terrain.build(boundary_rope)), 1, 3),
    "a rope node exactly on the grab window edge must be grabbable")

-- The clamped source edge proves that a rope axis beyond 70px cannot satisfy
-- the later horizontal contract. Keep both directions and the 6px direct-grab
-- boundary equivalent while pruning only the unsupported directional pairs.
local function rope_gap_fixture(side,gap)
    local navigation=dofile("bot/test/fixtures/rope_terrain.lua").navigation
    if side=="right" then
        navigation.ropes[1].x=260+gap
    else
        navigation.terrain_left,navigation.terrain_right=-1600,0
        navigation.platforms[1].left,navigation.platforms[1].right=-260,0
        navigation.platforms[1].segments={-260,0,0,120}
        navigation.platforms[2].left,navigation.platforms[2].right=-520,-300
        navigation.platforms[2].segments={-520,-300,-270,-270}
        navigation.platforms[3].left,navigation.platforms[3].right=-520,-300
        navigation.platforms[3].segments={-520,-300,200,200}
        navigation.ropes[1].x=-260-gap
    end
    return navigation
end
for _,case in ipairs({{"right",70,252,"right"},{"left",70,-252,"left"}}) do
    local path=assert(terrain.plan(assert(terrain.build(rope_gap_fixture(case[1],case[2]))),1,2))
    assert(path[1].kind=="rope_grab" and path[1].directional_launch
        and path[1].directional_launch.launch_x==case[3]
        and path[1].directional_launch.direction==case[4],
        case[1].." rope exactly 70px from the clamped edge remains supported")
end
for _,side in ipairs({"right","left"}) do
    local path,reason=terrain.plan(assert(terrain.build(rope_gap_fixture(side,71))),1,2)
    assert(path==nil and reason=="no_path",side.." rope 71px from the clamped edge remains unsupported")
end
for _,gap in ipairs({6,7}) do
    local navigation=rope_gap_fixture("right",gap)
    local rope_x=navigation.ropes[1].x
    for index,y in ipairs({-270,200}) do
        local platform=navigation.platforms[index+1]
        platform.left,platform.right=rope_x-30,rope_x+190
        platform.segments={platform.left,platform.right,y,y}
    end
    local path=assert(terrain.plan(assert(terrain.build(navigation)),1,2,{blocked=rope_only_blocked}))
    assert(path[1].kind=="rope_grab" and (path[1].directional_launch~=nil)==(gap>6),
        ("rope gap %d must preserve its direct/directional contract"):format(gap))
end

local function rope_navigation(platforms, ropes, walls)
    return {
        model = synthetic.navigation.model,
        terrain_left = 0,
        terrain_right = 1200,
        platforms = platforms,
        walls = walls or {},
        ropes = ropes,
        candidates = {walk = {}, step = {}, jumpup = {}, drop = {}, rope = {}},
    }
end

-- 从平台上沿下落 220px 内抓绳；墙挡住直接 downjump，确保路径只能走绳。
local fall_platforms = {
    {index=1, left=0, right=100, open_left=true, open_right=true, segments={0,100,-500,-500}},
    {index=2, left=0, right=100, open_left=true, open_right=true, segments={0,100,200,200}},
}
local block_wall = {50, -1000, 1000}
local fall_rope = {index=1, x=150, y1=-280, y2=0, platforms={}}
local fall_graph = assert(terrain.build(rope_navigation(fall_platforms, {fall_rope}, block_wall)))
local fall_path = assert(terrain.plan(fall_graph, 1, 2))
assert(#fall_path == 2 and fall_path[1].kind == "rope_grab" and fall_path[1].grab_y == -280
    and fall_path[1].rise == 220 and fall_path[2].kind == "rope_leave" and fall_path[2].to == 2,
    "a falling grab up to 220px below the launch must be reachable")
local too_low_rope = {index=1, x=150, y1=-270, y2=0, platforms={}}
local too_low_graph = assert(terrain.build(rope_navigation(fall_platforms, {too_low_rope}, block_wall)))
local too_low_path, too_low_reason = terrain.plan(too_low_graph, 1, 2)
assert(too_low_path == nil and too_low_reason == "no_path",
    "a rope top more than 220px below the launch must not be grabbable")

-- rope_leave 跳离上升上限 19px 与水平超距。
local leave_platforms = {
    {index=1, left=0, right=100, open_left=true, open_right=true, segments={0,100,0,0}},
    {index=2, left=100, right=200, open_left=true, open_right=true, segments={100,200,-139,-139}},
}
local leave_rope = {index=1, x=150, y1=-120, y2=100, platforms={}}
local leave_graph = assert(terrain.build(rope_navigation(leave_platforms, {leave_rope})))
local rise19_path = assert(terrain.plan(leave_graph, 1, 2))
local rise19 = rise19_path[#rise19_path]
assert(rise19.kind == "rope_leave" and rise19.to == 2 and rise19.rise == -19
    and rise19.destination == 150, "rope_leave must allow landing 19px above the rope node")
leave_platforms[2].segments = {100, 200, -140, -140}
local rise20_path, rise20_reason = terrain.plan(assert(terrain.build(
    rope_navigation(leave_platforms, {leave_rope}))), 1, 2)
assert(rise20_path == nil and rise20_reason == "no_path",
    "rope_leave must reject landings more than 19px above the rope node")
local overshoot_platforms = {
    {index=1, left=0, right=100, open_left=true, open_right=true, segments={0,100,0,0}},
    {index=2, left=400, right=600, open_left=true, open_right=true, segments={400,600,200,200}},
}
local overshoot_path, overshoot_reason = terrain.plan(assert(terrain.build(
    rope_navigation(overshoot_platforms, {leave_rope}))), 1, 2)
assert(overshoot_path == nil and overshoot_reason == "no_path",
    "rope_leave must reject a platform beyond the horizontal airtime reach")
overshoot_platforms[2].left, overshoot_platforms[2].right = 200, 420
overshoot_platforms[2].segments = {200, 420, 200, 200}
local reach_path = assert(terrain.plan(assert(terrain.build(
    rope_navigation(overshoot_platforms, {leave_rope}))), 1, 2))
assert(#reach_path == 2 and reach_path[2].kind == "rope_leave" and reach_path[2].to == 2
    and reach_path[2].destination == 208 and reach_path[2].rise >= 100,
    "rope_leave must reach a platform inside the horizontal airtime envelope")

-- 端到端：真实地图 103030100 中间绳链（R3->R4->R5->R6）。
local chain_fixture = dofile("bot/test/fixtures/map_103030100.lua")
local chain_graph = assert(terrain.build(chain_fixture.navigation))
local left_detour = assert(terrain.plan(chain_graph, 1, 3))
assert(left_detour[#left_detour].kind == "horizontal_jump" and left_detour[#left_detour].from == 2
    and left_detour[#left_detour].to == 3,
    "unblocked plan(1,3) must keep using the left detour onto P3")
local chain_path = assert(terrain.plan(chain_graph, 1, 3, {blocked = {["1:15"]=true, ["15:2"]=true, ["2:3"]=true}}))
local chain_hops, chain_ropes = 0, {}
for _, edge in ipairs(chain_path) do
    if edge.kind == "rope_hop" then
        chain_hops = chain_hops + 1
        chain_ropes[#chain_ropes + 1] = edge.rope_index
    end
end
assert(chain_path[1].kind == "rope_grab" and chain_path[1].rope_index == 3
    and chain_path[1].x == 1267 and chain_path[1].grab_y == 128,
    "blocked left detour must grab R3 from the ground platform")
assert(chain_hops >= 2 and chain_ropes[1] == 4 and chain_ropes[#chain_ropes] == 6,
    "middle chain must hop R3->R4->R5->R6 in order")
assert(chain_path[#chain_path].kind == "rope_leave" and chain_path[#chain_path].to == 3
    and chain_path[#chain_path].destination == 1547,
    "middle chain must leave R6 onto P3 at the rope axis")
local function node_x(graph, index)
    if index <= #graph.platforms then
        local platform = graph.platforms[index]
        return (platform.left + platform.right) / 2
    end
    for _, node in ipairs(graph.rope_nodes) do
        if node.node == index then
            for _, rope in ipairs(graph.ropes) do
                if rope.index == node.rope then return rope.x end
            end
        end
    end
end
local function path_cost(graph, path, speed)
    local total = 0
    for _, edge in ipairs(path) do
        local dx = math.abs(node_x(graph, edge.to) - node_x(graph, edge.from))
        if edge.kind == "walk" then total = total + dx / speed
        elseif edge.kind == "step" then total = total + 0.05 + dx / speed
        elseif edge.kind == "jumpup" then total = total + 0.6 + dx / speed
        elseif edge.kind == "drop" then total = total + 0.4 + dx / speed
        elseif edge.kind == "rope" then total = total + 0.8 + math.abs(edge.rise) / 100
        elseif edge.kind == "horizontal_jump" then total = total + 0.8 + math.abs(edge.destination - edge.x) / speed
        elseif edge.kind == "downjump" then total = total + 0.6 + dx / speed
        elseif edge.kind == "rope_grab" then
            total = total + 0.3 + math.abs(edge.destination - edge.x) / 125 + math.abs(edge.rise) / 200
        elseif edge.kind == "rope_climb" then total = total + math.abs(edge.rise) / 100 + 0.02
        elseif edge.kind == "rope_hop" then
            total = total + 0.6 + math.abs(edge.destination - edge.x) / 162.5
                + math.abs(edge.grab_y - edge.leave_y) / 200
        elseif edge.kind == "rope_leave" then
            total = total + 0.3 + math.abs(edge.destination - edge.x) / 162.5 + math.abs(edge.rise) / 200
        end
    end
    return total
end
local middle_cost = path_cost(chain_graph, chain_path, 100)
local detour_cost = path_cost(chain_graph, left_detour, 100)
print(("rope chain: middle edges=%d cost=%.3f; left detour edges=%d cost=%.3f; ratio=%.2f")
    :format(#chain_path, middle_cost, #left_detour, detour_cost, middle_cost / detour_cost))
for index, edge in ipairs(chain_path) do
    print(("  %d %s %s->%s x=%s destination=%s rise=%s grab_y=%s leave_y=%s")
        :format(index, edge.kind, tostring(edge.from), tostring(edge.to), tostring(edge.x),
            tostring(edge.destination), tostring(edge.rise), tostring(edge.grab_y), tostring(edge.leave_y)))
end

-- 反向兜底：屏蔽旧绕行以及 P3 的直接 downjump/垂降后，plan(3,1) 经 R6->R5->R4->R3 回到 P1。
local reverse_blocked = {["1:15"]=true, ["15:2"]=true, ["2:3"]=true,
    ["3:2"]=true, ["2:15"]=true, ["15:1"]=true}
for to = 1, #chain_graph.platforms do
    if to ~= 3 then reverse_blocked["3:" .. to] = true end
end
for from = 1, #chain_graph.platforms do
    if from ~= 1 then reverse_blocked[from .. ":1"] = true end
end
for _, node in ipairs(chain_graph.rope_nodes) do
    if node.rope ~= 3 then reverse_blocked[node.node .. ":1"] = true end
    if node.rope ~= 6 then reverse_blocked["3:" .. node.node] = true end
end
local reverse_path = assert(terrain.plan(chain_graph, 3, 1, {blocked = reverse_blocked}))
local reverse_hops = {}
for _, edge in ipairs(reverse_path) do
    if edge.kind == "rope_hop" then reverse_hops[#reverse_hops + 1] = edge.rope_index end
end
assert(reverse_path[1].kind == "rope_grab" and reverse_path[1].rope_index == 6,
    "reverse chain must grab R6 from P3")
assert(#reverse_hops >= 2 and reverse_hops[1] == 5 and reverse_hops[#reverse_hops] == 3,
    "reverse chain must hop R6->R5->R4->R3")
assert(reverse_path[#reverse_path].kind == "rope_leave" and reverse_path[#reverse_path].to == 1
    and reverse_path[#reverse_path].x == 1267,
    "reverse chain must leave R3 onto the ground platform")
local reverse_kinds = {}
for _, edge in ipairs(reverse_path) do reverse_kinds[#reverse_kinds + 1] = edge.kind end
print(("rope chain reverse ok: edges=%d kinds=%s")
    :format(#reverse_path, table.concat(reverse_kinds, ",")))

print(("terrain ok: synthetic locations=8; map=%d platforms=%d candidates=%d character=(%d,%d) platform=%d path=%d->1 edges=%d kinds=%s")
    :format(real.map_id, #real_graph.platforms, candidate_count, character_x, character_y,
        character_platform, character_platform, #real_path, table.concat(real_path_kinds, ",")))

-- 禁边键兼容：navigation 数值经后端序列化为浮点（15.0）时，整数语义键 "15:2" 与主流程
-- 按原始数值 tostring 的 "15.0:2.0" 都必须能禁用对应边。
local function float_numbers(value)
    if type(value) == "number" then return value + 0.0 end
    if type(value) ~= "table" then return value end
    local copy = {}
    for key, item in pairs(value) do copy[key] = float_numbers(item) end
    return copy
end
local float_graph = assert(terrain.build(float_numbers(chain_fixture.navigation)))
local function path_has_edge(path, from, to)
    for _, edge in ipairs(path or {}) do
        if edge.from == from and edge.to == to then return true end
    end
    return false
end
local mini_navigation = {
    model = {stand_height = 70, wall_margin = 12, min_platform_width = 16, jump_rise = 75,
        drop_min = 4, drop_max = 65, rope_grab = 76},
    terrain_left = 0, terrain_right = 200,
    platforms = {
        {index = 1, left = 0, right = 100, open_left = false, open_right = true,
            segments = {0, 100, 100, 100}},
        {index = 2, left = 120, right = 200, open_left = true, open_right = false,
            segments = {120, 200, 120, 120}},
    },
    walls = {}, ropes = {},
    candidates = {walk = {}, step = {1.0, 2.0, 92.0, 128.0, 20.0}, jumpup = {}, drop = {}, rope = {}},
}
local mini_graph = assert(terrain.build(mini_navigation))
local mini_plain = assert(terrain.plan(mini_graph, 1, 2, {}))
assert(mini_plain[1].kind == "step" and mini_plain[1].from == 1 and mini_plain[1].to == 2,
    "float navigation keeps the native 1->2 step edge")
assert(not path_has_edge(terrain.plan(mini_graph, 1, 2, {blocked = {["1:2"] = true}}), 1, 2),
    "integer blocked key suppresses a float-id native edge")
-- Lua 5.1 的 tostring(1.0) 输出 "1"，与客户端运行时（tostring(1.0) 输出 "1.0"）不同；
-- 原始 tostring 键的兼容分支由 edge_blocked 的第二种格式覆盖，这里无法在 5.1 下构造该键。
print("terrain blocked key compatibility ok")
