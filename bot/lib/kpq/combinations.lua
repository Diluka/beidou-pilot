-- 每行枚举全部三选组合，数字从左到右是三人的站位，换题尽量只动一人。
-- 三人时末位给队长：优先靠克鲁特，减少队长在检查间换位。没有预设正确答案。
local routes = {
    [103000801] = { 234, 134, 124, 123 },
    [103000802] = { 123, 143, 243, 253, 153, 453, 154, 254, 214, 152 },
    [103000803] = { 456, 356, 346, 246, 256, 236, 136, 156, 146, 126, 123, 143, 153, 253, 243, 453, 245, 145, 125, 124 },
}
local names = {
    [103000801] = { "左下绳", "左上绳", "右上绳", "右下绳" },
    [103000802] = { "左侧平台", "中下平台", "右侧平台", "右上平台", "左上平台" },
    [103000803] = { "顶层木桶", "中层左桶", "中层右桶", "底层左桶", "底层中桶", "底层右桶" },
}

-- 地点名称同时区分关卡。收发和选题共用同一组合法站位。
local function describe(map, group)
    local labels = names[map]
    return table.concat({ labels[group // 100], labels[group // 10 % 10], labels[group % 10] }, "、")
end

local by_name = {}
for map, route in pairs(routes) do
    for _, group in ipairs(route) do
        by_name[describe(map, group)] = { map = map, group = group }
    end
end

return { routes = routes, names = names, describe = describe, by_name = by_name }
