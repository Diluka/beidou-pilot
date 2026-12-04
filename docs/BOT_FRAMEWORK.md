# 脚本框架：事件驱动与插件化设计

- 状态：设计定稿讨论版（2026-12-02）；框架层交付前，具体业务问题（含补给 #746）暂缓
- 适用：伴游机器人 Lua 运行时、主控、模块/插件、宿主 CLI 的协作边界
- 关联：[伴游机器人设计与路线](COMPANION_BOT.md)、[客户端能力边界](CLIENT_LIMITATIONS.md)；LLM 大脑、域协调器为 TBD 远期内容
- 目录说明（2026-12-04）：本文描述的旧框架实现已迁到 `bot/legacy/`：主控为 `bot/legacy/main.lua`，旧模块 `legacy.lib.x` 对应 `bot/legacy/lib/x.lua`，插件清单为 `bot/legacy/plugins.conf`。新执行框架见 [BOT_EXECUTION_MODEL.md](BOT_EXECUTION_MODEL.md)。

## 0. 一句话结论

把当前“一个大会话里硬编码调度”的机器人在框架层重写为：**插件 = 独立 tick 会话，通过跨会话事件总线协作；主控只做事件分类与仲裁，不做业务优先级硬编码**。插件只声明自己的行为、评分和所需资源，主控按“一般事件评分排序、紧急事件抢占”的机制调度；新增模块只需要在公共插件清单里注册，不改主控和其他插件。

## 1. 目标与约束

目标：

- 事件驱动解耦：模块间只通过事件通信，不互相调用、不读对方内部状态。
- 插件化：新增/移除插件只改公共配置清单；插件自带默认参数和行为规则。
- 高可用：插件崩溃自动隔离/重启，主控与其他插件继续；恢复机制可依赖。
- 竞态可解释：同一动作槽的冲突由主控仲裁；评分标准在各插件内部，主控只执行机制。
- 公共配置、运行中自适应：所有角色使用同一份代码与公共插件清单；角色差异由插件在运行中观察、推断和调整，不靠逐角色静态配置。
- 为后续能力留接口：外部 CLI 事件桥、LLM 大脑（TBD）、域协调器（TBD，多 bot 协作）。

约束：

- 保持 tick Lua 作为唯一动作提交者；Python 不逐帧控制。
- 不引入宏 DSL 或 JSON 动作预设；插件逻辑仍是 Lua。
- 迁移期不改旧行为；旧行为的 bug/限制不在框架任务内修复。
- 不把实时决策外包给宿主或外部进程。

## 2. 核心决策

### 2.1 插件运行方式：独立 tick 会话

| 方案 | 优点 | 缺点 |
| --- | --- | --- |
| 同一会话内多插件 | 实现简单、共享内存、低延迟、单点调试方便 | 一个插件 Lua 错误/死循环会打断整个主控（all-in-bang）；无法单独重启或热插拔；主控文件持续膨胀；恢复机制难做 |
| 每插件独立 tick 会话（采用） | 崩溃隔离、插件独立重启/退避、热插拔、独立调度与预算、已有 TickRuntime 多会话与 session_status/control_released 基础 | 事件总线与仲裁要跨会话；时序与竞态需要显式协议；每 tick 会话调度有开销；调试需要事件追踪 |

采用独立会话：**插件即会话**。主控本身也是一个会话（仲裁器），但主控不承担业务动作；动作提交仍走角色唯一的输入槽，由主控按仲裁结果执行（或由被授权插件在窗口内执行，见 5.4）。

### 2.2 插件边界

不引入“模块类型/分类体系”。插件只有元数据声明（`id`、事件等级、资源槽、评分函数、可中断性、是否排他、状态持久化范围）。沿用现有能力模块名作为插件 ID（如 survival、idle、hunt、follow、growth、supply 等）；边界按能力责任划分，插件内部可以再拆 lib。划分粒度只影响插件数量与事件流量，不产生新的分类层。**沿用现有名字不约束设计**：框架只依赖元数据，后续需要拆细或合并时只改插件文件与公共清单。

### 2.3 事件分级：一般 / 紧急 / 排他

- **一般事件（normal）**：如狩猎、补给、养成。插件发布意图，主控按各插件提供的评分排序，选出本 tick 的执行者；未获授权者让行。
- **紧急事件（urgent）**：如生存（死亡/低血/危险地形）。插件发布紧急意图，主控不评分，直接抢占（类似排他锁，但方向相反）：停止一般动作、通知被抢占插件停止写入并记录现场、授予紧急插件执行；完成后释放窗口。被抢占的插件不恢复旧状态，按当前世界重新决策。
- **排他（exclusive）**：表达的是**排他性**，不是事务/原子性/回滚。插件声明在一段窗口内独占角色动作或指定槽位，其他一般插件必须等待；窗口结束或被中断后释放，由其他插件重新竞争。脚本没有原子提交、没有回滚：窗口被紧急事件打断时，插件停止写入，未发出的动作丢弃，已发出且结果未知的原生动作只能观察（不重放），插件按当前世界重新决策。紧急事件可以抢占排他窗口（生存优先），不存在“等排他窗口结束才能救人”。

主控内核只实现这三类机制，不包含“补给优先于狩猎”“低血优先”等业务规则；业务评分与紧急判定全部来自插件。

### 2.4 配置：公共清单 + 运行中自适应

- `plugins.conf` 随镜像公共包发布（所有角色同一份），只声明启用插件和少量插件级参数；插件默认参数跟随插件代码。
- 不要求逐角色静态配置；角色差异由插件在运行中观察（等级、装备、地图、消耗、战斗表现等）自适应调整。
- 过渡期可保留现有角色配置文件读取，但框架不依赖它们；新增能力优先做成“插件自适应”，而不是新增角色配置项。

### 2.5 迁移原则

- 框架层先做等价骨架：现有主控逻辑先包装为一个插件，行为不变；之后再逐个拆出插件。
- 不改旧行为；旧行为是 bug 还是框架限制留到框架完成后逐个研究。
- **`legacy.controller` 只是迁移期的等价物。** 实际代码中没有名为 `legacy.controller` 的插件文件；迁移期的等价物是 `bot/legacy/main.lua` 主控会话加上主控插件主机启动 8 个业务会话的 legacy 路径（R3 起；此前由 CLI 启动）。现有模块完成插件化迁移后，主控会话只保留框架内核职责，legacy 启动路径与清单字段一并删除，不保留旧调度形态。退役判定、职责归属与分批见 §9.3。迁移期间不新增模块/功能，避免迁移目标漂移。
- 验收以框架机制（事件、插件加载、仲裁、隔离、恢复）为主，不以旧行为对错为标准；实机验证见第 9 节。

## 3. 组件与事件模型

```mermaid
flowchart TB
    subgraph EXT[外部]
        CLI[CLI 命令 / 计划 / 验收]
        LLM[LLM 大脑 TBD]
        DOMAIN[域协调器 TBD]
    end
    CLI --> Bridge[外部事件桥]
    LLM -. 远期 .-> Bridge
    DOMAIN -. 远期跨 bot 事件 .-> Bridge
    Bridge --> Bus[跨会话事件总线]

    World[世界投影会话] --> Bus
    subgraph PLUGINS[插件会话]
        P1[survival]
        P2[idle/hunt/follow]
        P3[growth]
        P4[supply]
        P5[新插件]
    end
    Bus --> P1
    Bus --> P2
    Bus --> P3
    Bus --> P4
    Bus --> P5
    P1 --> Bus
    P2 --> Bus
    P3 --> Bus
    P4 --> Bus
    P5 --> Bus

    Bus --> Arb[主控仲裁器会话]
    Arb --> Slots[动作槽提交]
    Slots --> Bus
```

事件总线跨会话可用现有能力扩展：`context.shared` 共享事实（topic/owner/TTL）、`context.tick.session_status`、会话状态与事件日志；CPU 内不跨进程，仍由同一 TickRuntime 调度。外部 CLI/LLM/域协调器通过外部事件桥进入，不直接操作插件。

事件类别：

| 类别 | 例子 | 生产者 → 消费者 |
| --- | --- | --- |
| 世界事实 | `world.tick`、`scene.changed`、`inventory.changed`、`hp.changed` | 世界投影 → 插件 |
| 一般意图 | `intent.hunt`、`intent.supply`、`intent.growth`、`intent.idle` | 插件 → 仲裁器 |
| 紧急意图 | `intent.urgent.survival` | 插件 → 仲裁器 |
| 裁决 | `decision.grant`、`decision.yield`、`decision.preempt`、`decision.resume` | 仲裁器 → 插件 |
| 结果 | `action.accepted`、`action.unknown`、`action.confirmed`、`plugin.fault` | 动作层/插件 → 总线 |
| 外部意图 | `intent.external`（`source=cli/web/chat`，latest-only、到达即强制切换） | Intake → 主控仲裁 |
| 外部 | `cli.command`、`plan.updated`、`domain.assignment`（TBD） | 外部桥 → 总线 |

每 tick 分两阶段：事实与意图收集（插件只读、只发意图）→ 仲裁与提交（主控唯一写动作）。事件带 `seq/tick/source/level`；同一 tick 意图去重；派发轮次有上限，防事件风暴。

### 3.4 统一外部意图入口（Intake，T7 已实现）

CLI、游戏内聊天指令、Web 控制台快捷指令都先落到 Bot 邮箱队列，由主控内的 Intake（`bot/legacy/lib/intake.lua`）读取并统一为同一条 latest-only 意图序列，再经仲裁器外部通道强制切换。当前载体仍是扩展后的 Bot 邮箱协议；独立 Intake 进程、`actor` 身份与跨 bot 编排留后续。

- 三源适配器只做翻译：CLI（`cli/beidou_pilot/quick_mailbox.py`，写 `source=cli`）、聊天（原生桥 `WriteBotCommand`，写 `source=host`，命令 id 前缀 `chat_`/`revive_`）、Web 控制台与 `tools/botctl`（当前共用 host 适配器，写 `source=host`）。邮箱 `source` 白名单为 `host|cli|web|chat`，`web`/`chat` 预留给后续独立适配器。
- 来源识别（三源同权，只用于审计与回执定位）：id 匹配 `^chat_`/`^revive_` → `chat`；否则 `source=cli` → `cli`、`source=web` → `web`、`source=host` → `host`。`actor` 字段只保留位置，当前邮箱协议不携带操作者；不设 owner，不做身份门槛，来源也不决定优先级。
- 命令分类与优先级边界：`kind=status`（只读）与 `kind=revive`（生命优先，含其取消/事务未知/复活等待流程）不进意图序列，保持主控旧立即路径；其余 `_ok=true` 的 `hunt/follow/travel/move/supply/stop/stay` 进入 Intake；`_ok=false` 的非法命令继续保持立即路径以返回原有拒绝回执。
- 容量 1（latest-only）：Intake 状态在 `context.state.intake`，按全局到达序号分配 `request_id=external:<seq>`，只在真正提交时发布一次 `intent.external`（value 为浅层标量 `plugin/request_id/intent/score/ttl_ms`）。新意图到达即覆盖旧意图：排队中的旧意图与已授予但未应用完的旧命令都写 `rejected=superseded` 回执并记 `intake/superseded`，不排队、不插队、不恢复。
- 外部仲裁：仲裁器每 tick 的 poll 处理 `intent.external`，同一批多条只认最后一条；无紧急事件时立即抢占当前 normal/exclusive holder 并授予 external（被抢占者不恢复旧状态）；紧急（urgent）持有期间只保留最新一条 pending，不打断紧急处理，紧急结束后执行。grant/preempt/release payload 带 `plugin=external`、`request_id`、`intent`、`level=external`、`score`、`slots`（wildcard 空串），与 `M.submit_external` 的既有直调契约一致。
- TTL 与回执：`command.ttl>0` 的排队意图超时后撤销——发布 `intent.release`、写 `rejected=expired`、记 `intake/preempt`；`ttl=0` 不过期。granted 命令回执经 `lib.receipts` outbox，由应用结果决定 `done/rejected`（`intake/apply`）；主控在应用/拒绝结果确定后调用 `intake.settle`，由 Intake 内部 `complete` 发布 `intent.release`。外部意图在紧急期间可能延迟，`tools/botctl send` 的 3 秒回执等待可能超时；超时不代表未执行，先按命令 ID 查回执与状态，不重发。
- 审计：`intake/submit`、`intake/superseded`、`intake/grant`、`intake/apply`、`intake/preempt` 写 `events.jsonl`，字段只用标量。
- 回退：`config.conf` 的 `external_intake=0`（按会话缓存一次，运行中改配置需重启 Bot）或 Runtime 未提供 `context.events` 时 Intake 禁用，主控全部命令走旧立即路径。
- 后续再研究排队、插队、恢复、来源优先级与独立 Intake 进程；运维类命令（open/close/status/script start 等）仍走 CLI 宿主控制面，不进意图序列。

## 4. 插件契约

```lua
-- 插件 = 独立 tick 会话的入口，至少实现 describe/load/tick/on_event
function describe()
  return {
    id = "hunt",
    level = "normal",          -- normal | urgent | exclusive
    slots = {"move", "skill"}, -- 需要的动作槽（词表见 5.5）
    preemptible = true,        -- 紧急事件到来时是否可让行
    events = {"world.tick", "inventory.changed"},
    -- 评分在插件内部；主控只读取并排序
    score = function(ctx, world) return {safety = 0, urgency = 3, deadline = 10} end,
  }
end

function load(ctx, config) end       -- 读取插件默认参数
function tick(ctx, world) end        -- 只发意图或事件，不直接写动作
function on_event(event) end
function on_preempt(reason) end      -- 保存状态、停止写入
function on_resume() end             -- 恢复
```

公共清单（镜像公共包 `bot/legacy/plugins.conf`，所有角色共用）：

```text
# 行式 conf；新增插件只加目录和这里的一行
plugin.<id>.enabled=1
plugin.<id>.interval_ms=1000
```

新增插件 = 放入 `bot/legacy/plugins/<id>/main.lua` + 清单加一行；主控和其他插件不改。插件故障、参数和内部状态由插件自己负责。

### 4.1 公共插件主机（T2 实现）

- 入口：`bot/legacy/plugins/<id>/main.lua` 定义 `main(context)`，通过 `legacy.lib.plugin.run(context, spec)` 接入生命周期。`spec` 可选实现 `describe/load/tick/on_event/on_preempt/on_resume`；缺省回调安全跳过，`tick` 缺省返回 `"running"`。包装器每 tick 只 poll 一次事件总线，`spec.events` 内的主题才进入 `on_event`；`plugin.preempt`/`plugin.resume` 是保留主题，分发给 `on_preempt`/`on_resume`。回调抛错不吞掉，交给 Runtime 结束插件会话。
- 清单：`bot/legacy/plugins.conf` 行式配置，`plugin.<id>.enabled=0|1`、`plugin.<id>.interval_ms=正整数`；`#` 注释；未知键、非法值或空 id 让整份清单无效。`interval_ms` 当前只解析校验，不参与调度消费，留给后续调度切片。
- 主机：`bot/legacy/lib/plugin_host.lua`；主控在世界观察后调用 `step(context)`（`main.lua` 用 pcall 包裹，内部故障只记事件）。按清单 `order`（无 order 的普通插件按 id）启动 enabled 插件，session id 为 32 位十六进制（原生取消协议要求）；每 tick 用 `context.tick.session_status` 检查。
- 生命周期与故障：会话非 running 且 `control_released=true`（或会话缺失且启动超过 1s）时计故障，发布 `plugin.fault`（插件、session、status、error），按 1s/2s/4s 退避重启；超过 3 次重启后发布 `plugin.disabled` 并停止。源文件缺失或清单非法发布 `plugin.invalid`，同样退避后禁用。输入尚未释放时先等待，不误判故障。
- 兼容：未注入 `plugin_root` 或 Runtime 未提供 `context.plugins` 时主机 no-op，旧镜像/离线测试行为不变。CLI 注入 `plugin_root=/opt/beidou-pilot/bot`（Wine Z: 根读取源）；`plugin_package_root=Z:\opt\beidou-pilot\bot` 传给 Runtime（桥会先把 CLI 容器包根转成原生路径，`StartPackage` 需要原生根）。
- 边界：T2 不做权限隔离；约定插件会话不得递归启动/停止其他插件（主控专用，T3/T4 收紧）。主控只负责启动与监督，不替插件执行动作。

## 5. 仲裁与竞态

### 5.1 一般冲突：评分排序

```mermaid
sequenceDiagram
    participant H as hunt
    participant S as supply
    participant B as 事件总线
    participant A as 主控仲裁
    participant W as 动作槽

    W->>B: world.tick
    B->>H: tick
    H->>A: intent.hunt（评分、keep_target）
    B->>S: tick
    S->>A: intent.supply（评分、preemptible=true）
    A->>A: 按两方评分 + 全局老化规则排序
    A->>H: decision.yield
    H->>H: 保存目标状态
    A->>W: 提交补给需要的动作
    A->>S: decision.grant
    S->>B: result.supply_done
    A->>H: decision.resume
```

- 评分来自插件（安全影响、紧急度、截止期、被抢占代价、资源占用）；主控只排序，不写模块知识。
- 同一动作槽同时只允许一个插件占用；未授权插件只能发布意图，不能提交动作。
- 让行插件自行保存/恢复状态；主控只发通知。

### 5.2 紧急冲突：抢占分两类

生存类事件（死亡、低血、危险地形）由对应插件发布 `intent.urgent.*`：

1. 主控记录当前执行者与动作槽状态；紧急槽与一般持有者冲突时先让其让行，槽不相交时两者共存。
2. 通知冲突的当前插件 `decision.preempt`，要求保存状态并释放动作。
3. 授予紧急插件执行窗口；与之动作槽冲突的一般意图排队，其余继续仲裁。
4. 紧急插件完成/失败/超时后，主控释放紧急窗口，等待中的意图重新参与全量仲裁。

防护：紧急事件不能嵌套抢占（同一锁重入需显式声明）；紧急插件超时自动释放并发布 `plugin.fault`。排他窗口可以被紧急事件抢占；被中断的插件不恢复旧状态，只按现场重新决策，已发出且结果未知的原生动作不重放。

### 5.3 饥饿、死锁、未知

- 让行超时提升插件评分（aging）；长期被压制发布告警事件。
- 插件在窗口内没有提交动作、或长时间不返回，视为故障：释放槽，按故障策略重启/禁用。
- 动作结果 unknown 时不重放；插件自行降级，主控发布结果事件，不阻塞其他插件。

### 5.4 动作提交归属

主控是唯一动作提交者：插件发意图，主控提交动作。这样输入槽所有权、取消/放键和排他窗口的交接集中在主控，避免插件跨会话争抢。紧急插件的执行也通过主控提交（主控授予窗口后代理提交），保持单一写者。

**T4.2c 切片 1（item 槽动作代理，已实现）**：survival 的用药/释放不再由生存会话直接提交，而是经动作代理事件由主控校验租约后在自己的会话执行。切片 1 只覆盖 `item` 槽；`equip`/`auto_ap`/`skill_up` 由切片 2 迁移，逐帧行为槽（`move`/`skill`/`pickup`）按 §9.3.4 的范围修订建议保留在会话内提交。

**T4.2c 切片 2（成长事务槽动作代理，已实现）**：equipment/ap/sp 的最终事务（`equip`/`auto_ap`/`skill_up`）不再由养成会话直接提交，`legacy.lib.growth_action.submit` 在 `growth_arbiter` 已授予租约且 `action_proxy` 启用时发布 `action.request`，由主控校验对应槽租约后在自己的会话执行并回 `action.result`。事务确认仍以世界观察（装备指纹、属性/AP、技能等级）为准，不依赖回执；仲裁已启用但没有可用租约时不绕过仲裁提交，保持等待并撤掉本 tick 的 receipt；只有请求发布失败才回退本地直提并限频记 `growth/action_proxy_degrade`（transitional），`action_proxy=0` 时整体回退本地直提。

- `action.request`（插件 → 主控）：value=`{plugin, request_id, lease, slot, op, item?, reason?}`。`request_id`/`lease` 为字符串；`slot="item"`；`op` ∈ `use_item|release_item`；`use_item` 带 int32 `item`，`release_item` 不带 item。`request_id` 形如 `action:<plugin>:<tick>:<seq>`，合法字符集 `^[%w_.:%-]+$`、不超过 128 字节。插件侧助手 `legacy.lib.action_client.request(context, plugin_id, slot, op, fields)` 负责生成 request_id 并发布，成功返回 request_id。事件值仍是浅层标量。
- `action.result`（主控 → 插件）：value=`{plugin, request_id, slot, op, accepted, reason?}`，`accepted` 布尔。只用于审计与失败日志，不授予动作权限、不驱动状态机；插件侧由 `legacy.lib.plugin.run` 交给 `spec.on_action_result(context, value)`。
- 主控前置校验：plugin/request_id 合法、slot/op 在允许集合、`use_item` 的 item 为 int32、lease 合法；除 `release_item`（安全放槽，不要求租约）外必须通过 `legacy.lib.arbiter.lease_valid(context, plugin, request_id, slot)`：当前 holder 或 urgent 的 plugin 匹配、`request_id == lease`、槽集含 slot 或 wildcard，且窗口未过期。校验失败发布 `action.result` accepted=false（reason 为 `invalid_request|unknown_op|lease_invalid`），不执行动作；原生调用拒绝时 accepted=false 并带原因。
- 主控执行：执行器在 poll 时只排队，主控在 tick 收尾（所有 `player.stop("owned")` 清理之后）统一执行队列，随后发布 `action.result` 并写 io 审计事件 `action/execute`（plugin/request_id/lease/slot/op/item/accepted/reason），不重复发到总线。延后执行是为了避免主控自己的停止逻辑清掉本会话刚写入的动作草稿；动作仍由主控在同一回调内提交。
- 分发拓扑：主控每 tick 仍只有一个事件总线 poll 入口（仲裁器）；`arbiter.set_consumer` 注册的 consumer 链先交 `legacy.lib.action_executor.consumer`，再交 T7 的 `intake.consumer`。插件侧结果事件随 `legacy.lib.plugin.run` 的单次 poll 一起消费。
- 回退与降级（transitional）：角色配置 `action_proxy=0` 回退 T4.2b 的本地直提路径；grant 5 秒不可用、授权 6 秒超时、请求发布失败或 `action.result` 2 秒未回（主控缺席/执行器未接线）时切回本地直接提交，并记 `survival/action_proxy_degrade`（限频）。代理正常时不本地提交；降级/让行前尽力用免租约的 `release_item` 撤回主控会话里的物品意图。
- 代理模式的租约活性：survival 在授权期间用同一 `request_id` 重发 `intent.urgent` 续租（主控刷新 urgent TTL、不重复 grant），避免 5 秒 TTL 释放造成 `lease_invalid` 抖动；代理模式无法从裁决事件观察续期，因此以自身续租发布更新授权活性时间，主控真实缺席由 `action.result` 看门狗兜底。本地直提回退路径不续租，保持 T4.2b 语义。
- 当前边界：代理写入落在主控会话，主控 main 原有的动态输入收尾（`p.use_item(nil)`）仍是同一会话内的非代理写入，survival 每 0.2s 重发会恢复；它与其余自提交槽位一样是后续切片收敛的对象。
- 后续切片范围：T4.3 退役规划（§9.3.4）重新评估了其余槽位的代理代价，建议只把不可逆事务槽（`equip`、`auto_ap`、`skill_up`）迁到主控代理，逐帧行为槽（`move`/`skill`/`pickup`）保留在唯一租约持有者的会话内提交。该修订中逐帧行为槽的部分仍需维护者确认；`item`、`equip`、`auto_ap`、`skill_up` 四个事务槽已由 T4.2c 切片 1、2 交付。

### 5.5 仲裁器实现契约（T3，T4.2b 起含动作槽与租约）

当前实现位于 `bot/legacy/lib/arbiter.lua`，主控在 `legacy.lib.plugin_host.step` 之后调用 `arbiter.step(context)`。主控每 tick 只有一个事件总线 poll 入口（仲裁器），`plugin.*` 等事件交给注册消费者或审计，其他主控模块不得再 poll。

- 动作槽（slots）：插件声明完成动作所需的槽，主控据此判断两个持有窗口能否共存。当前词表：`item`（消耗品/卷轴）、`move`（移动/跳跃）、`skill`（技能/普攻）、`pickup`（拾取）、`equip`（换装事务）、`auto_ap`（AP 加点）、`skill_up`（SP 加点）；后续按动作类别扩展。槽名只做冲突分组，不含动作参数，主控也不据此提交动作。
- 槽冲突：`slots` 为空或省略是 wildcard，与任何槽集冲突（保持旧单持有者语义）；否则两个槽集求交集，非空即冲突。
- 意图事件（插件 → 主控）：`intent.normal`/`intent.urgent`，value=`{plugin, request_id, level, intent, score, exclusive, preemptible, slots, ttl_ms}`；事件值只支持布尔/有限数字/字符串的浅层对象，`slots` 在线格式中是逗号分隔的槽名字符串（空则省略），仲裁器解码成槽表，非法槽名整条忽略；`intent.release` 的 value=`{request_id}` 释放自己持有的窗口。非法意图忽略并计数，相同 `request_id` 去重。插件包装器默认每 1s 重发意图（`spec.intent_interval_ms` 可覆盖，0 为每 tick），事件总线容量按未过期事件计数，逐 tick 发布会挤占批量与容量。
- 外部意图事件（T7，Intake → 主控）：`intent.external`，value=`{plugin="external", request_id, intent, score, ttl_ms}`；`ttl_ms=0` 表示沿用外部窗口默认 TTL，事件自身 TTL 用 2000ms。Intake 只在提交时发布一次，不逐 tick 重发；仲裁器同一 tick poll 批量多条时只认最后一条（latest-only），无 urgent 时抢占 normal/exclusive holder 并授予 external，urgent 持有期间只保留最新 pending 并在紧急结束后执行。与 `M.submit_external` 共用请求校验与排队/执行逻辑，直调行为不变。
- 裁决事件（主控 → 插件）：`decision.grant`/`decision.yield`/`decision.preempt`/`decision.release`，payload=`{plugin, request_id, intent, level, reason, score, slots}`；`level` 为 `normal|urgent|external`；`slots` 是逗号分隔字符串，wildcard 显式为空字符串 `""`（供审计与调试，不驱动插件动作）。
- 持有窗口：`state.holder` 是唯一的 normal/exclusive 持有者，`state.urgent` 是唯一的紧急持有者；两者可同时存在，当且仅当槽集不相交。
- 一般冲突：按评分降序、`request_id` 升序稳定排序；等待中的意图按老化加分（每 tick `AGING_WEIGHT=0.25`）。新意图有效分超过持有者 `PREEMPT_MARGIN=0.1` 才让位：先 `decision.yield` 旧持有者，再 `decision.grant` 新持有者。
- 紧急：urgent 意图到达时，已有 urgent 则忽略；否则与当前 holder 槽冲突时先 `decision.preempt` 抢占 holder 再授予 urgent，槽不相交时保留 holder 并同时授予 urgent。urgent 持有期间不整体冻结一般仲裁：与之槽冲突的候选保持等待（不授予、不丢弃），不相交的候选可正常授予或抢占，且抢占后授予的新 holder 也只会与 urgent 不相交；urgent 释放或到期后恢复全量一般仲裁。urgent 不能被 urgent 抢占。
- 租约续期：意图的 `request_id` 是持有窗口的租约标识。收到 `request_id` 与当前 holder（或 urgent）相同的意图时，按该意图的 `ttl_ms` 刷新对应 `expires_at`，不发布重复 grant（计入 `arbiter.stats.renewed`）。行为插件用固定 `request_id` + 1s 重发即可在长动作期间持续续租；停止续期后窗口按 TTL 释放。注意意图事件 TTL（事件总线清理，插件发布时 2000ms）与持有窗口 TTL（意图 `ttl_ms`，默认 5000ms）是两回事。
- 排他：`exclusive=true` 的窗口拒绝一般意图抢占；urgent 仍可抢占；窗口 TTL 到期 `decision.release`，被抢占后不恢复旧窗口。
- 外部强制切换：`M.submit_external(context, request)` 采用 latest-only 语义，立即抢占 normal/exclusive；urgent 持有期间只保留最新一条，urgent 结束后执行。外部意图是 wildcard，与 urgent 冲突、不参与槽共存。被抢占者不恢复旧状态。T7 起 Intake 通过 `intent.external` 主题复用同一通道（见上一条），直调接口保留。
- 常量：意图 TTL 5000ms、排他窗口 10000ms、外部窗口 5000ms、裁决事件 TTL 2000ms，均可用 `ttl_ms`（100–60000）覆盖；每 tick 最多 8 个裁决，urgent/external 与释放可越过上限并计 `over_budget`。
- 失败语义：内部不抛异常，`M.step` 自身用 pcall 包装；主控接入失败只写 `arbiter/error` 事件。裁决事件用于审计与插件响应，不表示游戏动作已执行。
- 动作代理租约查询（T4.2c）：`M.lease_valid(context, plugin, request_id, slot)` 只读返回当前 holder/urgent 是否仍把 plugin+request_id+slot 授权给调用方（空槽集是 wildcard）；过期但尚未被本轮仲裁清理的窗口立即失效。只读查询，不修改裁决状态。
- **影子通道（T4.2a）已退役**：影子对照在 T4.2b 切换前用于收集生产调度与实际状态的差异证据；survival/behavior/growth 切换完成后，于 T4.2c 切片 2 后删除 `intent.shadow` 主题、`state.arbiter.shadow` 独立通道与 `lib.shadow_arbiter.lua`，仲裁器只保留生产通道。遗留的 `decision.shadow.*` 事件不再产生。

动作边界：任一时刻至多一个 normal/exclusive 持有者与一个 urgent 持有者，二者槽集不相交；决策事件只发给插件。T4.2c 切片 1/2 起 `item`/`equip`/`auto_ap`/`skill_up` 槽动作由主控动作代理（§5.4）执行，逐帧行为槽由唯一租约持有者在自己的会话提交；范围修订与依据见 §9.3.4。

## 6. 配置与自适应

- 插件启用和静态默认参数：公共 `plugins.conf`。
- 角色差异：插件在运行中观察世界（等级、装备、地图、消耗、战斗结果），自动调整策略参数；不新增逐角色静态配置。
- 现有角色 `config.conf` 中的参数逐项迁移为插件默认 + 自适应推断；过渡期兼容读取，框架不依赖。
- 调试：每个插件有独立会话 ID、事件日志和状态投影；主控输出当前意图/评分/裁决理由，方便定位。

## 7. 故障隔离与可调试性

- 插件会话崩溃：TickRuntime 结束该会话，主控收到会话终态，按策略重启（指数退避、上限）或禁用；其他插件继续。
- 主控崩溃：动作提交链路由 TickRuntime 释放输入；其他插件继续观察，主控恢复后重新仲裁。
- 退出/关客户端：所有会话统一释放，不存在插件各自为政。
- 事件追踪：`events.jsonl` 记录意图、裁决、抢占、故障；提供只读追踪工具，可按 tick/插件过滤。
- 实机验证优先验证“机制”：插件崩溃后恢复、紧急抢占生效、一般冲突按评分切换、主控不因单插件故障停止；不以旧脚本行为数值为验收标准。

## 8. 域协调器（TBD，接口预留已交付 2026-12-03）

后续阶段引入“域协调器”：一组 bot 协同工作（例如两个 bot 分别刷上下层、内容区不互相抢怪）。本框架只预留适配点，不实现协调策略：

- **跨 bot 事件通道**：`legacy.lib.domain_channel` 用固定槽位文件与外部桥交换事件。外部桥把其它 bot/域的事件写入 `<bot_root>/domain/inbox/slot1..8.assignment`（行式 `key=value`，原子写入后由主控认领）；出站事件由 `domain_channel.publish(context, envelope)` 写 `<bot_root>/domain/outbox/slot1..8.event` 并发布本地 `domain.event`。槽位数量与单文件 16 KiB 上限固定，避免依赖目录枚举。
- **入站 `domain.assignment` 契约（只读输入）**：必填 `domain_id`、`origin_bot_id`、`assignment_id`、`kind`、`issued_at_ms`；可选 `target`、`ttl_ms`。标识限 `[A-Za-z0-9_.:-]` 且不超过 128 字节，`kind` 不超过 64 字节，`ttl_ms` 不超过 600000；未知/重复字段、非法字符与非整数数值整条拒绝并写 `domain/assignment_rejected`。合法输入发布为总线事件 `domain.assignment`（附带 `local_bot_id`），并写 `domain/assignment` 审计；事件发布失败时保留 processing 文件、下一 tick 重试（至少一次投递）。
- **出站 `domain.event` 契约**：`domain_channel.publish` 校验 `domain_id`/`bot_id`/`event` 与可选不透明 `ref`/`payload`（≤512 字节）后发布 `domain.event` 并写 `domain/event` 审计；出站槽位满只写 `domain/channel_error`，不中断调用方。出站事件如何映射成另一个 bot 的 assignment 由后续协调器/外部桥决定。
- **主控处理**：主控在本地仲裁 `arbiter.step` 之前 poll 域通道，域级输入只作为一般事件进入总线，不直接占用动作槽，不改变本地评分/紧急机制；通道默认关闭（`config.conf` 的 `domain_channel=1` 才启用），没有协调器时零影响。
- **未实现（后续单独立项）**：协调服务、协议、租约、冲突解决、多 bot 部署编排、出站到入站的映射策略与优先级语义。
- **真机验收（2026-12-03，镜像 ca984a27）**：开发服临时启用 `domain_channel=1` 后，宿主写入的合法 `domain.assignment` 槽位被主控认领并产生 `domain/assignment` 审计（含 bot/域标识与 `local_bot_id`），非法 envelope 产生 `domain/assignment_rejected` 且不发布事件；期间本地 mode/仲裁无变化，无 `arbiter/error`。恢复默认配置并重启 Bot 后，同样槽位保持未消费、无 `domain/*` 审计，确认无协调器时零影响。首轮验收发现 Windows/Wine 下未关闭读取句柄会令槽位 rename 返回 EACCES，修复为存在性检查读后立即关闭。

## 9. 迁移与验收策略

1. 框架骨架：事件总线 + 插件加载器 + 主控仲裁器，现有主控包装为 `legacy.controller` 过渡插件，行为等价。
2. 等价回归：现有离线测试跑通；框架机制测试（事件顺序、一般/紧急仲裁、故障隔离）。
3. 逐插件迁移：survival（紧急）、idle/hunt/follow（一般）、growth、supply；每迁移一个插件补对应的契约测试。
4. 公共配置与自适应基础：插件默认参数、运行时观察调整、减少角色配置依赖。
5. 域协调器接口预留。
6. 实机验证：按机制场景在开发服有界验证（崩溃恢复、抢占、冲突切换），不陷入“旧行为必须一致”的自证循环；旧功能问题留到后续阶段逐个研究。

### 9.1 T4 迁移阶段

T4 分三段推进，迁移期间不新增模块/功能：

- **T4.1 清单驱动现有会话启动。** 公共 `bot/legacy/plugins.conf` 登记现有 8 个会话条目（survival、idle/navigate/follow/hunt、equipment/ap/sp），启动从 CLI 硬编码元组改为读镜像清单；T4.1 时由 CLI `start_default_bot` 按 `order` 启动，R3 起改由主控插件主机启动并发布 `bot.sessions` 事实。默认清单的会话集合与启动顺序与迁移前一致。清单字段：`plugin.<id>.enabled`（0/1）、`role`（survival/behavior/growth）、`kind`（behavior/growth 必填）、`entry`（镜像包内相对路径）、`order`（正整数）、`interval_ms`（普通插件保留；当前只解析校验，不参与调度消费）；声明 `role` 的条目是插件主机启动的会话，其余是普通插件。legacy 启动路径与清单字段已随 R3/R5 删除，清单只声明插件主机启动的会话与插件。R5-1 起 CLI 不再解析清单、不再内置默认列表：业务会话由主控插件主机按清单启动，CLI 只从 Runtime 会话状态按模块标记发现并回填；清单缺失/非法由插件主机的 `plugin.invalid`/`plugin.disabled` 事件体现，`bot_plugin_manifest_invalid` 错误码退役。
- **T4.2 业务插件化与动作单写者。** 逐个把 legacy 会话迁为普通插件（主控启动/仲裁），收敛跨会话动作单一提交；动作单写者从 T3 决策层边界推进到实际提交路径。迁移期间不新增模块/功能。
- **T4.3 legacy.controller 退役。** 现有模块全部迁移后，主控会话不再承载业务调度，CLI 不再启动与记录业务会话，清单中的 legacy 字段已随 R5 删除。迁移期没有独立的 `legacy.controller` 插件文件，退役对象是 `bot/legacy/main.lua` 内的业务代码加 CLI legacy 启动路径；判定标准、职责归属与分批见 §9.3。

### 9.2 T4.2 子阶段

- **T4.2a 影子对照（已退役）。** 主控曾在 `publish` 旁路调用 `bot/lib/shadow_arbiter.lua`，按实际状态发布 `intent.shadow`，由仲裁器独立影子通道产出 `decision.shadow.*` 交给影子 consumer，只写 `arbiter/shadow` 对照事件与差异标记；用途是在切换前用真实信号收集影子与实际调度的差异证据。survival/behavior/growth 切换完成后随 T4.2c 切片 2 删除，生产链路不再有影子调用、主题与状态。
- **T4.2b 按模块切换。** 按差异证据逐个把 legacy 会话切为真插件（生存→紧急意图、行为→一般意图、养成/补给→窗口申请），每切一个模块补契约测试并保留回退开关；切换期间旧调度与插件调度不得同时提交动作。
- **T4.2c 动作单写者收敛。** 把跨会话动作提交收口到主控/授权窗口，插件只发意图并接收决策；完成 T4.3 前置条件。按槽位分切片推进：切片 1（`item` 槽，survival 用药/释放）与切片 2（`equip`/`auto_ap`/`skill_up`，三个养成 worker 的最终事务）已实现，协议与边界见 §5.4；逐帧行为槽（`move`/`skill`/`pickup`）的归属按 §9.3.4 待维护者确认，不在已实现切片内。

T4.1 时 legacy 条目由 CLI 启动，主控插件主机跳过；R3 起 legacy 条目与非 legacy 插件一样由主控插件主机启动与监督，主机为清单会话分配 32 位十六进制 id 并发布 `bot.sessions` 事实，主控读该事实，CLI 按模块标记从 Runtime 会话状态发现会话。

当前进度（2026-12-03）：T4.1 清单驱动启动已落地；T4.2a 影子对照已完成切换前证据收集，并在 T4.2c 切片 2 后退役；T4.2b 已完成 survival 模块切换（紧急意图 + `survival_arbiter` 回退开关，开发服真实客户端验证了授权/释放循环）与 idle/navigate/follow/hunt 行为会话切换（一般意图 + 动作槽裁决 + 同 `request_id` 租约续期 + 5 秒授权等待自恢复 + `behavior_arbiter` 回退开关；离线契约测试覆盖请求/授权/续租/抢占/撤销/回退，开发服真实客户端验证行为租约持续续租、生存 `item` 紧急用药与行为移动租约共存不抢占、停止后租约释放），以及 growth（equipment/ap/sp）成长事务切换（admission 窗口之后再申请 normal 排他动作槽租约，`equip/move`、`auto_ap`、`skill_up`；等待授权期间不提交事务且报告 `claiming/arbiter_pending + blocking` 以保留控制器 claim，窗口撤销/结束释放租约，5 秒授权等待自恢复与 `growth_arbiter` 回退开关；离线契约测试覆盖未授权不提交、grant 后提交、续租、紧急 item 槽共存、撤销释放、授权等待恢复与回退，开发服真实客户端验证了行为租约在成长窗口打开时释放、`growth:ap` 排他窗口执行 auto_ap 后释放、行为恢复新租约且无 recover/degrade/错误），supply 待切；T4.2c 动作单写者已交付切片 1（`item` 槽动作经主控代理：survival 授权期间只发布 `action.request`，主控用 `legacy.lib.arbiter.lease_valid` 校验 holder/urgent 租约后在自己的会话执行 `player.use_item` 并回 `action.result`；`action_proxy=0` 回退本地直提，主控缺席/请求发布失败时降级为本地直提并记 `survival/action_proxy_degrade`；离线契约测试 `bot/legacy/test/test_action_proxy.lua` 覆盖完整链路、租约失效/过期、release 免租约、非法请求、回退与降级、持续需求下的租约续期与结果看门狗；开发服真实客户端验证了 survival 的 `action/execute` 全部 accepted、lease 与 grant 匹配、行为猎怪租约持续不受影响、无 `survival/action_rejected`/`action_proxy_degrade`），其余槽位仍有各会话自行提交，T4.3 退役未开始。真实客户端验收发现事件值只支持浅层标量，`slots` 表会让意图发布失败；现以逗号分隔字符串作为线格式（见 §5.5）。T7 统一外部意图入口已落地（`bot/legacy/lib/intake.lua`）：CLI/Web(host 邮箱)/游戏内聊天指令按 `source` 与 id 前缀识别后进入同一条容量 1 的 latest-only 序列，新意图发布 `intent.external`，经仲裁器外部通道强制切换（被抢占者不恢复），紧急事件持有期间只保留最新一条、结束后执行；granted 命令沿用主控 `pending_receipts` 按应用结果 done/rejected，superseded/expired 由 Intake 直接写 rejected 并记 `intake/*` 审计；`external_intake=0` 或无 `context.events` 时回退旧立即路径；离线契约测试 `bot/legacy/test/test_intake.lua` 覆盖完整链路、latest-only、urgent 不打断、强制切换、来源识别、TTL 过期、回退与 main 接线；开发服真实客户端验证了 `status` 立即回执、`stay` 经 Intake 提交/授予/应用、同批双命令旧命令 `rejected=superseded` 且最新命令生效、外部 `stop` 抢占 behavior:hunt holder 后行为恢复、生存 urgent 不受外部影响。T4.3 退役规划已写入 §9.3（2026-12-02）：事实基线、退役判定标准、职责与目标归属、动作单写者范围修订建议和 R0–R5 分批。R0 的成长事务槽部分已交付：动作代理扩展到 `equip`/`auto_ap`/`skill_up`，`legacy.lib.growth_action` 在 `growth_arbiter` 租约与 `action_proxy` 启用时把养成最终事务交给主控执行，租约缺失不绕过仲裁、请求发布失败才回退本地直提并限频记 `growth/action_proxy_degrade`；离线契约测试覆盖事务槽执行与校验、AP worker 代理提交、等待观察、发布失败回退与 receipt 清理。R0 的影子通道退役已完成（`intent.shadow`/`state.arbiter.shadow`/`lib.shadow_arbiter.lua` 与对应测试删除，生产 consumer 链只保留动作执行器与 Intake）；R1 详细设计与子切片见 §9.4，其中 R1a 主控动作状态事实、R1c idle 自主激活、R1d hunt 自主激活与 R1e-1 follow 自主激活已交付（`legacy.lib.controller_state` + `bot.controller_state` 共享事实与审计，R1e-1 追加派生 mode 的 `target` 投影；idle/hunt/follow 按 `mode/busy` 事实自主申请租约，主控删除三者 goal 委派并新增只读 `arbiter.holder` 让出确认；follow 从 `target` 取跟随对象、目标变化时先撤销再重新激活，selector 目标仍由主控直接导航；R1e-1 已在开发服真实客户端验证自主授权/目标切换/stay 恢复/会话缺席回退；R1e-2 已在开发服真机验证地图绑定回图/quick move 自主授权与结果消费、会话缺席回退与跳图事实中断恢复；R1f-1 已交付命令事件化、goal 门禁/委派清理与 `stop/stay` 回执确认点迁移，并在开发服真机验证命令事件恰好一次与 quick idle 回执；R2 前置切片已交付 `bot.controller_context` 与成长 admission 迁移，并在开发服真机验证 AP 窗口与空闲行为等价；T6 域协调器接口预留已交付（`legacy.lib.domain_channel` + §8 契约，不实现协调策略），并已在开发服真机验证入站/拒绝/默认关闭行为；R3 启动所有权已交付并在开发服真机验证（插件主机启动/监督清单 legacy 会话、`bot.sessions` 事实发现、CLI 只启动主控、预期 handoff 退出不重启、取消后故障重启与 `botctl stop` 全停）；R1f-2a 已交付并在开发服真机验证（行为激活迁移到 `bot.command_state` 持久命令事实，行为插件不再读取 `controller_state.mode`；hunt/stay/stop 的命令事实、mode 投影与行为租约一致，无错误事件）；R1f-2b-1 已交付并在开发服真机验证（`bot.mode` 改为由 `bot.phase` 与命令行为事实派生的投影，行为命令不再写 mode 状态机；hunt/stay/stop/move 投影与行为租约一致）；R2 首切片已交付并在开发服真机验证（成长 admission 选择迁移到插件会话，主控只观察 lane/blocked 事实；托管 resident 调度删除）；R1f-2b-2b-1 已交付（controller_state/controller_context 事实删除 mode 字段并发布 kind/phase，成长 admission 改读 kind/phase；镜像 bb6172c6）并在开发服真机验证（无 mode 字段、成长 AP 窗口、move 期间 phase=travel、命令切换正常）（hunt/stay/stop/move 的派生 mode 与行为租约一致、state.json/controller 投影正常、无错误事件；删除 state/主控 mode 字段与 state.project_mode，mode 由 current_mode() 派生；combat/follow 模块改读 behavior_kind）；R2 命令准入/结算边界收口已交付并在开发服真机验证（Intake `admit/settle/finish_delayed` 统一身份校验、立即/延迟回执与外部窗口 complete，main 不再直写回执；镜像 d3257cfe：quick idle 延迟回执 done、授予的 CLI stop 同 tick 收口且恰好一条 `intake/apply applied`/`command/stop`、无 `idle_release_pending`；双命令 superseded/done、move 正常；同时修复 CLI 把 growth_admission 调度会话误判为第二个 Bot 的 sidecar 识别）；R2 回执边界收口已交付并在开发服真机验证（命令回执由 Intake 统一写 receipts outbox，main 不再直写；status/hunt/stay/stop 回执 done、双命令 superseded/done 正确落盘；新增 `lib.receipts` outbox，主控应用结果与 Intake 拒绝统一经它写入、io.publish 统一落盘，调用方不再直接改 `state.pending_receipts`；status/hunt/stay 回执 done，双命令 superseded/done 回执正确落盘）；R1f-2b-2a 已交付并在开发服真机验证（删除 `bot.primary_executor` 委派 fact，协调者直接消费 `bot.controller_context`；托管运行时删除 idle/hunt/follow 主控直接回退，会话故障由插件主机重启））；R2 命令事实模块抽取已交付并在开发服真机验证（`legacy.lib.command_facts` 收口应用成功命令的 `command.<kind>` 事件发布与 `command/event` 审计、`bot.command_state` 逐 tick 投影与 `command/state` 签名审计、行为命令→行为事实映射；main 只保留模块调用，事件发布保持先于 Intake 结算；离线契约测试覆盖逐 kind 恰好一条事件与浅层标量、状态字段与签名去重、行为映射逐 kind；镜像 8b402174：status/hunt/stay/stop 每种命令恰好一条事件与审计、行为租约正常、quick idle 延迟回执 done、move 正常）；R4 前置补给判定与状态构造外移已交付并随同一镜像真机验证（`legacy.lib.supply_controller` 承接 check_supply/retreat_observed/retreat_record/command_gate/supply_busy/map_binding_guard/retreat_failure_record，动作/事件/模式转换/交接仍由主控派发；不涉及 #746 重设计）；T5 公共配置基础已交付并真机验证（T5-A：`bot/defaults.lua` 补齐 9 个隐藏键并把 README/PHASE1 默认值表与代码集合锁定为同一契约，`owner_name/owner_character_id/memory_enabled` 等此前被 state 静默丢弃的键恢复文档声明的配置路径；T5-B：新增 `lib/config` 统一 state/world/quest_hunt 与 7 个 raw 开关的 config.conf 解析，保持各调用点缓存时机与缺省语义，既有回退用例与新增缓存契约测试覆盖；dev 启动/命令/quick idle/stop 正常，无错误）；R4 机械切片 B/C 已交付并随镜像 cb2789f5 验收（`legacy.lib.supply_retreat` 承接撤退执行状态机的纯决策分类 manual_scene_changed/can_observe/scroll_outcome/travel_outcome/failure_branch/shelter_status，`legacy.lib.workflow_window` 承接 parked/select/workflow_facts/claim；动作、事件、交接协议与字段集合不变，全部事件/状态赋值仍由主控派发）；R5-1 已交付并真机验证（CLI 删除 legacy 清单解析与 `bot_plugin_manifest_invalid` 错误面，业务会话发现改为只读 Runtime 状态与模块标记；dev 上 `open` 返回主控+survival+4 behavior+3 growth、`botctl stop` 全停，`tools/bot_supply.py status` 的宿主侧超时为既有问题、主检出基线同样复现）；R4 机械切片 A 已交付（`legacy.lib.supply_plan.read` 统一 main 四处 plan.conf 解析，缺文件/非法值/last-wins/safe_map 计数/默认路线/原文一致语义保持不变；真机用同图合法配置验证解析路径生效、恢复干净配置后无残留 supply 误触发，既有 supply_stop/guard/scroll/map_binding 测试原样通过）；mode 残留夹具与过时描述已清理（行为激活/审计改由 command_state 描述）；R5-2 托管化主控收尾已交付并在开发服真机验证（2026-12-03，镜像 06e9db20：新清单启动 9 个托管会话，取消 idle 会话后插件主机重启新 idle、主控不接替行为执行，命令/quick idle/stop 正常，无错误；离线测试全绿）：删除 `hosted_runtime` 判定与 `can_delegate` 门控、非托管 resident 调度与 `lib/resident.lua`、idle/hunt/follow 行为直连回退与 `preserve_resident_action/movement`，以及 `context.behavior_sessions/growth_sessions/survival_session_id` 旧注入回退；会话身份只来自 `bot.sessions` 事实，会话缺席窗口只做安全停手/放键，旧 Runtime 无插件 API 时记录一次 `plugin_host/unavailable` 并保持停手；测试迁移到共享 hosted 假上下文与相位驱动夹具。插件清单 legacy 字段清理已交付（`bot/legacy/plugins.conf` 去 `legacy` 字段，清单按 role/kind 区分会话与普通插件；启动顺序、`bot.sessions` 键、故障重启与预期退出语义不变）；动作单写者范围待维护者确认。框架层收口（2026-12-03）：维护者确认动作单写者修订范围（主控只代理不可逆事务，逐帧行为槽由唯一租约持有者在会话内提交），并确认框架按当前边界收口；R4 补给业务主体与 scoped handoff 真机、T5-C 自适应行为作为模块专项随 #746 后置。

### 9.3 T4.3 退役规划（2026-12-02）

本节把 T4.3 从一句目标拆成可核对的事实基线、职责归属和分批实施顺序。内容属于计划，不代表已实现；只覆盖迁移与等价回归，不改业务规则（补给重设计仍归 #746），不引入新模块、LLM 或域协调器。

#### 9.3.1 事实基线

- 代码中没有独立的 `legacy.controller` 插件文件。迁移期的等价物曾是两部分：`bot/legacy/main.lua` 主控会话（承载业务调度与动态执行）与 8 个业务会话的启动路径。R3 起后者由主控插件主机启动与监督，CLI 只启动主控会话并从 Runtime 会话状态发现清单会话（不再写 journal、不再注入业务会话 ID）；R5-2 起 `bot/legacy/main.lua` 也不再承载业务调度或动态执行，只保留框架内核。
- 8 个业务会话（survival、idle/navigate/follow/hunt、equipment/ap/sp）由插件主机按清单顺序启动，会话 id 为 32 位十六进制（原生取消协议要求），并发布 `bot.sessions` 共享事实；普通插件（默认启用的 `growth_admission` 与默认关闭的 `example`）按 T2 语义由同一主机启动。
- 原生桥固定启动 3 个受管观察者（`primary_coordinator.lua`、`map_heat_observer.lua`、`supply_observer.lua`，见 `beidou-ijl15/ezorsia/AgentBridge.cpp`）。它们没有 `game.player`、不能提交动作，不在插件清单内，也不是 T4.3 的退役对象；其中 `primary_coordinator` 承担主目标代际与交接生命周期，是后续收口业务调度的落点之一。

#### 9.3.2 退役判定标准

T4.3 完成需同时满足：

1. `bot/legacy/main.lua` 只保留框架内核职责：事件总线唯一 poll 入口与 consumer 链、插件主机、仲裁器接线、Intake 提交与回执、动作代理执行、世界观察/发布投影、指标与持久化等不参与调度决策的设施；不再包含模式状态机、命令语义应用、养成窗口选择、行为执行回退。补给低水位/撤退/交接的业务主体属于 R4 模块专项（维护者 2026-12-03 裁决后置到 #746 设计后迁移），不阻塞框架层收口。
2. 8 个业务会话由主控插件主机启动与监督，有明确的启动顺序、故障重启和预期退出语义（handoff 等正常结束不重启）；CLI 不解析 legacy 清单、不写会话 journal、不注入业务会话 ID。
3. legacy 启动路径与 legacy 标志字段已随 R3/R5 删除，清单只声明插件主机启动的会话与插件（role/kind/order 保留为插件主机清单契约，不再服务 CLI 或旧启动路径）；单会话自部署形态按维护者裁决不保留（R5 删除），手动持续启动不再承诺行为执行。
4. 动作提交边界按维护者 2026-12-03 确认的修订范围落地：主控是不可逆事务（`item`/`equip`/`auto_ap`/`skill_up`）的唯一提交者与输入释放兜底者，逐帧行为槽（`move`/`skill`/`pickup`）由唯一租约持有者在自己的会话内提交。
5. 离线测试覆盖迁移后的边界；开发服真实客户端按机制验收（命令切换、抢占、会话故障恢复、handoff），不以旧行为数值为基准。
6. 文档同步：§5.4 的过渡说明、§9.2 进度行、`bot/README.md` 的当前能力和 `docs/CLIENT_LIMITATIONS.md` 的相关缺口不再把已退役路径写成现状。

#### 9.3.3 现状职责与目标归属

| 职责 | 现状位置 | 目标归属 | 阶段 |
| --- | --- | --- | --- |
| 会话启动、身份注入、journal | 已迁移：`legacy.lib.plugin_host.lua` 启动/监督 + `bot.sessions` 事实；CLI 只启动主控 | 已交付（R3） | R3 已完成 |
| 外部命令邮箱与 Intake 分类 | `main.lua` 374–403；`lib/intake.lua` | 主控 Intake 保留，分类规则随行为插件调整 | R2 |
| 命令应用、mode 状态机、回执与事务未知边界 | `main.lua`；`lib/state.lua`；`lib.receipts`；`legacy.lib.command_facts` | 命令作为总线意图由插件消费；回执出口收口到 `lib.receipts`；命令准入/结算收口到 Intake（`admit/settle/finish_delayed`，main 不再直写回执或直接 complete）；命令事件、持久命令状态与行为命令映射收口到 `legacy.lib.command_facts` | R2 |
| 主目标投影与执行者代际 | `main.lua` 79–103、192–219；`primary_coordinator.lua` | 协调者观察者直接消费裁决与插件事实；主控不生成目标 | R1/R2 |
| 行为执行（动态层直接路径）与委派 | 已删除（R1f/R5-2：`main.lua` 不再直连 idle/hunt/follow 行为相位） | 四个行为插件自主决定并执行 | 已完成 |
| 生存（低血、死亡、用药） | `survival.lua`、`lib/survival.lua` | 已完成（T4.2b、T4.2c 切片 1） | — |
| 养成窗口选择与调度 | 已迁移：`bot/legacy/plugins/growth_admission` 会话 + `lib/workflow_window` 投影；`lib/resident.lua` 已删除（R5-2） | 协调者观察者 + 各养成插件自主申请 | 已完成（R2） |
| 养成事务提交（equip/auto_ap/skill_up） | `lib/equipment.lua`、`lib/ap_guard.lua`、`lib/skill_allocator.lua` | 主控动作代理 | R0 |
| 补给低水位、撤退、供给事务 | `main.lua` 315–341、799–861、1134–1152、1238–1285、1306–1490；`lib/supply.lua` | supply 插件（依赖 #746） | R4 |
| 工作流窗口、quick move、补给/门户 handoff | `main.lua` 674–797、1306–1390；`lib/workflow_window.lua` | 主控过渡保留，T4.3 后再单独评估 | T4.3 外 |
| 世界观察、地形图、指标、内存持久化、热力采样 | `main.lua` 143–302、1154–1235；`lib/world`、`lib/terrain`、`lib/metrics`、`lib/memory` | 主控投影设施保留（不参与调度决策） | T4.3 外 |
| 影子通道（T4.2a 对照） | 已删除（原 `main.lua` 旁路与 `lib/shadow_arbiter.lua`） | 已退役（切换前证据收集已完成） | R0 已完成 |
| 动作代理执行器（item 槽） | `lib/action_executor.lua`、`lib/action_client.lua` | 主控保留并扩展到事务槽 | R0 |

#### 9.3.4 动作单写者范围修订建议

- 代价评估：`bot/` 非测试代码中直接动作调用约 143 个调用点（2026-12-02 按源码行统计；`combat` 31、`main` 21、`move` 17、`idle` 16、`loot` 11 等）。行为热路径大量依赖原生返回值决定下一步，例如 `move.lua` 的 `if not player.move(...)`、`combat.lua:930` 的 `local accepted, reason = player.jump()`、`loot.lua:476/572` 的 `player.pickup()`。跨会话代理的最短往返超过一个 tick：插件在 tick N 发布请求，主控在后续 poll 执行，结果再回到插件。主控与多数行为会话是 30Hz、生存与养成是 10Hz，实际增加约 30–200ms 延迟（档位见 `docs/TICK_FREQUENCY.md`），且需要为每个动作定义请求、结果与批量语义。
- 建议修订：主控作为**不可逆事务的唯一提交者**（`item`、`equip`、`auto_ap`、`skill_up`）和输入释放兜底者；逐帧行为槽（`move`/`skill`/`pickup`）由当前唯一租约持有者在自己的会话内提交。仲裁已保证同一动作槽不会有两个持有者，Runtime 在会话结束时释放该会话拥有的输入，因此“同一动作槽只有一个写者”的安全边界仍然成立，同时避免逐帧动作的跨会话延迟和成倍协议。
- 状态（2026-12-03 维护者确认）：按本修订范围执行——主控是不可逆事务（`item`、`equip`、`auto_ap`、`skill_up`）的唯一提交者与输入释放兜底者，逐帧行为槽（`move`/`skill`/`pickup`）由当前唯一租约持有者在自己会话内提交，不做跨会话代理。四个事务槽已按 §5.4 交付；§9.3.2 第 4 条据此落地。

#### 9.3.5 分批实施

- **R0 事务代理收尾（先做）**：动作代理扩展到 `equip`/`auto_ap`/`skill_up` 三个事务槽；三个养成 worker 的最终提交改为 `action.request`，主控校验对应槽租约后执行并回 `action.result`，仍以世界观察确认效果。删除影子通道及其测试。验收：离线契约（协议、租约、回退、无重放）+ 开发服真机（成长窗口打开、主控执行、观察确认）。事务槽部分与影子通道退役均已于 2026-12-02 交付（PR #764、本轮清理）。
- **R1 行为插件自主化**：四个行为插件从“等待主控 `bot.primary_executor` 委派的 worker”改为自主意图发布者；外部命令（hunt/follow/stay/move 等）改为总线事件由对应插件消费；主控删除 mode/委派决策与直接行为执行回退。默认 idle 由 idle 插件承担，评分与互斥规则写在插件内。拆分为 R1a–R1f 子切片，设计、前置约束与验收见 §9.4；R1a、R1c、R1d、R1e-1（follow）、R1e-2（navigate）、R1f-1（命令事件化/回执/门禁收尾）与 R1f-2a（持久命令事实驱动行为激活）已交付。
- **R2 主控业务收口**：删除命令应用/mode 状态机/回执逐条转发、growth admission 选择、resident 调度；回执、`transaction_unknown` 与外部意图应用边界收口到 Intake、仲裁和动作代理；主目标代际由协调者观察者驱动。R2 首切片已交付（2026-12-03，镜像 48ca0ee5；开发服真机验证 AP 窗口由插件会话选择、主控观察 lane 让行、AP 50→0/STR +50、行为 release/resume，`botctl stop` 连调度插件会话一起停，无错误事件）：托管运行时的 legacy resident 调度删除（生存/成长由独立会话负责，首 tick 不再抢跑养成事务）；成长 admission 的选择/调度迁到插件主机启动的独立会话（`bot/legacy/plugins/growth_admission`），会话发布 `bot.growth_lane` 与 `bot.growth_admission` 事实，窗口以主控会话 id 命名并携带 `controller_session_id` 供 worker 校验来源；主控不再调用 `growth_admission.step`，只发布 `growth_blocked`/`growth_workflow` 事实并观察 lane 让行。前置切片已交付（2026-12-03，镜像 a94677d1；后续切片 4 已删除 mode 字段）：主控每 tick 发布 `bot.controller_context`（`controller_session_id/kind/phase/status/character_id/scene_generation/growth_window/growth_supply_token`，TTL 1s）并在变化时写 `controller/context` 审计；成长 admission 与成长 worker 的 admission 改读该事实，窗口用唯一窗口串 fence，普通成长路径不再读 `bot.primary_goal`。R1f-2b-2b-2 第一切片（2026-12-03）起 supply 收货许可与交接也不再消费 coordinator goal：成长 admission 的装备窗口按 `controller_context.kind/status/growth_supply_token` 打开，成长 worker 的 supply scope 与 retiring 交接、主控到达 handoff 都改读该事实，`bot/` 运行时不再读取 `bot.primary_goal`；`primary_coordinator` 仍发布该事实作为对外投影供 CLI/public 补给工具使用，publisher 随 supply 工具迁移（R4 后）删除。开发服真机验证 AP 窗口：`controller/context` 出现/消失 `growth_window`，`growth:ap` 获授并 `auto_ap` accepted，AP 50→0、STR 219→269；空闲行为自主 grant，无错误事件。
- **R3 启动所有权与监督移交（已交付，2026-12-03）**：清单 legacy 条目改为插件主机启动与监督；启动顺序按清单 `order`（无 order 的非 legacy 插件按 id），会话 id 为 32 位十六进制（原生取消协议要求）；预期退出（`return_value=done` 或 `return_reason=supply_handoff`）不重启并写 `plugin.done`，其余故障按退避重启；插件主机每 tick 发布 `bot.sessions` 事实（`managed=1` + survival/behavior/growth 键），主控据此覆盖迁移期 `extra_context` 注入；CLI `start_default_bot` 只启动主控会话，随后按模块标记从 Runtime 会话状态发现清单会话并回填返回字段，不再写 journal 或注入业务会话 ID；`botctl`/`open` 保留原查询与停止语义（`bot stop` 先取消主控再取消子会话）。开发服真机（镜像 1b83aa08）已验证：CLI 只启动主控，插件主机启动 8 个清单会话并在 `open` 报告与 `script status` 中可见；取消行为会话后主机按退避重启；`botctl stop` 先停主控再停全部子会话，全部 `control_released=true` 且无重启；会话 id 必须是 32 位十六进制（原生取消协议），成长会话按 Runtime `return_value.worker` 区分。
- **R4 补给迁移**：与 #746 的新设计一起，supply 插件接管低水位检测、撤退、交接与供给事务；删除主控补给逻辑与 `lib/supply.lua` 的旧编排。状态（2026-12-03 维护者裁决）：补给判定/plan 解析/撤退决策分类已完成机械外移，但低水位来源、撤退执行、handoff 协议与供给事务属模块专项，随 #746 后置；不阻塞框架层收口。
- **R5 收尾退役**：删除主控剩余业务代码与单会话回退、清单 legacy 字段、CLI journal 路径；更新文档与测试基线；逐条复核 §9.3.2 的六条判定标准。R5-1（CLI 去 legacy 清单解析与会话发现改模块标记）已交付并在开发服验证；R5-2（托管化主控收尾）已交付：维护者裁决删除单会话自部署形态，主控删除 `hosted_runtime`/`can_delegate` 门控、`lib/resident.lua` 常驻调度、idle/hunt/follow 行为直连回退、`preserve_resident_action/movement` 与 CLI 旧注入字段回退，只从 `bot.sessions` 事实发现会话，会话缺席窗口只安全停手/放键；清单 legacy 字段由并行切片清理。

顺序理由：R0 成本低、收益直接（不可逆事务集中），并为 R2 的事务边界铺路；R1 是核心改造，但与启动所有权相对独立；R3 原计划放在行为收口之后，实际先行交付（启动/发现路径独立、可单独验收），行为收口 R1f-2/R2 继续推进；R4 依赖 #746；R5 最后。

#### 9.3.6 测试与真机验收

- `bot/legacy/main.lua` 现由 `test_idle_main.lua`、`test_hosted_main.lua`、`test_command_events.lua` 等驱动做行为级离线回归（见 `bot/legacy/test/run.lua`），托管契约用共享 hosted 假上下文覆盖。T4.3 每个切片把决策逻辑尽量下沉到可测的 lib/插件，并为迁移边界补契约测试；迁移前先录主控现行行为的机制事件（命令、模式、裁决、handoff）作为对照，不要求旧数值一致。
- 真机验收使用开发服与现有 T4 验收工作台；每个切片保留角色级回退开关，R5 时统一清理。验收后回安全区、停止 Bot、关闭客户端，证据写入工作台 `STATE.md` 与 PR。
- 迁移期间不新增模块/功能；发现旧行为 bug 只记录，不顺手修复（补给按 #746 流程处理）。

#### 9.3.7 未决问题（需维护者确认）

1. §9.3.4 的动作单写者范围修订：维护者 2026-12-03 已确认按修订范围执行（见 §9.3.4 状态）。
2. 单会话自部署形态：维护者已裁决删除（R5），`main.lua` 的行为回退与 `can_delegate` 分支已删除，手动持续启动不再承诺行为执行。
3. 行为插件自主化后的默认模式与命令优先级：行为命令事实 `bot.command_state` 与仲裁评分已承载当前行为；进一步调优属模块/行为策略专项，随 T5-C 暂缓，不阻塞框架层收口。
4. 启动所有权移交会改变 `bot start`/`open` 的返回字段；R3 已按“兼容返回字段”处理：CLI 按模块标记发现会话后回填原字段，调用方无需改动。
5. supply 插件与 #746 新设计的接口边界（低水位来源、撤退决策归属、交接协议）：随 #746 模块专项后置。

#### 9.3.8 框架层收口记录（2026-12-03）

维护者确认“框架按当前边界收口”，并给出动作单写者范围裁决。以下框架层能力已交付并在开发服验收：

- 插件会话启动/监督与 CLI 会话发现（R3、R5-1）；插件清单只声明会话与普通插件，legacy 字段已删除。
- 行为插件自主激活、仲裁动作槽、命令事件/持久命令事实、成长 admission 插件、Intake 命令准入/结算、回执 outbox（R1/R2）。
- 动作代理（不可逆事务槽）、controller 事实与 `primary_goal` 运行时消费清理、compat 事实去 mode（R0/R1f/R2）。
- 断开单会话自部署与行为直连回退，main 只保留框架内核；会话故障窗口只安全停手/放键（R5-2）。
- 公共配置契约与统一读取（T5-A/B）；R4 补给判定/plan/撤退决策已完成机械外移。

明确后置的模块专项：R4 补给低水位/撤退执行/handoff 协议/供给事务（#746）；scoped supply handoff 真机补验；T5-C 自适应行为；行为默认模式与命令优先级调优。上述项不阻塞框架层收口。

### 9.4 R1 行为插件自主化设计（2026-12-02）

R1 是 T4.3 的核心改造：行为插件从“主控委派的执行者”变为“自主意图发布者”。本节记录目标契约、实现约束与子切片；状态为设计基线，未实现部分不代表当前能力。

#### 9.4.1 现状链路与目标差

旧链路（已退役）：外部命令由 Intake 交给主控应用 → 主控按 `bot.mode` 与目标发布 `bot.primary_executor` → 原生观察者 `primary_coordinator` 维护 generation/交接并发布 `bot.primary_goal` → 行为会话在 goal 与 `behavior_arbiter` 租约都满足后执行自己的 resident。R1/R2 已删除该链路；R5-2 起主控也不再直连 idle/hunt/follow 相位。

目标：命令到达后由对应插件消费（`command.<kind>` 事件），插件根据世界观察与命令事实自行决定激活、评分和所需槽位并发布 `intent.normal`；仲裁授予后由插件执行；主控不再设置或委派 mode，也不再直接执行行为。主控保留：世界观察投影、事件总线唯一 poll/consumer 链、Intake、动作代理执行、安全放键与 handoff 释放、指标与持久化。

#### 9.4.2 前置约束（实现前调查结论）

主控在行为委派之外仍会直接操作角色，且这些路径不经过仲裁：

1. 补给撤退与到达/等待：`begin_retreat`、`travel.step`、回城卷轴、撤退中 idle 避险；
2. quick move、召唤 travel、navigate 委派交接；
3. idle 绳出口、场景切换清理、命令应用后的停手/放键清理、死亡与复活等待；
4. 成长窗口前后的停手与让行、supply handoff。

这些窗口目前靠 `bot.behavior_retire` 与 goal generation 让行为会话停止，但仲裁器并不知道“主控正在动作”。如果行为插件直接自主激活，会在上述窗口与主控同时写动作（典型：召唤 travel 时 idle 插件拿到 `move/skill/pickup` 租约开始找安全点）。因此 R1 必须先把主控动作窗口显式化，再让插件自主激活；R4 迁移补给后再评估是否把该窗口换成仲裁租约。

#### 9.4.3 子切片

- **R1a 主控动作状态事实（已交付；R2 起事实不再含 mode）**：主控每 tick 发布 `bot.controller_state` 共享事实（`busy`、`kind`、`scene_generation`，TTL 1s；R1a 初版含 mode，R2 起由 `kind` 与目标替代，业务阶段 `phase` 由 `bot.controller_context` 携带），kind 覆盖 `dead/revive/retreat/quick_move/command/travel/rope_exit/growth/recover`（R1c 增加单 tick 的 `field` 接管窗口）；kind 或目标变化写 `controller/state` 审计（行为模式切换由 `command/state` 审计覆盖）。只加事实与契约测试，不改动作路径。行为插件后续只读该事实。
- **R1b 命令事件化**：Intake 在命令获得应用窗口后发布 `command.<kind>`（hunt/follow/stay/stop/move/supply），value 为浅层标量（`kind/target/request_id/source/issued_at/ttl`）。过渡期插件只读事件、主控继续应用并回执；契约测试保证每条 granted 命令恰好一条事件，superseded/expired 不发应用事件。
- **R1c idle 自主激活（已交付，首个垂直切片）**：idle 插件读取 `bot.controller_state`（`mode=="idle"` 且 `busy=false`）与 `bot.behavior_retire` 自行决定是否申请 normal 意图（score 0.5、`move,skill,pickup`），通过 `legacy.lib.behavior_session.autonomous` 门禁：每次重新激活递增 epoch、换新 `request_id`，收到 grant 才运行；撤销时放键并丢弃阶段。主控删除 idle 的 `bot.primary_executor` 委派与 goal 依赖，新增只读 `arbiter.holder(context)` 供主控在直接动作前确认 idle 已让出仲裁；回图/避险接管等主控即将直接执行行为的窗口通过单 tick `field` 事实让自主 idle 先让出。`stop/stay` 回执继续沿用既有 `primary_idle_request`/coordinator generation 确认（本次未改确认点）。hunt/follow/navigate 在本切片仍由 goal 委派，R1d/R1e 迁移。
- **R1d hunt 自主激活（已交付）**：hunt 与 idle 一样读取 `bot.controller_state`（`mode=="hunt"` 且 `busy=false`）与 retire 事实，经 `legacy.lib.field_resident.autonomous_entry` / `legacy.lib.behavior_session.autonomous` 自行申请 0.6 意图；主控删除 hunt 的 goal 委派，仅在会话缺席时保留直接 `hunt_phase` 回退（R5-2 已删除该回退），指标/热力改为直接读 `bot.field.hunt` 会话投影；主控在回图/避险/召唤旅行等直接动作前用 `arbiter.holder` 等待 hunt 让出。命令事件化与派生 mode 延后到 R1f 收尾时与 mode/委派删除一起做。
- **R1e follow/navigate 自主激活**：拆成两个垂直切片。R1e-1（follow 自主激活，已交付）由 follow 会话读取 `bot.controller_state` 的 `mode`/`busy` 与新增的 `target` 投影自主申请 0.7 意图，主控删除 follow 的 goal 委派、`field_authorized` 与 `field` 交接发布，仅在会话缺席时保留直接 `follow_phase` 回退（R5-2 已删除该回退）；目标变化先以撤销完成放键、丢弃阶段，再以新目标重新激活；`npc:`/`portal:`/`point:` selector 目标仍由主控直接导航。命令事实采用 `bot.controller_state.target` 的逐 tick 持久投影而不是一次性事件，是因为 `bot.behavior_retire` 与会话重启恢复都要求目标在事件被错过时仍可读；R1b 的 `command.<kind>` 事件化与派生 mode 仍留到 R1f 统一收敛。R1e-2（navigate 自主激活，已交付）由 navigate 读取主控发布的 `bot.navigate_request`（quick move 与地图绑定回图请求，含主控递增的 `nav_generation`；跳图场景代次变化不撤销租约，请求 id 变化才换新 epoch）并自行申请 0.8 意图，结果按请求 id 发布 `bot.navigate_result`；主控删除 navigate 的 goal 委派、`primary_move_handoff` 交接门禁与 `delegate_session_id`，只发布请求、等待结果，会话缺席时保留直接 travel/target 回退。开发服真实客户端已验证（镜像 8f2aff1a）：地图绑定回图与 `move` quick move 均由 navigate 会话自主获授带 epoch 的租约并完成跨图 portal 确认/到达，主控按请求 id 收到 arrived 结果；取消 navigate 会话后主控直接 travel 回退完成同一 move 并回执；跳图加载期间请求事实短暂中断由 2s TTL + 5s 重试宽限吸收，全程无 `arbiter/error`、无 `navigate/request_invalid`、无降级事件。开发服真实客户端已验证 R1e-1（镜像 75f3e166）：`follow` 命令后 follow 会话自主获授带 epoch 的租约并自行导航到同图 owner；目标切换先释放旧租约再以新 epoch 重新获授；`stay` 抢占后 idle 自主恢复；selector 目标仍由主控直接导航；取消 follow 会话后主控直接 `follow_phase` 回退可继续跟随（当时回退路径，R5-2 已删除，会话故障改由插件主机重启）；全程无 `arbiter/error`、无 `behavior/arbiter_recover`、无降级事件。
- **R1f 收尾**：拆成两个切片。R1f-1（命令事件化与回执/门禁收尾，已交付）删除 `legacy.lib.behavior_session.step` 的 goal 门禁与 `legacy.lib.field_resident` 的 goal 委派路径（`M.main`/`M.entry`），行为会话只保留自主激活；命令获得应用窗口并应用成功后发布恰好一条 `command.<kind>` 总线事件（浅层标量，含 kind/target/request_id/source/issued_at/ttl）并写 `command/event` 审计（R1b 过渡实现，插件暂只读，主控继续应用与回执）；`stop/stay` 回执确认点从 coordinator goal 代际迁移为“仲裁器没有其它行为 holder、行为会话均已放键、native release 已确认”，轮询不再读 `bot.primary_goal`。开发服真实客户端已验证（镜像 041757ee）：`hunt` 与 CLI `quick idle`（快速邮箱 stop）各产生恰好 1 条 `command/event`，stop 回执在行为租约释放与 idle 自主获授后经新确认点完成，全程无 `arbiter/error`、无 `behavior/arbiter_recover`。为保持 R2 前的成长窗口与补给交接可用，`bot.primary_executor`/`bot.primary_goal` 投影仍保留，由 R1f-2 与 R2/R4 一并删除。R1f-2 拆成两步。R1f-2a（已交付，2026-12-03，镜像 d9e10c28；开发服真机验证 hunt/stay/stop 的 `command/state`、mode 投影与 `behavior:hunt`/`behavior:idle` 租约一致，无错误事件）把行为激活改由框架持久命令事实驱动：主控维护当前行为命令并每 tick 发布 `bot.command_state`（`kind/target/request_id/source/issued_at_ms`，TTL 1s），kind 变化写 `command/state` 审计；idle/hunt/follow 的自主门禁改为读该事实，`controller_state` 只保留 busy/窗口判断，行为插件不再从 `controller_state.mode` 推导激活。命令应用后按 follow/hunt/stop/stay/move 同步行为事实，内部回退到 idle 的路径经统一的模式转换同步；`bot.mode` 继续作为派生投影保留给 state/ops。R1f-2b 继续拆分。R1f-2b-2a（已交付，2026-12-03，镜像 6d733d45；开发服真机验证 controller_context 驱动协调者 goal kind/generation、hunt/stay/stop 行为租约正常，取消 hunt 会话后插件主机重启且主控不直接接替，无错误事件）删除主控的 `bot.primary_executor` 委派 fact：协调者观察者改为直接消费 `bot.controller_context`（含 executor kind/target/request_id/growth_window/status，世界未就绪时不提供 kind 等待），主控不再单独发布执行者投影；同时插件主机托管运行时删除 idle/hunt/follow 的主控直接执行回退（显式单会话自部署保留原回退，该形态与回退均由 R5-2 删除），会话故障由插件主机重启。R1f-2b-1（已交付，2026-12-03，镜像 a87f1dcc；开发服真机验证 hunt/stay/stop/move 的 command 事实、mode 投影与行为租约一致，move 期间 travel 阶段与到达后 idle 投影正确，无错误事件）把 `bot.mode` 改为派生投影：`bot.phase` 保存业务阶段（recover/travel/retreat/supply_hold/dead），行为策略由 `bot.command_state` 事实提供；`state.apply` 对行为命令只写 `phase/behavior_kind` 并由 `state.project_mode` 投影 `mode`，行为命令不再驱动 mode 状态机。业务代码暂时继续读派生 mode（R2 再删除）。R1f-2b-2b 继续拆分。R1f-2b-2b-1（已交付，2026-12-03）删除 state/主控中的 `mode` 字段本身与 `state.project_mode`：`legacy.lib.state` 只保存 `phase`（业务阶段）与 `behavior_kind`（命令行为），主控以 `current_mode()` 派生 mode 供 state/controller/业务读取；io.publish 显式接收派生 mode；combat/follow_crossmap/follow_phase 改读 `behavior_kind`，不再写或持久化 mode 状态机字段。R1f-2b-2b-2（第一切片已交付并在开发服真机验证，2026-12-03，镜像 ec1c605d：启动/命令/quick idle/AP 窗口/move 正常，无错误；scoped supply handoff 的 equipment 窗口留待后续 supply 切片真机补验）删除 bot 运行时对 `bot.primary_goal` 的过渡消费：成长 admission 的 supply 装备窗口、成长 worker 的 supply scope 与 retiring 交接、主控到达 handoff 均改读 `bot.controller_context`（`kind/status/growth_supply_token/controller_session_id`），`current_primary()` 删除；`primary_coordinator` 仍发布 `bot.primary_goal` 作为对外投影供 CLI/public 补给工具使用，publisher 在 supply 工具迁移（R4）与 R2 命令应用收口后删除。保留安全放键/handoff 释放，`bot.behavior_retire` 由控制器状态事实与仲裁释放替代。

每个子切片：离线契约测试 + 开发服真机机制验收（命令切换、抢占与共存、handoff、会话重启恢复）。R1c 直接删除旧 idle 委派路径、不保留运行期回退开关（回退为镜像回退）；hunt/follow/navigate 的委派已在 R1d/R1e-1/R1e-2 删除，`behavior_autonomy` 开关只在对应过渡切片评估，R1f 统一收敛。

#### 9.4.4 待确认项

1. R1a 采用共享事实还是直接把主控动作窗口接入仲裁租约：已按建议采用共享事实（R1a 已交付，R4 后再评估租约）。
2. `stop/stay` 回执的确认点：R1f-1 已迁移为“仲裁器无其它行为 holder + 行为会话已放键 + native release 已确认”，轮询不再读 coordinator goal；命令事件化（`command.<kind>`）已在 R1f-1 按 R1b 过渡范围交付（插件暂只读）；派生 mode 与 `bot.primary_executor` 删除留到 R1f-2（与 R2/R4 协同）。
3. 单会话自部署形态（§9.3.7 第 2 条）：维护者裁决删除，R5-2 已移除 R1f 保留的行为直连回退。

## 10. 任务分解

| 任务 | 交付 | 依赖 | 验收 |
| --- | --- | --- | --- |
| T1 事件总线与契约 | 跨会话事件发布/订阅、序号/来源/等级、去重与轮次上限、审计事件 | 无 | 离线契约测试；插件会话间事件顺序可核对 |
| T2 插件接口与加载器 | describe/load/tick/on_event/on_preempt/on_resume；公共 plugins.conf；插件会话生命周期 | T1 | 新增插件只改清单即可加载；插件崩溃自动隔离/重启 |
| T3 主控仲裁器 | 一般意图评分排序、紧急抢占、排他窗口、外部意图强制切换通道、动作槽单一提交、裁决事件 | T2 | 离线场景：一般冲突切换、紧急抢占、排他窗口中断后不恢复旧状态、外部最新意图强制切换 |
| T4 现有模块插件化迁移 | T4.1 清单驱动现有会话；T4.2 业务插件化与动作单写者；T4.3 主控业务调度退役与 legacy 启动路径移除，启动所有权已移交插件主机（拆分见 §9.3） | T3 | 框架层已收口（2026-12-03，§9.3.8）；R4 补给业务主体随 #746 模块专项后置；离线回归与实机机制验证 |
| T5 公共配置与自适应基础 | 插件默认参数、运行时观察调整、角色配置依赖降低 | T4 | T5-A/B 已交付（公开配置契约与统一读取）；T5-C 自适应行为暂缓 |
| T6 域协调器接口预留 | 跨 bot 事件通道、域标识、外部 assignment 输入 | T3 | 契约测试；不实现协调策略 |
| T7 统一外部意图入口 | 三源适配器、统一字段、latest-only 单槽、强制切换、来源标记与审计 | T1 | 离线契约测试；三源写入同一序列可核对；新指令强制切换、旧回执 superseded；不设 owner |
