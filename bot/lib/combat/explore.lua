-- 调用方先剔除危险、不可达或明显吃亏的方案，并按稳定顺序传入同档候选。
-- 每次自然重选只抽一次。共同起点随机轮换，队员的名册位次错开，避免独立抽签又挤到一起。
local M = {}

-- 同一队反复开局，不能每次都从相同的排列开始。只在进入场景或开始目标时取一次粗时间窗，
-- 不以每端各自的帧号、入场代次或逐拍随机数决定左右。跨窗开局仍可能重合，按现场占用再选。
function M.seed(base, started)
    return (base + (started // 120) * 104729) % 2147483647
end

function M.index(count, actor_id, member_ids, seed, round)
    if count == 0 then return end
    if count == 1 or not member_ids or #member_ids < 2 then return 1 end
    local rank, member = 0, false
    for _, id in ipairs(member_ids) do
        if id == actor_id then member = true elseif id < actor_id then rank = rank + 1 end
    end
    if not member then return 1 end

    -- 使用局部伪随机序列；不改 Lua 全局随机状态，也不依赖帧率或客户端枚举名册的顺序。
    local x = (math.floor(seed) + (round or 0) * 104729) % 2147483647
    x = (x * 48271) % 2147483647
    x = (x * 48271) % 2147483647
    return 1 + (math.floor(x * count / 2147483647) + rank) % count
end

return M
