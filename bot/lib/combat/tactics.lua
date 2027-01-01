-- 每个执行会话按职业直接查表，首次用到才加载。移动端只需要带起跳的技巧。
local modules = {
    [110] = "lib.combat.jump_swing", [111] = "lib.combat.jump_swing", [112] = "lib.combat.jump_swing",
    [300] = "lib.combat.bow", [310] = "lib.combat.bow", [311] = "lib.combat.bow", [312] = "lib.combat.bow",
    [320] = "lib.combat.bow", [321] = "lib.combat.bow", [322] = "lib.combat.bow",
    [400] = "lib.combat.jump_throw", [410] = "lib.combat.jump_throw",
    [411] = "lib.combat.jump_throw", [412] = "lib.combat.jump_throw",
}

return function(state, job)
    if state.tactic_job ~= job then
        local module = modules[job]
        state.technique = module and require(module)
        state.tactic_job = job
    end
    return state.technique
end
