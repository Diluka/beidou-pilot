-- 收集关只配置票种、数量、分工方式、集合点和出口。不把掉落物的用途绑定在物品本身。
return {
    -- 首关左立面 x=-265 计算掉落会失败，三关曾在右墙外 x=307 掉票。
    -- 角色走到 ±265 即触墙，保留相邻物品的 25px 偏移，等怪回到内侧再打。
    [1] = {
        item = 4001022,
        target = 25,
        section = "early",
        mobs = { [9300005] = true, [9300006] = true },
        wall = 265,
        x = -120,
        y = -180,
        exit = -38,
    },
    [2] = { item = 4001022, target = 15, section = "early", x = 175, y = -2643, exit = 94 },
    [3] = {
        item = 4001022,
        target = 32,
        section = "early",
        mobs = { [9300007] = true },
        wall = 265,
        x = -90,
        y = -1563,
        exit = -187,
    },
    [4] = { item = 4001022, target = 6, section = "rooms", fight = true, x = 60, y = -2171, exit = 175 },
    [5] = { item = 4001022, target = 24, section = "rooms", stealth = true, x = 58, y = -215, exit = 128 },
    [7] = { item = 4001022, target = 3, section = "boss", fight = true, x = 70, y = -774, exit = 179 },
    [9] = { item = 4001023, target = 1, section = "boss", fight = true, x = 222, y = 74 },
}
