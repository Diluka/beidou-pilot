package.path = "bot/?.lua;bot/?/init.lua;" .. package.path
local profession = require("lib.profession")
local root = "tmp/bot-profession-test"
local config = root .. "/management.state"
local ap_path, sp_path = root .. "/growth-ap.receipt.lua", root .. "/growth-sp.receipt.lua"
assert(os.execute("mkdir -p tmp/bot-profession-test"))
os.remove(config)
os.remove(ap_path)
os.remove(sp_path)

local function configure(text)
    local file = assert(io.open(config, "w"))
    assert(file:write("manage_advance=1\n", text))
    assert(file:close())
end

local character = {id = 37, job = 0, level = 1}

local function invalid(expected)
    local job, reason = profession.due(profession.new(root, character), character)
    assert(not job and reason == expected, tostring(reason))
end
assert(not assert(profession.new(root, character)).template)
configure("")
invalid("target_job_required")
configure("#target_job=112\n")
invalid("target_job_required")
for _, value in ipairs({"auto", "hero", "100", "110", "111", "113", "1112", "0112", "112.0", "112,122", "0x70"}) do
    configure("target_job=" .. value .. "\n")
    invalid("target_job_invalid")
end
for _, value in ipairs({"112", "122", "auto", ""}) do
    configure("target_job=" .. value .. "\ntarget_job=112\n")
    invalid("target_job_duplicate")
end
configure("target_job=112\n")
for _, job in ipairs({200, 120, 131, 122, 1000}) do
    character.job = job
    invalid("job_route_mismatch")
end

-- 十二条路线逐阶检查门槛；等级直接到 200 时也只允许实际职业的下一阶。
for _, jobs in ipairs({
    {100, 110, 111, 112}, {100, 120, 121, 122}, {100, 130, 131, 132},
    {200, 210, 211, 212}, {200, 220, 221, 222}, {200, 230, 231, 232},
    {300, 310, 311, 312}, {300, 320, 321, 322}, {400, 410, 411, 412},
    {400, 420, 421, 422}, {500, 510, 511, 512}, {500, 520, 521, 522},
}) do
    configure("target_job=" .. jobs[4] .. "\r\n")
    character.job = 0
    local memory = assert(profession.new(root, character))
    assert(memory.target_job == jobs[4])
    for stage, level in ipairs({jobs[1] == 200 and 8 or 10, 30, 70, 120}) do
        character.level = level - 1
        assert(not profession.due(memory, character))
        character.level = level
        assert(profession.due(memory, character) == jobs[stage])
        character.level = 200
        assert(profession.due(memory, character) == jobs[stage])
        character.job = jobs[stage]
    end
    assert(not profession.due(memory, character))
end

local broken = assert(io.open(sp_path, "w"))
assert(broken:write("return {{"))
assert(broken:close())
invalid("growth_receipt_invalid")
assert(os.remove(sp_path))
assert(os.remove(config))
print("profession tests passed")
