# 伴游 Bot 全自动补给流程：门槛审计与默认行为

- 状态：已实现；离线回归见 [cli/test](../cli/test/) 与 [bot/test](../bot/test/)；真实客户端验收记录见 PR
- 日期：2026-12-01
- 适用范围：CLI/Web/游戏内指令/低水位自动四条补给入口，以及 Bot 的撤退、交易、回图、恢复打猎编排
- 目标读者：维护者、后续接手的 AI 会话、调整补给策略的 Lua/Python 作者

## 0. 结论

角色已启用自动模式、且处于 `plan.conf` 既有 `hunt_map`/`safe_map` 范围内时，补给闭环不需要操作者逐步确认，也不需要逐角色抄写安全城镇或门户路线：

1. 只保留角色计划（`hunt_map`、`safe_map`）、低水位（`supply.conf`）和基础战斗配置（`config.conf`）作为必需配置；`bot/supply_host.json` 变为可选的策略覆盖（预算、清包、装备购买），缺失不再阻止自动补给。
2. 安全目的地由 `safe_map` 推导，补给商店由源码受支持商店目录（`POTION_SHOPS`/`GENERAL_STORE_MAPS`）与世界地图路线推导，撤退/出城/回图路线由平台自动生成并落盘。
3. 所有可以预先确定的检查（计划、低水位配置形状、目的地可达、路线存在、当前位置）在 Bot 撤退前完成；检查失败返回具体原因，不启动撤退、不接管正常导航。
4. Bot 在低水位/显式请求时先等待预检决策；只有批准后才开始撤退。宿主在无交易派发且补给恢复安全时自动恢复原计划；任何可能已派发的原生交易结果未知时保留 fence/回执并停止，不重放。
5. 角色/实例/场景身份、商店/商品/报价/预算/成交回执核对、未知事务不重放等真实保护全部保留。

## 1. 四条入口与调用链

| 入口 | 触发 | 调用链（补给相关） |
| --- | --- | --- |
| CLI | `workbench dev/NAME quick supply --instance-id --character-id` | `cli/beidou_pilot/quick_supply.py` → 校验收件角色与活动 Bot → 发布 `kind=supply` 邮箱命令 → `SupplySupervisor._process` |
| Web | 控制台「补给」按钮 | `web/app/dashboard.tsx` → `web/lib/workbenches.ts` → 容器内同一条 CLI → 同 CLI 链路。按钮不要求 Bot ready，角色已入图即可申请；结果以作业回执为准 |
| 游戏内 | 私聊/队伍输入 `#补给`（别名 `supply`/`restock`） | `beidou-ijl15/ezorsia/NativeChatReply.cpp` 写 `bot/supply/slotN.request` 与 Bot 邮箱命令 → 容器内 `supply_supervisor` 消费固定槽 → `SupplySupervisor._process` |
| 低水位自动 | `bot/main.lua` 在 `hunt` 或地图绑定层发现低水位 | Bot 发布 `supply/low`（含 `request_id`）并等待决策 → 容器内 `supply_supervisor.poll_low_water` → `SupplySupervisor._process` |

四条入口汇合后的唯一编排顺序（`cli/beidou_pilot/supply_supervisor.py`）：

```text
请求/低水位事件
  → 身份、实例、请求时效、防重放 fence
  → 必须有活动 Bot（已撤退的接续路径除外）
  → bot_supply.py preflight：计划/低水位配置/当前位置/商店/三条路线
      ├─ 拒绝：写 decision=reject、fence=completed/preflight:<reason>，不撤退、不交易
      └─ 批准：写 decision=ok（Bot 仍在打猎，导航未被接管）
  → Bot 读取 decision 后开始撤退并结束会话（control_released=true、held_keys=[]）
  → 独占控制租约 → bot_supply.py cycle --apply
  → 现场商店/商品/报价/预算/成交回执核对
  → 达到安全水位：生成回图路线、启动 Bot、发送 hunt 并核对实际进入 hunt
  → 未交易失败且补给已安全：自动恢复原计划
  → 交易可能已派发但结果未知：保留 fence/回执，停止事务，不重放
```

## 2. 审计出的门槛与处置

下表按“发生步骤”列出会拒绝、暂停或结束自动流程的条件。`删除` 指不再作为门槛，`默认化` 指缺省值/推导取代人工配置，`保留` 指真实保护，`前移` 指检查从撤退后移到撤退前。

### 2.1 预检/配置类

| 条件（原位置） | 处置 | 依据 |
| --- | --- | --- |
| `bot/supply_host.json` 不存在 → “未配置安全城镇；未移动、未购买”（原 `bot_supply.py` cycle 开头） | 删除 | 逐角色部署清单；安全目的地可由 `plan.conf:safe_map` 推导。缺失文件是本次样本中 Bot 已撤退、交易未发生、后续移动发不起来的直接原因 |
| `safe_towns` 必须包含安全图/商店图（原 `supply_host.json` 字段） | 删除（旧字段忽略） | 与 `plan.conf` 的 `safe_map` 及受支持商店目录重复；两份白名单会漂移 |
| 每角色预生成 `route.retreat.json`（`bot/README.md` 原要求） | 默认化 | preflight/cycle 用原生世界地图自动生成并原子落盘；Bot 只在预检批准后读取 |
| `supply.conf` 缺失/非法/库存不可读时先撤退再报错（原 `main.lua` 显式命令 `else` 分支与 hunt 自动 `status=="error"` 分支） | 前移+删除撤退 | 这些是可预先确定的失败；现在只发布 `supply/command result=error`（或 `supply/error`），模式不变、正常导航继续 |
| 显式补给要求唯一活动 `lib.idle` Bot（`quick_supply.py`） | 保留（合并到统一检查） | 没有执行者时发布撤退命令只会留下不确定队列；继续支持“已确认撤退并放键”的接续路径 |
| 清包逐物品授权清单（`--cleanup-item`/`cleanup.item_ids`） | 保留为可选策略，不再参与补给前置 | 出售不可逆，物品取舍是真正的使用者决定；不配置就不清包，不影响补给主流程 |
| 装备购买 `equipment_*` 配置 | 默认关闭，保留可选覆盖 | 花费与收益取舍是使用者决定；未启用时不进入装备路径 |

### 2.2 撤退/到达/交易/恢复类

| 条件 | 处置 | 依据 |
| --- | --- | --- |
| 会话必须 `completed` + `control_released=true` + 无按下的键 | 保留 | 交易前必须确认输入所有权 |
| 到达事件 map/goal 必须与 `plan.conf:safe_map`、当前位置一致 | 保留 | 防走错图后的交易 |
| 低补给事件必须存在且来自同一会话 | 保留 | 证明撤退由当前低水位驱动，而非任意移动后交易 |
| 战斗、动作忙、地形/世界观察未知时不换装/不交易 | 保留 | 未知状态不能当安全 |
| 交易前重新读取商店、商品、单价、打包数、库存与金币，逐批确认库存与金币差 | 保留 | 现场报价可能变化；回执是唯一成交证据 |
| 预算/总数量/消费栏容量的比例分配与零分配停手 | 保留 | 真实资源限制 |
| 同一会话只处理一次（回执 `open("x")`） | 保留 | 防重放 |
| 交易后未达安全水位 → `partial_stopped` 不恢复 | 保留 | 低补给回猎图是真实风险 |
| 交易可能已派发但结果未知 → fence `unknown`、保留租约/证据、不重放 | 保留 | 未知事务不能重发 |
| 未发生交易的失败后无恢复路径 | 前移/删除 | 现在 `cycle` 明确区分“未派发任何原生交易”与“可能已交易”：前者在补给已安全时自动生成回图路线、启动 Bot、发 hunt |
| 已撤退但交易未发生（宿主预检失败/中断） | 新增恢复 | 显式补给与 Web 可接续同一次运行内已确认放键的自动撤退；自动低水位编排由容器 supervisor 直接完成交易和恢复 |
| 撤退失败后补给恢复 full → 需显式 hunt 才能离开保护 | 默认化 | Bot 自动恢复撤退前模式与目标并发布 `supply/recover_auto`；操作者不再需要重新下指令 |
| 显式补给命令不能使用已验证回城卷（原按 `reason=="low"` 限定） | 删除重复门 | `return_scroll.match` 已校验源图/物品/目标白名单；显式与自动走同一份保护 |
| 撤退中 world 观察长期不可用无终态（原只置 `waiting_observation`） | 保留并补齐 | 10 秒后发布 `supply/retreat failed`；同时 precheck 等待在 world 不可用时按超时返回具体原因 |
| 撤退中角色死亡只清状态不发失败事件 | 保留并补齐 | 发布 `supply/retreat failed reason=character_dead`，避免宿主等待超时 |
| 死亡后 supply 相关事件与复活编排 | 保留 | 保护真实死亡流程 |

### 2.3 入口层

| 条件 | 处置 | 依据 |
| --- | --- | --- |
| Web 补给按钮要求 Bot ready | 删除 | 角色已入图即可申请；后端负责“没有活动 Bot/没有可接续撤退”的具体失败原因 |
| 游戏内 `#补给` 立即回复“正在安全撤退” | 修正 | 先预检再撤退；初始回执改为“正在核对补给条件”，最终结果由 supervisor 回复槽写入并回 whisper |
| Web/CLI 必须在同一角色上无并行作业 | 保留 | 同一角色同时只能有一个控制事务 |

## 3. 最低配置与默认行为

### 3.1 必需

- `bot/plan.conf`：唯一的 `hunt_map` 与 `safe_map`（已有角色计划即可；`route`/`retreat_route` 可省略，平台会自动生成）。
- `bot/supply.conf`：低水位监控项（由 `tools/bot_supply.py` 维护或手工写成 `red_item/red_low` 等成对字段）。不写表示不启用低水位监控，不会自动撤退。
- `bot/config.conf`：战斗与药品基础项（已有角色配置）。
- 角色实例身份（`instance_id`/`run_id`）由客户端提供，不由配置表达。

### 3.2 可选覆盖（`bot/supply_host.json`）

```json
{
  "max_cost": 5000000,
  "max_count": 20000,
  "cleanup": {"item_ids": [1302000], "max_count": 5, "max_proceeds": 20},
  "equipment_enabled": true,
  "equipment_max_cost": 10000,
  "equipment_mesos_reserve": 50000,
  "equipment_shops": [
    {"map_id": 100000101, "npc_id": 1011000, "items": [1302007, 1322007]}
  ]
}
```

- 文件不存在时全部使用默认：预算 500 万金币/2 万件、不清包、不买装备。
- 旧 `safe_towns` 字段不再读取；安全目的地固定由 `safe_map` + 受支持商店目录 + 世界地图路线推导。
- `cleanup`/`equipment_*` 仍是使用者的取舍，不是自动补给前置；未配置即跳过。

### 3.3 默认行为

- 低水位：Bot 发布 `supply/low`（含 `request_id`），停止攻击/移动输入并在原地等待预检决策（最长 30 秒），期间 sustain 继续。
- 预检批准：Bot 按自动生成的 `route.retreat.json` 撤退到 `safe_map`，发布 `supply/retreat arrived` 后正常结束会话并放键。
- 预检拒绝：写 `decision=reject=<reason>`；Bot 发布 `supply/command result=error`（显式）或 `supply/error`（自动）并恢复原模式，不进入 `supply_hold`、不接管导航。
- 宿主不在/未响应：30 秒后只有“计划与路线已通过本地校验”才为安全撤退；否则同样返回具体原因并继续原计划。
- 已到安全地图且库存已足：返回 `already_full`，不撤退、不交易。
- 交易成功且达到安全水位：自动生成回图路线、启动 Bot、发送 `hunt` 并核对实际进入 `hunt`；部分完成但已达安全水位返回 `partial`。
- 交易未发生即失败且补给已安全：自动恢复原计划，返回 `resumed`。
- 交易可能已发生但无法确认：fence `unknown`，保留证据与租约，不重放；后续自动交易被冻结直到人工核对。

## 4. 删除/保留/默认化清单（速查）

- **删除**：`supply_host.json` 存在性门槛、`safe_towns` 白名单、逐角色手工撤退/出图路线、显式补给对回城卷的额外 reason 门、Web 补给对 Bot ready 的依赖、配置错误先撤退的行为、`supervise` 的 `--apply` 人工开关（改为默认执行、`--dry-run` 预览）。
- **默认化**：预算（500 万/2 万）、安全目的地、商店、三条路线、清包与装备购买（默认关闭）、撤退失败后的原计划恢复。
- **保留**：角色/实例/场景身份、活动 Bot 检查、低水位事件与会话归属、`control_released`/放键、到达地图一致性、商店/商品/报价/预算/数量/金币回执、未知事务不重放、共线锁与单会话消费。

## 5. 回归与验收映射

| 要求 | 离线回归 | 真实客户端验收（隔离 dev） |
| --- | --- | --- |
| 标准角色配置即可完成撤退→补给→回图→恢复打猎 | `test_bot_supply` preflight 标准配置用例；`test_supply_supervisor` 预检→撤退→cycle 顺序；`test_supply_precheck.lua` 决策握手 | 低水位自动触发一整轮 |
| 预检失败不打断正常移动 | `preflight` 拒绝原因用例；supervisor 预检拒绝不建租约/不接管 | 撤掉路线或制造无商店条件后观察 Bot 仍在 hunt 移动 |
| 已经够用时不撤退 | Bot `already_full` 用例；supervisor 回执映射 | 库存充足时显式补给返回 `already_full`，无撤退事件 |
| 未知购买结果不重复扣款 | `test_bot_supply` 未知交易/中断不留 lease/不重放用例；`test_supply_supervisor` unknown fence | 已处理会话重跑被拒；未知结果注入后不再自动购买 |
| 未发生交易失败自动恢复原计划 | `test_bot_supply` `resumed_original` 用例 | 预检通过后交易前失败，Bot 自动回猎图 |

原始证据保留在所属环境；本文件只记录结论和可复核入口。
