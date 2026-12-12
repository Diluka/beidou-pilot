# Bot 执行模型：目标、任务、执行体与调度

- 状态：当前路径见下节，后文保留分期设计和历史验收。P3 已接入独立快捷战斗及导航中的可选沿途防御。
- 适用：Bot 低级执行层（同图移动、战斗等），以及上层能力/行为如何委派与组合。
- 关联：[脚本框架：事件驱动与插件化](BOT_FRAMEWORK.md)、[伴游机器人设计与路线](COMPANION_BOT.md)、[跑图途中清怪代价研究](TRAVEL_COMBAT_STUDY.md)、[#742 寻路自纠错](https://github.com/Diluka/beidou-pilot/issues/742)。
- 关系：本文设计 Bot 的下一代低级执行层，不修改已收口的脚本框架、主控和插件主机；旧 `move` 与旧行为会话冻结并逐步退役。

## 当前默认运行路径

默认 Bot 使用 `bot/agent_main.lua`，由 manager 监督 scheduler、movement 和 combat 会话；镜像缺少新入口时 CLI 回退旧 `bot/legacy/main.lua`。手动使用旧行为可运行 `tools/botctl legacy dev/NAME`（等价于启动时指定 `--legacy`），新旧 Bot 不应同时运行。

启动新版主控必须在角色 `bot/config.conf` 中指定 [四转职业目标](../bot/README.md#新版职业模块)。转职、AP 和 SP 按同一计划串行处理。加点时主控短时发布 `agent.profession.allocating`，调度器暂停，移动和战斗分别释放自己的输入。只有转职要求主控和执行体全部结束：主控保存当前目标并交接，宿主检查原生终态和角色身份后调用 `quick advance`，再续启主控。原目标仅在同一角色、地图、场景代次的对应交接中恢复，普通重启不重放旧目标。

快捷移动从当前地图的 `targets.json` 选择平台、NPC 或玩家；可用 `tools/botctl targets dev/NAME` 查看列表。提交时校验当前观察和目标有效性，manager 将命令转换为 Goal，经共享事实交给调度器，并将终态写回移动结果。空列表表示当前没有可选对象，并不等于等待发布。`targets.json` 同时发布当前地图怪物（`mobs`）与传送门（`portals`），供 Web 战斗选择与移动到传送门。

新框架 `quick move` 选择同图 NPC、玩家、平台或传送门。默认只有 movement。勾选「尽量不受伤害」或使用 `--avoid-damage` 时，导航 Goal 另派 combat，沿途只处理当前行走段前方的威胁。`quick combat` 则由战斗指定站位，让移动接近、拉开和转身。两者都默认自动选技，也可单独指定 `--skill-id`；配套的 `--proximity-range` 只用于开发服测试。用法见 [CLI](CLI.md)。

新版 `quick hunt` 在当前地图持续狩猎。跟随等旧行为仍可用 legacy；新版狩猎不跨图，没有常驻 survival，不自动喝药、拾取、补给或复活。

### 野图待机

主控没有外部任务时显式发布 `kind=idle`，主控失联或单独启动调度器不会触发自动移动。调度入口没有开发目标时才启用 `lib.agent.idle_refuge`。同一角色、场景连续空闲 `idle_refuge_delay` 秒（默认 5，0 关闭）后，每秒复核一次。加点暂停不计时，`stop`、`stay` 或换图会撤销旧移动并重新计时。新任务优先，不为避险伪造外部命令、回执或转职恢复请求。

`lib.refuge` 根据静态刷点和本端当前活怪的位置，排除刷怪、占用、步行、小台阶或向下掉落可达的平台。角色已在合适平台时不移动，否则按实际移动能力在可达候选中选路。没有可达平台时，尝试有顶部出口和足够净空的绳内点。只提交同图 `navigate`，由 movement 执行并放键；到达后以实际接地平台或挂绳位置复核，被击落后从新落点重选。移动失败的目标跳过 10 秒，避免反复选择走不通的路线。没有完整怪物列表、目标受威胁或无路时停手等待，既不攻击也不把等待当作安全。`agent/idle/refuge` 在决策变化时记录原因，`anchor` 对应平台或绳索编号。

跳跃或攀绳中途不会因怪物位置变化而撤单，等落脚或挂到目标高度后再复核。地面怪短时无法定位时，不把观察缺口当作需要跳下平台去挂绳的依据。如果停止时已经挂在绳上，重新待机后只沿当前绳段寻找有净空的位置，不先跳回怪群。

### 持续狩猎

`quick hunt`、Web「狩猎」和默认主控收到的 `hunt` 邮箱指令共用一个 Hunt Goal。调度器只负责槽和生命周期，在两项任务均已激活时调用处理器；选点由 Lua 的 `hunt_handler` 决定，不直接触碰 `player`。移动和战斗各接单一次，按 `agent.combat.directive` 的最新有效版本执行。指令绑定请求、目标、两个任务、地图及场景代次，内容不变时只续期。执行体按 `hunt_version` 回传阶段反馈，旧区的到达或空区反馈不能结束新区。真实退出、取消或安全中止时收回两项任务。

- **清附近**：以开始处左右各 200、上下各 120 像素圈定区域。同台优先，初始邻层只纳入原地能打的目标。战斗选技、选怪和提出站位，移动执行；不因其他区域短暂变密而中断。区域不随走位无限移动，明确受阻的对象短暂跳过。两次确认没有可打对象才选下一群。
- **选战场**：只看本端当前活怪，以平台分组、同尺寸窗口去重计数，结合攻击几何筛选有可达站位的候选。怪多优先，同数比较预计到达耗时；比较考虑地形边、落脚位置和最后的步行，执行仍由移动实时规划。没有候选先等刷新，再按未探过的可达刷怪平台探路。静态刷怪点不计入怪数，不使用热力图。
- **动态转场**：移动主导，默认沿途防御。目标战场只决定去向，途中只攻击合适的挡路怪。约每 0.5 秒复核；新战场怪数不能更少，`2 ×（新怪数 − 原怪数）＋ 原剩余秒数 − 新剩余秒数` 至少为 4、同一候选连续两次达到门槛、距上次普通改道至少 2 秒才切换。例如 2 只剩 3 秒与 5 只剩 4 秒相比，后者收益 5 秒。原战场确认清空或路线失败则绕过冷却重选。关键动作中不抢转向，安全落脚后复核；能接战就交给战斗，不要求先到怪群中央。
- **路线受阻**：转场不因同群小幅移动而频繁重走跨层路线。接近时才调整已失效的落点。原版下跳明确未离地且仍接地时只重试一次；失败后避开该下跳，保留可用的走落路线。移动反馈中的临时禁边同时约束战场选择和刷怪点探路，等待时也会过期。
- **暂停和停止**：现场不完整或没有可用攻击时暂停，恢复后复核原战场。移动到达和区域暂空都不是整场终态。新命令可以取代狩猎；换图、死亡或生命触及下限时结束。`agent/hunt/decision` 记录阶段与改道原因；`targets.json` 中的 `hunt` 发布当前进度，`attacks` 是请求数，`hits` 只统计可比较的 HP 下降，不等于击杀。

下文包含历史设计与当时的交付记录，与当前默认路径不一致之处以本节为准。

## 0. 一句话结论

把低级动作从“库函数 + 各调用方各自重试”改为“目标协议 + 任务调度 + 独立执行体”：Goal 只表达意图，Handler 只拆任务，Task 是唯一的执行/挂起单位，Executor 只写自己的动作槽，Slot 是并发边界，Scheduler 统一分配、等待和恢复。复杂行为由低级能力在运行时组合产生，不写高级行为代码。

## 1. 背景与问题

### 1.1 现状

- `bot/lib/move.lua` 是“边列表执行器”：调用方先算出路径边，再交给它逐 tick 执行；它不持有目标，不负责重规划。
- 路径规划在 `bot/lib/terrain.lua`，业务目标与恢复策略散落在 `target`、`travel`、`hunt_phase`、`follow_phase`、`loot`、`quest_hunt`、`main` 等调用方。
- 同一种“从 A 到 B”的失败，在不同入口行为不同：`target` 一次边失败就放弃，`travel` 有界重规划，hunt 跳过平台，follow 重新计算，main 撤退有独立状态机。
- 动作槽现在只允许一个 normal 持有者（另有一个 urgent 通道），因此移动 + 拾取、移动 + 普攻这类并发无法表达，只能在同一会话里交替执行。

### 1.2 已有证据

- [跑图途中清怪代价研究](TRAVEL_COMBAT_STUDY.md) 表明：横向怪区硬跑优于站桩清怪；垂直小平台爬升的瓶颈是移动执行可靠性和“边走边打”能力缺失，而不是清不清怪的二选一。站桩清怪会把角色送进怪堆并被击退掉层。
- 因此第二个执行体（战斗）不能沿用“停下清怪”的形态；要支持低伤通过，必须先有移动与攻击的并发/协调能力。
- [#742](https://github.com/Diluka/beidou-pilot/issues/742) 已给出“从客户端实际状态重算、优先活着到达”的行为需求；本文是它的执行层实现载体，但不替代其验收。

### 1.3 为什么现在做

- Bot 脚本框架已按插件/会话模型收口，接下来进入模块专项。
- 现有 `move` 的边执行知识值得保留，但它的职责边界和调用方式不适合继续在上面叠高级能力；重写执行层比继续加补丁可靠。

## 2. 目标与非目标

目标：

- 同图 A→B：从可信的实际状态出发，允许偏差、失败、观察中断和重规划，目标是活着到达或安全退出并报告，不是最短路径或固定帧。
- 低伤/低损通过：战斗执行体可清障、可做移动相容的攻击，与移动执行体并发，不用“站桩清怪”换通过。
- 低级能力可组合：扫地、边走边打这类行为由移动、拾取、攻击等低级能力在运行时组合产生，不编码专门的高层行为。
- 新能力接入只增加执行体/Handler，不改调度器和现有执行体。
- 旧实现冻结、可回退、逐步退役；每步有离线测试和真机证据。

非目标：

- 不设计通用目标 DSL、效用评分系统、行为树库或“高级行为 Handler 库”。
- 不把“涌现”作为验收指标；它只是设计方向。
- 不在第一版覆盖跨图、补给、事务、生存策略细节；它们继续走现有路径或后续单独设计。
- 不修改 `bot/lib/move.lua`、现有行为会话、插件主机和主控；新旧同角色不同时运行。
- 不承诺任何地图都可无伤通过；只要求可观察、可安全退出、可解释。

## 3. 基础对象

### 3.1 总览

```text
GoalSpec（意图，数据协议）
   │
   ├─ Handler（目标处理器/策略：只拆任务、判终态，不写动作）
   │      │
   │      ▼
   │   目标任务（Task）
   │
   └─ 低级能力（Executor：按偏好和世界条件自启动任务，只用自己的主槽）

Task（统一执行单元：挂起/资源/取消/汇报）
   │
   ▼
Scheduler（任务池、槽表、等待/唤醒、抢占/恢复、事件）
   │
   ▼
Executor（真正写动作的独立执行体）
   │
   ▼
Slot（动作资源，并发边界）
```

### 3.2 Goal（目标协议）

Goal 不是固定枚举，而是一份按需组装的意图数据：

```lua
GoalSpec = {
    kind = "...",     -- 由注册的 Handler 解释
    target = ...,     -- 点、实体、区域或后续扩展的业务参数
    hints = {...},    -- 可忽略的建议，见 3.8
}
```

- 生命周期从提交到完成/取消，由创建方保留取消权。
- 新目标类型 = 注册新的 Handler；Scheduler 不认识 `kind`。
- 目标不直接绑定执行体，也不直接执行动作。

### 3.3 Task（执行单元）

Task 是唯一的调度、挂起、资源申请和取消单位。执行体只是执行者，挂起的是 Task，不是执行体。

```lua
Task = {
    id,
    source = "goal" | "executor",  -- 仅用于调试/审计
    goal_id,                       -- 来自 Goal 时存在
    executor,                      -- 由哪个执行体执行
    slots = {"move"},              -- 需要占用的动作槽
    params = {...},                -- 执行参数，例如目标、到达半径、停留策略
    hints = {...},                 -- 偏好建议，可忽略
    state,                         -- pending / active / suspended / done / failed / cancelled
}
```

两种创建方式，但只有一种 Task：

1. Handler 从 Goal 拆出的任务（跨能力、需要协调的意图）。
2. 执行体按自己的偏好自启动的任务，**只能使用自己的主槽**，不需要 Handler。

### 3.4 Handler（目标处理器）

- 只做“目标拆解 + 终态判定”，不写动作、不持有执行状态。
- 通过创建 Task、观察 Task 结果来组合行为；不生成子目标树。
- 不实现高级行为（扫地、清图、风筝等）；这些靠低级能力组合。
- 目标完成/失败由 Handler 判定；Scheduler 只负责调度和通知。

### 3.5 Executor（执行体）

- 独立 tick 会话，同一时刻最多执行一个活动 Task。
- 只写自己主槽对应的动作输入；不直接调用其他执行体、不读其他执行体内部状态。
- 接收 Task 后自主执行自己的策略；汇报进行中状态、终态和特殊情况（如需要子任务、资源不足）。
- 默认单槽；多槽 Task 只作为需要动作原子性的例外，由 Scheduler 显式分配。

### 3.6 Slot（动作槽）

Slot 就是现有动作资源（`move`、`skill`、`pickup`、`item`，以及事务槽 `equip`/`auto_ap`/`skill_up`），不是新的“执行体槽位”。并发度只由 Slot 决定。

- 占用模式：`exclusive`（普通目标不能覆盖，例如生存回血需要不受干扰）、`preemptible`（更高优先级目标可以夺走，原 Task 回到池中等待恢复）。具体的抢占策略后续按模块成熟度逐个补充，不在基础结构里写死。
- 获取：Scheduler 统一执行“按固定顺序尝试获取 → 拿不齐则释放已获取 → 进等待池 → 槽释放时唤醒”。执行体不自己抢槽。
- 等待超时：等待太久拿不到槽时，Task 返回 `resource_unavailable` 给 Handler 改策略；这是等待耐心，不是执行 deadline。
- 执行本身没有外部 deadline：执行体没有报告问题就继续执行。

### 3.7 Scheduler（调度器）

- 独立 tick 会话，持有任务池和槽表；任务池是挂起的集合，不是全局 LIFO 栈；栈只是池的一种恢复策略。
- 统一处理：槽分配、等待/唤醒、挂起/恢复、抢占、取消、事件记录。
- 不做业务决策、不做效用评分、不理解 `kind`。
- 记录可解释事件：谁申请了什么槽、为什么等待/被拒绝/被抢占/恢复；否则运行时组合无法调试。

### 3.8 偏好（Preferences）

- 每个执行体有自己的默认偏好；Goal/Task 可以附带给 hints 覆盖。
- hints 是命名空间化的附带数据，执行体认识就采纳，不认识就无视；不校验、不报错、不因 hint 不满足而失败。
- 示例：拾取半径、最小掉落数量、是否只在顺路时拾取；攻击的交战半径和“尽量不掉血”的倾向。
- 偏好是数据，不是硬边界；后续补偏好不改结构。

### 3.9 涌现

- 设计方向：基础规则足够简单，复杂行为由运行时的任务组合产生。
- 不预建效用系统、阈值框架或高级 Handler 库；等实际需要再补。
- 扫地、清图不作为显式行为实现；它们是移动 Task 与拾取/攻击执行体的偏好任务并发组合的结果。

## 4. 并发、组合与恢复

### 4.1 并发

- 槽集不相交的 Task 可以同时 active：移动 + 拾取、移动 + 攻击、移动 + 用药。
- 槽冲突时互斥：跟随与导航同时要 `move`，只有一个 active，其余等待或按优先级抢占。
- 不支持“同一执行体同时执行两个 Task”。

### 4.2 静态与动态目标

导航 Task 用一个参数区分：

- `stay_after_arrival = false`：静态目标，到达即完成；
- `stay_after_arrival = true`：动态目标，到达后继续跟随，目标移动就重新规划，直到取消或 Handler 判定结束。

目标丢失、换图、超范围属于 Handler/偏好决策，不塞进这个开关。

### 4.3 挂起与恢复

- 挂起单位是 Task：挂起即释放占用的槽，进入池中。
- 恢复时重新申请槽，并从实际世界状态重算，不保存旧的边、路径进度和动作时序。
- 不设置全局 deadline；只有执行体主动报告 `blocked` / `failed` / `unsafe` 或外部取消。

### 4.4 组合与等待

- 组合通过 Handler 创建 Task 完成；Task 之间不直接互相调用。
- 执行体可以返回“需要子任务/需要配合”的结构化结果，由 Handler 决定是否创建；执行体不自己创建跨槽任务。
- 委派/等待关系必须无环；被委派方不得反过来等待其祖先。首版移动与战斗的相互需求通过“新的移动 Task”表达，不形成等待环。

### 4.5 多槽 Task

- 默认拆成单槽执行体 + Handler 组合；拆不开的动作原子序列才允许一个 Task 同时申请多槽。
- 多槽获取同样由 Scheduler 统一尝试/回滚/等待。

## 5. 运行时形态：多会话（已确认）

维护者已确认采用 **B：多会话**。Scheduler 与 Executor 各自是独立 tick 会话，通过共享事实/事件通信；不采用单会话协作式。

### 5.1 会话划分

- **调度会话**：持有任务池、槽表、等待/恢复、目标与任务生命周期；不持有 `game.player`，不写动作。
- **执行体会话**：movement、combat、pickup、survival 等各自独立；每个执行体只写自己主槽的输入，按会话归还。
- **观察者会话**：沿用现有只读会话；工具和 CLI 通过事实/事件读取状态。

### 5.2 跨会话协议

- 只使用扁平标量的共享事实与事件（现有 `shared` / `events`），不直接跨会话调用，不传 Lua 表对象。
- **任务下发**：调度会话发布任务事实（`task_id`、`executor`、`slots`、`params` 的扁平字段、`hints` 扁平字段、版本）；执行体读取并 ack。
- **状态与结果**：执行体发布状态/终态事实和事件（如 `movement/state`、`movement/result`）；调度会话消费并推进任务。
- **取消/暂停/恢复**：调度会话发布控制事实；执行体在同一 tick 观察到后释放输入并 ack；输入释放以 Runtime 的 `control_released` 为准。
- **执行体崩溃**：Runtime 结束该会话并释放输入；调度会话按会话状态/心跳发现后重建任务或返回失败，不挂死。

### 5.3 时序与延迟

- 每个会话按自己的 tick 档位运行；任务下发到执行体开始执行最多延迟一个执行体 tick。
- 调度会话不逐 tick 驱动执行体，只观察事实/事件；执行体内部逐 tick 执行自己的状态机。
- 输入槽的所有权由 Runtime 按会话维护；调度器不写输入。

### 5.4 槽与抢占

- 默认每个执行体静态拥有一个主槽，调度器据此判断并发；需要独占/可抢占时，调度器通过控制事实暂停或恢复执行体，由执行体自己放键。
- 多槽 Task 仍由调度器统一分配；执行体只执行被授权的槽。

### 5.5 代价与控制

- 跨会话协议和 tick 延迟是 B 的主要成本；用扁平标量、单一槽归属和固定控制消息控制复杂度。
- 新增一个调度会话；旧 Bot 主控和插件主机不变，新运行时独立接入。

## 6. 与现有实现的关系

- **新 movement 独立建设**，不改造 `bot/lib/move.lua`。旧 `move` 保持现状，消费者逐个迁移；新 movement 只吸收其已验证的边执行经验（绳、跳、助跑、落地确认等）。
- **旧行为会话与 `arbiter` 冻结**，不在此设计中修改；新运行时作为独立路径接入，通过开关或会话切换启用，同一角色不同时跑新旧两套。
- **主控与插件主机不变**；主控仍负责托管、仲裁接线和事务动作代理。
- **迁移期**：navigate/follow/hunt 等调用方逐个从旧路径切到新运行时，旧路径保留到对应真机验收通过后再删。

## 7. 分期计划

| 阶段 | 交付 | 验证 |
| --- | --- | --- |
| P0 设计冻结 | 本文档：对象、协议、状态机、不变量、偏好、运行时形态、迁移策略 | 维护者评审 |
| P1 最小内核 | 调度会话、执行体协议、槽表、任务池、等待/回滚/超时、偏好自启动；假执行体与假传输 | 离线测试：并发、槽冲突、挂起恢复、等待超时、目标/任务生命周期；跨会话协议用假 transport 验证 |
| P2 movement 垂直切片 | 新 movement 执行体 + 真实 Bot 接入；旧 `move` 不动 | 真机同图 A→B：从实际状态出发、偏差重规划、活着到达、放键 |
| P3 combat 执行体 | 战斗执行体；与移动并发，支持清障/移动相容攻击 | 真机含怪地图低伤通过：到达、HP 损失、清障过程可解释；与硬跑基线对比 |
| P4 迁移与退役 | navigate/follow/hunt 逐个切换；旧行为会话和 `move` 逐步退役 | 每个调用方真机验收；旧路径删除后回归 |

P3 的进入条件：P2 的移动与槽模型稳定，且已验证移动 + 另一执行体并发不会互相破坏输入。

## 8. 验收与证据

离线：

- 假世界 + 假执行体测试：槽不相交并发、同槽冲突等待/回滚、等待超时改策略、挂起释放槽、恢复重算、执行体偏好自启动、Goal/Task 终态。
- 旧测试保持通过；新内核不依赖游戏客户端。

真机：

- 开发服隔离环境，按当时授权选择角色、地图和怪群条件。
- P2：同图 A→B；覆盖初始偏差、落到其他平台、观察中断、动作受扰；确认到达、输入释放、事件可解释，无地图/平台/门名硬编码。
- P3：含怪地图低伤通过；记录到达、HP 损失、战斗与移动的并发关系；确认不是“站桩清怪”。可复用 [跑图途中清怪代价研究](TRAVEL_COMBAT_STUDY.md) 的地图和路线作为对照。
- 证据记录到对应工作台 `STATE.md` 和 PR；未知或未确认结果不写成成功。

指标：

- 到达/未到达、角色是否存活、输入是否释放、HP 损失、任务/槽事件序列、重复无进展动作次数。
- 不以最短路径、固定帧数或特定地图脚本作为验收条件。

## 9. 风险与限制

- **移动相容攻击尚未验证**：现有研究显示站桩清怪不可行；P3 需要真机验证“边打边走/控位攻击”是否可行。若不可行，低伤通过可能需要改为绕行、等待或风险加权选路，届时再调整 P3 验收。
- **跨会话成本**：多会话带来协议、tick 延迟和崩溃恢复逻辑；调度会话必须能处理执行体缺位、重启和输入未释放，不能用忙等或无限重试。
- **涌现的可解释性**：组合行为出现后，需要事件记录和偏好可调，否则难以定位；P1 就要保留审计事件。
- **崩溃隔离**：执行体会话独立崩溃会被 Runtime 结束并放键；调度会话不能假设执行体永远在线，必须按事实和会话状态判断。
- **旧知识迁移**：`move` 的边执行细节是长期真机证据积累，迁移必须逐条验证，不能整体重写后一次性替换。
- **性能**：Scheduler 与执行体每 tick 运行；规划、路径缓存和事件记录都在预算内，按 tick 预算实测。

## 10. 未决问题

1. 跨会话协议的最小字段和版本/幂等语义；执行体重启后如何恢复任务。
2. 生存/高优先级抢占的具体策略：优先级由谁给、是否允许普通 Task 声明 exclusive；后续按模块成熟度补充，不在第一版写死。
3. 偏好的命名空间、默认值位置（执行体代码还是数据文件）和文档化方式。
4. 多槽 Task 的准入条件（哪些动作必须原子成组）。
5. Handler 的注册与归属：导航 Handler 是否属于 movement 能力包；Handler 是否允许用户/插件扩展。
6. 跨图移动的边界：同图 movement Task 在换图时如何挂起、由谁接管；本文只定义同图。
7. 事件与观测 schema：任务/槽事件的最小字段和保留周期。
8. 与 CLI/现有 Bot 生命周期的接入方式：开关、会话名、状态投射和停止语义。

## 11. movement 详细设计（P2 草案，待确认）

### 11.1 定位与范围

- 同图 A→B 的独立执行体会话，只持有 `move` 槽。
- P2 只做静态点/平台目标和同图移动；不负责战斗、跨图、补给和高层业务。
- 动态实体目标、跨图交接后续再接。

### 11.2 会话与协议（B 多会话）

- 调度会话发布 `movement.task` 事实：`task_id`、`version`、`goal_kind`、`x`、`y`、`platform`、`tolerance`、`stay_after_arrival`，以及扁平的 hint 字段。
- movement 读取任务后发布 `movement.ack`，执行中发布 `movement.state`（阶段、实际平台/坐标、进度、尝试/重规划次数、最近失败原因），终态发布 `movement.result`（`arrived` / `blocked` / `failed` / `cancelled`）。
- 调度会话通过 `movement.control` 事实下发 `run` / `pause` / `cancel`；movement 在同一 tick 观察到后释放输入并 ack，调度会话以 Runtime 的 `control_released` 和会话状态确认。
- movement 会话崩溃或结束：Runtime 释放输入，调度会话按会话状态发现后重建任务或返回失败；movement 重启后从实际世界重新开始，不恢复旧执行状态。

### 11.3 内部状态机

```text
waiting_observation → planning → executing → monitoring
        ↑                │            │           │
        └──── 状态不可信 ─┴─ 偏差/失败 ─┴─ 重规划 ──┘
                                              │
                                   arrived / blocked / failed / cancelled
```

每个 tick：观察门禁 → 目标解析 → 按需规划 → 执行当前边 → 采样监控 → 恢复或终态。

### 11.4 计划是建议，不是精确契约

`terrain.plan` 返回的边带有可执行区间信息，例如 `directional_launch` 中的 `corridor_left` / `corridor_right`、`launch_x`、`start_x`、`runup_distance`、`min_speed`、`window_before` / `window_after`；其他边类型有自己的起点/落点/高度/绳轴参数。

- 这些参数说明“该动作在什么范围内可能成立”，不保证逐像素准确，也不保证一次执行成功。
- movement 在区间内选择执行位置，不把计划点当成必须命中的点。
- 规划本身也会错：计划失败、实际落点偏离、模型与实际不符时，一律以实际观测重算，不为维护旧计划而修正事实。

### 11.5 执行观测记录

“持续采样”的数据源是 Runtime 每 tick 提供的全局观察：当前快照、`character.x/y/velocity/physics`、场景、平台投影等。Runtime 不向动作会话提供通用的跨 tick 历史缓冲（`context.previous_observation` 只用于受管观察者重启；metrics/map_heat 是独立领域模块，不能当作 movement 的通用历史）。

因此 movement 不新建采样子系统，只做两件事：

- 每 tick 从 Runtime 观察读取当前值；
- 在当前边的一次尝试期间，保留最近若干条局部记录，用于失败归因（位置选错、被击退、场景变化）和执行位置调整。

局部记录字段：时刻、相位、位置/速度、接地、平台、绳附着、可读动作状态。失败时把摘要写事件；正常执行不刷日志。若 Runtime 将来暴露历史观察接口，直接替换数据源。

### 11.6 失败分级与恢复

按证据逐级处理，避免“一次失败就放弃”或“无限重试”。基础 movement **不改变操作方式**（例如换跳跃时机、改用另一种跳跃技巧、借击退等），这些属于操作技巧，留给后续技巧层；基础 movement 只在同一动作的计划区间内调整执行位置，然后重规划或安全退出。

1. **观察门禁失败**：世界/角色/场景不可信或正在换图 → 不动旧计划，放键等待或从实际状态重算。
2. **执行位置调整（单次失败，同一种动作）**：失败可归因于执行区间选择（助跑不足、起跳点偏差、落点偏近/偏远、绳轴偏移）时，在区间内换执行位置重试。候选有限且可复现，如计划点、区间中心、按失败方向偏移；一次只改一个变量，并记录所用位置。
3. **重新规划（同因多次失败）**：丢弃剩余计划，由 movement 带上实际起点、目标、临时避让集合调用 `terrain.plan`；terrain 返回新方案，movement 只消费结果。
4. **临时不可达（多次调整后仍失败）**：在同一 `scene_generation` 内，同一 edge key 在不同执行位置、不同起始状态下多次失败，才把该边临时标记为不可达。TTL 到期、场景变化或世界状态明显变化后允许重试；不做永久封边，不做地图/平台特判。
5. **安全退出**：无替代路径、无法确认状态或持续无进展 → 放键并返回 `blocked` / `failed`，带失败位置、采样摘要和已尝试的调整，不虚报到达。

另外：

- 同一状态、同一执行位置、同一失败原因重复出现时立即升级到临时不可达，不原地空转。
- 临时避让/不可达是 movement 会话的内存状态，按场景代次隔离，TTL 到期或状态变化后重试。

### 11.6.1 中断、击退与现实重新定位

击退、受击位移、陷阱弹开等属于“中断”，不是“边执行失败”；单次中断不判边不可达。

落点确认后，先按实际位置重新定位，再决定是否重算：

- **仍在当前计划节点/同一平台**：只校准 x/y（必要时重选该边的执行位置），延续计划，不重算、不记失败。
- **落在剩余计划路径上的后续平台（或当前边的目标平台）**：跳过已过的节点，从该平台继续，不重算。
- **落在计划外但安全**：单次意外只从实际位置做局部重算（重新解析目标并规划），不把原边判死、不计入边的不可达；能重新找到通往目标的路线就继续。
- **同一路段/边在短时间窗内多次中断**（不同尝试、不同位置、证据一致）：临时避让该路段/边，改线路；当前没有战斗/技巧等可协作模块时，只能重算、避让或安全退出。

中断次数与执行失败次数分开计数；中断计数按 `scene_generation` + 路段/边 + TTL，场景变化或状态明显变化后重置。单次中断不触发整条路线重算；多次中断才升级为避让。

静态陷阱、弹飞障碍的“通过技巧”（借击退、跳跃时机、无敌帧等）不属于基础 movement，放 M5 及后续技巧层；P2 只把它们当普通中断处理。

### 11.7 与 terrain 的关系

- **规划和重规划都由 terrain 负责**：`terrain.build` / `terrain.plan` 是纯函数，建图、寻路、换起终点、给避让条件后重新出方案，都是它的职责。
- movement 负责发起：何时规划、用哪个实际起点、目标、临时避让集合和偏好约束；然后消费 terrain 返回的方案。执行位置选择、观测、中断恢复、避让 TTL 仍由 movement 持有。
- 现有 `blocked` 选项已支持 `"from:to"` 与 `"from:to:kind"`，作为临时避让入口；边 key 需要稳定标识（from/to/kind/provenance）。
- 若现有规划输出缺少执行区间字段，先由 movement 侧派生或扩展，不回改旧 `move`。

当前 `terrain` 还是共享库（旧 `main`、`travel`、`target`、`combat`、`move`、`hunt`、`loot`、`equipment`、`map_heat_observer` 等 19 处调用）；新执行层迁移完成前不能改坏旧调用方。movement 需要的扩展先以可选参数加入，旧调用方不传即保持原行为。

### 11.8 边覆盖顺序

- M1：walk / step / 最终走；
- M2：jumpup / drop / downjump / horizontal_jump；
- M3：rope_grab / rope_climb / rope_hop / rope_leave；
- M4：portal / 门户按上。
- M5（后续，不在基础 movement）：movement 的后期强化，包括陷阱/击退应对等操作技巧；每个技巧都要先验证实际效果，再决定使用时机，走单独技巧层或能力接入；基础 movement 只负责中断恢复、避让和安全退出。

每档先过 fake world，再上真机；旧 `move` 保持原样。

### 11.9 验收补充

- fake world 模拟“计划区间不准”：同一跳计划点失败，调整执行位置后成功；连续失败后临时不可达并绕路；TTL 到期或场景变化后可以重试。
- fake world 模拟中断：击退后落在计划路径内 → 延续不重算；落在计划外 → 局部重算但原边不判死；同一路段多次击退 → 临时避让；陷阱按中断处理。
- 真机记录每次失败的执行位置、观测摘要、调整动作和最终结果，证明不是盲目重试；击退样本记录落点、是否延续/重算、最终到达。
- P2 只验证移动本身是否到达和安全释放；战斗清障和低伤通过属于 P3。

### 11.10 待确认

- 规划归属：`terrain` 负责建图、寻路和重规划（纯函数，无状态、无策略）；movement 负责何时发起、用哪个实际起点/目标/避让集合发起，以及消费结果和决定后续恢复。现在不单开规划器会话/组件；将来换规划算法只替换这个纯函数边界，movement 闭环不变。
- P2 范围：建议先 M1/M2，绳和门户放 M3/M4；陷阱/操作技巧放 M5。
- 动态实体目标：建议 movement 稳定后再接。
- dev 入口与监督：建议新运行时独立会话，P2 由外层 CLI/workbench 监督，生产自愈放 P4。

## 12. P2 交付与 dev 入口（2026-12-03）

### 12.1 已交付

- P1 最小内核：扁平标量跨会话协议、调度会话（目标/任务/槽/等待/取消/执行体存活检查）、navigate Handler、dev 目标来源。PR #802。
- movement 执行体：同图 A→B 闭环，观察门禁、目标解析、规划/重规划、执行位置重试、临时避让、受击中断重算、末段补走。PR #802。
- 边类型：walk/step（M1）、jumpup/horizontal_jump/drop/downjump（M2，PR #803）、rope_grab/rope_climb/rope_leave（M3，PR #804/#806）、portal（M4，PR #805）。
- 附加能力：目标协议 `block` 避让项进入 `terrain.plan` blocked；movement graph 构建接入 `lib.shortcut.attach`；`movement.edge_*` / `movement.replan` / `movement.interrupt` 审计事件。

### 12.2 dev 运行步骤

```bash
# 1. 用目标提交重建客户端并确认入图
workbenches/workbench dev/NAME rebuild --ref <sha>
workbenches/workbench dev/NAME open

# 2. 停止默认 Bot，避免旧行为会话争用 move 槽
tools/botctl stop dev/NAME

# 3. 写目标（host 路径对应容器 /work/bot/agent-goal.conf）
cat > private/workbenches/dev/NAME/bot/agent-goal.conf <<'GOAL'
id=dev-1
kind=point
x=3572
y=124
tolerance=12
# block=27:29,29:28,28:26   # 可选：排除普通边，强制门户/特定边
GOAL

# 4. 先起 movement，再起 scheduler（均为独立 tick 会话）
workbenches/workbench dev/NAME script start /opt/beidou-pilot/bot/agent_movement.lua --continuous
workbenches/workbench dev/NAME script start /opt/beidou-pilot/bot/agent_scheduler.lua --continuous

# 5. 观察（events.jsonl 里 type 为 agent/*）
tail -f private/workbenches/dev/NAME/bot/events.jsonl | grep agent/

# 6. 收尾
workbenches/workbench dev/NAME script cancel --session <scheduler-id>
workbenches/workbench dev/NAME script cancel --session <movement-id>
rm private/workbenches/dev/NAME/bot/agent-goal.conf
workbenches/workbench dev/NAME close
```

### 12.3 证据

- PR #802：P1 内核 + M1 同平台移动；
- PR #803：M2 跳/落/下跳 + 执行位置重试/临时避让；
- PR #804 + #806：M3-A 绳抓取/离开，rope_climb 复验后启用；
- PR #805：M4 门户 + `block` 避让；
- 真机记录：开发角色工作台 `dev/framework-t4` 的 `STATE.md`（2026-12-03 各段）。

### 12.4 当前限制

- 只覆盖同图移动；跨图仍由旧 `travel`/调用方负责，尚未迁移。
- 生产启动路径尚未接入：dev 入口需手动起两个会话；真实调用方（navigate/follow/hunt 等）迁移后再替换旧 `move`。
- 绳边暂支持 rope_grab/rope_climb/rope_leave；rope_hop 与 terrain 旧 `rope` 候选边未纳入。
- combat 执行体尚未设计/实现，movement 与 combat 的并发协同未验证。

## 13. combat 执行体：C2 草案已退役，C3 见 §13.8

> C2 单目标实现（`lib/combat_executor.lua` + `range_policy=proximity` 默认行为）已由
> [#816](https://github.com/Diluka/beidou-pilot/issues/816) 的 directive 契约替换，
> 本节仅保留当时的草案与历史记录；当前实现见 §13.8。

### 13.1 定位与边界

- combat 是第二个 Executor，**只持有 `skill` 槽**（普攻/技能输入），不写 `move`、不跳、不用物品、不拾取。
- 目标：对指定目标/目标组执行“接近条件 проверка + 攻击/技能”的单一能力；是否接近、何时停手由 Handler/上层策略组合 movement 等执行体决定。
- 不把旧 `lib/combat.step` 直接搬进来：它同时写 move/skill/jump，是“行为 + 移动 + 战斗”的混合体。combat 执行体只复用其中已验证的**纯几何/朝向/射程判定**，这些判定抽成不写输入的 helper。

### 13.2 Task 契约

```lua
Task = {
    executor = "combat",
    slots = {"skill"},
    params = {
        target = {kind = "object" | "nearest" | "area", object_id, radius, ...},
        attack_mode = "auto" | "melee" | "ranged" | "skill",
        skill_id,                   -- 可选，指定技能
        hp_floor,                   -- 低于该 HP 时报告 unsafe 并停止出手
        max_attacks,                -- 可选，本任务攻击次数上限
    },
    hints = {preserve_action = false, ...},
}
```

- `target.kind=object` 由上层传入当前观察到的 object_id，combat 不猜目标；`nearest`/`area` 是多目标能力演进的入口，首版可只做 object。
- combat 每个 tick 重新观察目标；目标消失/换实例 → 终态 `cleared` 或 `lost`，不重放旧目标。
- 没有外部 deadline；用“目标有效性 + 攻击次数/状态变化”作为停止条件，异常情况报告终态而不是无限重试。

### 13.3 内部结构

```
observe target → verify identity/presence
    → verify facing & range（纯 helper）
        ├─ 不满足：发布 need_facing / need_position / out_of_range，等 Handler 组合 movement
        └─ 满足：提交攻击/技能意图，节流并观察结果
                → target gone/cleared → 终态
                → HP 低于 hp_floor → unsafe 停止出手
                → 攻击次数/状态预算用尽 → 报告原因
    → cancel/control：撤下 skill 意图并汇报
```

- 朝向与射程判定必须使用当前原版几何和已验证技能表（沿用 `hunt_range` 等已验证结论），未知/未验证组合保守报告 `unverified`，不回退固定距离。
- 攻击意图保持与撤下遵循现有 tick 语义：同技能保持；目标/方向/事实变化时撤下；不产生新的一次性事务。

### 13.4 与 movement 的协同

- **并发**：movement Task 持 `move`、combat Task 持 `skill`，槽不相交即可同时 active；movement 的移动方向天然提供朝向，combat 只在前方/当前朝向与射程满足时出手。这是“边走边打/清图”的基础。
- **定位/朝向**：combat 不自己动。需要换朝向或拉近距离时报告 `need_facing(direction)` / `need_position(point/range)`；由 Handler 决定是否挂起当前 combat Task、派一个 movement Task（或带 `face` 偏好的移动）完成后再恢复。movement 可以增加可选 hint：`face_target_id`（在不需要水平位移时朝目标转向）或 `allow_pause_face`；是否实现由后续协同切片决定。
- **停止与抢占**：movement 需要停手清障时，Handler 可挂起 movement Task、让 combat 完成当前目标后恢复；生存执行体（item 槽）可独立并行，combat 只遵守 `hp_floor` 报告 unsafe，不抢生存决策。
- 协同不通过执行体互相调用实现：全部经 Handler/Task/共享事实，保持“Task 是挂起单位、Executor 只写自己槽”。

### 13.5 分步计划

| 阶段 | 交付 | 验证 |
| --- | --- | --- |
| C0 设计冻结 | 本节：Task 契约、终态、协同规则、验证场景 | 维护者确认 |
| C1 纯 helper | 从 `lib/combat` 抽取不写输入的朝向/射程/技能判定，离线测试 | 现有 combat/hunt 回归不变 |
| C2 combat Executor | 离线 fake world/player：目标前/后/超距/消失/取消/HP 低；只写 skill | 离线测试 + 真机单目标击杀 |
| C3 协同验证 | dev 专用组合目标（movement+combat 两个 Task）或真实 Handler | 真机：移动中攻击、目标清除、到达、放键；与旧 `hunt` 行为对照 |
| C4 接入真实调用方 | navigate/follow/hunt 逐步使用 combat；旧 `lib/combat` 冻结退役 | 每步真机验收 |

### 13.6 待确认

1. `target` 输入：首版是否只接受显式 object_id，由 Handler/策略选目标；还是允许 combat 内部做“最近/范围内”选择？
2. 定位/朝向：接受“combat 只报告 need_facing/need_position，Handler 组合 movement”的职责划分吗？
3. 并发默认：movement + combat 默认允许同时 active，由策略决定何时停移动清障；这个默认是否符合预期？
4. 多目标：首版是否只做单目标，多目标作为目标组/后续切片？
5. 验证脚手架：接受先加 dev 专用组合目标来做 movement+combat 真机证据，生产 Handler 后续再替换吗？

### 13.7 交付状态（2026-12-03）

- C2 首版已合并（PR #807，最终提交 `f84e1b8a`）：combat 执行体（skill 槽）、attack Handler、nearest 目标、dev `range_policy=proximity`、调度器结果状态直通，离线测试与 CI 全绿。
- 真机（dev/framework-t4，地图 `103030100`）完成两次真实击杀，目标 1000000006/1000000002 `cleared`，经验 26→78；目标背侧返回 `need_facing`，movement/skill/item 三槽并发生效，会话停止后 `control_released=true`。
- 限制：开发服 `give` 拒绝发放装备，已核验武器几何未接入真机，攻击真机暂用 dev proximity 代理；生产默认仍是 verified 策略。
- 待办：C3 Handler 级 movement+combat 协同（把 need_facing/need_position 变成自动移动+恢复），C4 真实调用方迁移与已验证武器真机几何。

### 13.8 C3 combat 执行体（#816 契约，2026-12-04 交付）

- 目录：`bot/lib/combat/directive.lua`（directive 解析/归属校验/区域判定）、
  `bot/lib/combat/executor.lua`（唯一执行路径）、`bot/lib/combat/dead_zone.lua`
  （死区样本）、`bot/lib/agent/attack_handler.lua`（Goal→task 拆解）。
- 契约：combat Goal 只表示战斗会话；攻击区域/模式/目标来自内联 task 参数或共享事实
  `agent.combat.directive`（可配 `directive_topic`），更新 directive 不重建 Goal、
  不产生新的 `combat.accept`、不释放 skill 槽。三模式共用同一执行路径：
  `area_continuous` 每 tick 选区域内最近目标，`area_single` 锁定目标直到死亡/离开
  区域/`selection_epoch` 变化，`objects` 只打显式 `object_ids`。
- 攻击选择：沿用 `hunt_range` 已核验几何；`attack_mode=skill` 且 MP 不足报
  `need_escape`，有已学技能时不拿普攻打高等级怪；无几何的 dev 真机验收可用
  `range_policy=proximity` + `skill_id` 代理，生产默认必须走 `env.resolve`。
- 死区：同一地图 + 技能连续 3 次可观察的无掉血攻击记录/扩大
  `{caster_region, target_region}` 样本；换图清空；HP 不可观察只记 `hit_unknown`；
  命中样本覆盖的关系不再重复出手并报告 `need_position`。
- 终态：`cleared`/`lost`/`unsafe`/`need_escape`/`cancelled`/`failed`；缺
  directive 或射程/朝向不满足时释放 skill 并等待 Handler 组合 movement，不猜旧区域。
- 离线：`bot/test/test_combat_executor.lua` 覆盖三模式共用路径、directive 更新不
  accept、锁定/重选、死区记录/扩大/换图清空/HP 不可观察、MP 不足、朝向/射程等待、
  HP 下限与取消、Handler 与调度器接线。

### 13.9 导航优先的沿途防御

1. movement 在普通行走和长距离地面对齐时，把行走终点 `walk_to`、平台和场景写入 `agent.state.movement`。进入关键动作、重新规划或到达时不再给出行走段。combat 只接受同一 Goal、请求、地图和场景代次的短期事实，按当前前进方向和平台脚点筛选，再按已核验的攻击框与弹道检查出手条件。
2. 空路、怪物列表不完整、无可用技能或需要回头时撤下攻击，但本场导航的辅助任务继续观察。原版投射技需要站稳时，combat 只能向 movement 建议短暂松开方向；由 movement 限制时间和再次停步的距离。施法后的下一次攻击要求实际位移，不在原地等击杀。原生动作锁只获得有上限的行走宽限，真正卡住仍走原有重试和失败回执。
3. 以 movement 终态为准。到达、失败或取消都会收掉辅助任务。`agent/movement/result` 的 `elapsed_ms` 从移动接单计时，`hp_loss` 累计相邻可用角色 HP 样本的正下降，不抵扣回血，不代表精确伤害来源。攻击请求数不是命中数。比较偏好时用同角色同路线，同时核对现场怪群、到达、耗时和 HP，不从一次通行推断保证无伤。

## 术语

- **Goal**：意图数据协议，生命周期单位；由 Handler 解释。
- **Task**：执行单元；调度、挂起、资源和取消单位。
- **Handler**：目标处理器/策略；拆任务、判终态，不写动作。
- **Executor**：执行体；真正写动作的独立能力。
- **Slot**：动作资源；并发的边界，就是现有动作槽。
- **Scheduler**：调度器；任务池、槽表、等待/恢复、事件。
- **偏好（hints）**：执行体可忽略的附带建议，不是硬边界。
- **任务池**：挂起 Task 的集合；不是全局 LIFO 栈。
- **涌现**：低级能力在运行时组合出复杂行为；设计方向，不是验收目标。

## 变更记录

- 2026-12-03：初稿。基础对象、偏好、并发、分期和迁移边界与维护者讨论对齐；运行时形态待确认。
- 2026-12-03：维护者确认采用 B（多会话），补充会话划分、跨会话协议、时序、槽与抢占及代价；P1 改为调度会话 + 假 transport。
- 2026-12-03：补充 movement 详细设计（P2 草案）：执行区间、持续采样、执行位置调整、临时不可达与通行恢复。
- 2026-12-03：补充中断/击退重新定位、观测数据来源、基础 movement 不承担操作技巧；陷阱技巧列入 M5。
- 2026-12-03：明确重规划归 terrain（纯函数），movement 只发起并消费结果；记录 terrain 当前仍被旧模块共享。
- 2026-12-03：P1 内核与 P2 movement M1–M4 交付并真机验收；补充 dev 运行步骤、证据与当前限制。
- 2026-12-03：新增 combat 执行体设计草案（Task 契约、与 movement 协同、分步计划、待确认项）。
