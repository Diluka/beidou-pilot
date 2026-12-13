-- 共享任务只传扁平的模板编号串；不能把一次看到的对象编号冻结成名单。
local M = {}

function M.parse(text)
    if text == nil then return end
    -- 32 个正 int32 最多 351 字节，给任务身份、范围、技能等字段留出空间。
    if type(text) ~= "string" or text == "" or #text > 351 or text:find("^,")
        or text:find(",$") or text:find(",,", 1, true) then return nil, "invalid_mob_ids" end
    local types, count = {}, 0
    for part in text:gmatch("[^,]+") do
        local id = part:match("^[1-9]%d*$") and tonumber(part)
        if not id or id > 2147483647 or types[id] or count >= 32 then return nil, "invalid_mob_ids" end
        types[id], count = true, count + 1
    end
    return types
end

return M
