return {
    attack_skill_id = 0,
    attack_mode = "melee", -- melee|ranged|skill
    attack_range = 110, -- 远程基础射程（弓/弩），远程箭加成另计
    min_range = 60, -- 过近后撤阈值
    ranged_skill_id = 3000002, -- 远程箭（弓箭手 1 转，8 级共 +120）
    ranged_skill_bonus_per_level = 15, -- 远程箭每级射程增量
    ranged_skill_level = 0, -- 技能观察不可读时的兜底档位
    skill_mp_cost = 10,
    ammo_item_id = 2060000, -- 远程弹药（弓矢）
    ammo_low = 50, -- 低弹药阈值，低于时发布 combat/ammo_low
    hp_item = 0,
    mp_item = 0,
    follow_distance = 80,
    stop_distance = 40,
    pot_hp = 60,
    pot_mp = 30,
    loot_radius = 150,
    idle_threat_radius = 180, -- idle 同平台近身威胁半径
    idle_rope_clearance = 50, -- 绳上避险点离端点、平台层和怪物的最小距离
    metrics_enabled = 1, -- 1: collect passive metrics, 0: disabled
    map_heat_enabled = 1, -- 1: collect standing and target-platform observations
    resident_equipment_enabled = 1, -- 1: 城镇保守装备升级与持久待售队列
    resident_equipment_safe_maps = "", -- 逗号分隔、已真机验收地面威胁模型的野外 map_id
    resident_ap_enabled = 1, -- 1: 余 AP 使用原生无参数 auto_ap 守护
    resident_sp_enabled = 1, -- 1: 按 skill_template 逐点分配 SP
    skill_template = "auto", -- auto 或 hero/paladin/...；400/500 一转必须显式选择
}
