return {
    follow_distance = 80,
    stop_distance = 40,
    pot_hp = 60,
    pot_mp = 30,
    idle_refuge_delay = 5, -- 新框架：连续空闲多少秒后寻找避险点，0 关闭
    idle_rope_clearance = 50, -- 绳上避险点离端点、平台层和怪物的最小距离
    metrics_enabled = 1, -- 1: collect passive metrics, 0: disabled
    map_heat_enabled = 1, -- 1: collect standing and target-platform observations
    coordination = "auto", -- 新版 Hunt 可加入宿主分区；off 始终独立狩猎
    resident_equipment_enabled = 1, -- 1: 城镇保守装备升级与持久待售队列
    resident_equipment_safe_maps = "", -- 逗号分隔、已真机验收地面威胁模型的野外 map_id
    resident_ap_enabled = 1, -- 1: 余 AP 使用原生无参数 auto_ap 守护
    resident_sp_enabled = 1, -- 1: 按职业模板逐点分配 SP
    resident_rewards_enabled = 1, -- 1: 新版主控自动签到并按菜单累计时长分档领奖
    resident_condition_enabled = 1, -- 1: 自动复活、恢复和维持增益；手动普通复活不受影响
    target_job = 0, -- 新主控必须配置冒险家四转职业 ID；0 表示未配置，拒绝启动
}
