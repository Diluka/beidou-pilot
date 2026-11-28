# Bot 协调服务：详细设计与开发契约

- 状态：设计定稿，尚未实现；本文中的接口和行为属于计划，不代表当前能力
- 日期：2026-11-28
- 适用：北斗 V17 原版 GUI 客户端、伴游机器人 Lua 包、宿主工作台
- 目标里程碑：[Bot 协调服务：队伍协同 MVP](https://github.com/Diluka/beidou-pilot/milestone/2)
- 目标读者：维护者、客户端与 Bot 开发者、后续领取任务的执行会话

## 0. 一句话结论

用一个独立的 **Bot Coordination Service** 管理全部受管 Bot 的注册、协调域、租约和高层计划；每个 Bot 仍在自己的客户端容器里由唯一 Lua tick 会话控制动作。第一阶段只交付队伍级的分区、普通怪目标选择单占、显式集火、人类协作和外部玩家礼让；地图级与全局调度复用同一协议，但不进入第一阶段承诺。

协调服务不是逐帧控制器，也不是所有 Bot 共写的一份全局 Lua 状态。它是单写者控制面：Bot 发布本端事实，协调服务发布带期限的分配，Bot 用本端最新观察和安全规则作最终裁决。

## 1. 已核实的当前事实

1. 每个角色使用独立工作台和独立 GUI 容器，角色目录整体读写挂载为容器 `/work`；各 Bot 的 `/work` 不是同一个目录。
2. Bot Runtime 是客户端内唯一动作控制者；同一客户端的所有 tick 会话共享唯一 `player` 动作槽，因此一个角色不能再并行启动第二套协调动作会话。
3. 当前 Bot 已用 `/work/bot/state.json`、`events.jsonl` 和固定槽位命令邮箱与宿主通信；状态常规每秒发布一次。
4. Bot Lua 不应直接访问 Docker、其他工作台或宿主进程；客户端容器不挂 Docker socket。
5. `game.scene.players` 能观察同图玩家；Lua 当前没有可靠的队伍成员、队员 HP、队友地图或通用聊天领域。
6. 当前怪物观察含本端场景对象引用、`object_id`、`template_id`、位置和活动状态，但跨客户端是否为同一怪物提供相同稳定 `object_id` 尚未经过双客户端契约验证。
7. `scene_generation` 是本客户端的场景代次，只用于失效本端引用，不能作为跨客户端共同场景 ID。
8. 原生桥已有私聊命令、队伍创建/邀请/接受等有限能力，并在队伍频道监听 owner 的 `@` 指令，让每个 Bot 队友各自写入本地邮箱执行。该入口适合传递人类意图，不是可靠的 Bot 间消息总线。
9. 当前 `bot/lib/io.lua` 的命令邮箱只接受固定字段和命令种类，不适合承载不断覆盖的协调快照。
10. 当前 `bot/lib/world.lua` 只专门投影 owner，没有把全部同图玩家保留给 Bot 策略；协调实现需要增加最小玩家投影，但不修改公开 tick Lua API。

## 2. 目标与非目标

### 2.1 第一阶段目标

- 一个协调服务进程管理同一宿主机上的多个独立 Bot 容器。
- Bot 通过现有角色工作台文件与服务通信，不要求 Lua 联网。
- 多个队伍可以同时注册；每个队伍拥有隔离的协调域、成员、策略、epoch 和 revision。
- 普通刷怪时优先把 Bot 分配到不同平台或区域；普通怪默认只允许一个 Bot 占用。
- owner 明确要求、内容包声明 BOSS/精英，或保护任务出现高优先级威胁时，可以显式集火。
- 队伍中有人类时，默认只派一个 Bot 贴近协助，其他 Bot 负责外围、跟随或防守。
- 无法证明属于队伍的同图玩家按外部玩家处理，Bot 礼让其附近普通怪和掉落。
- 服务、Bot 或文件通信故障时，租约自动过期；Bot 继续自保，但不会退回无约束抢怪。
- 接口、状态机、错误码和验收场景足够明确，后续任务可以直接按本文锁定契约开发。

### 2.2 后续演进目标

- 多宿主机本地 Agent 与中央服务通信。
- 地图级多队伍区域分配、拥挤度和频道调度。
- 全部受管 Bot 的任务、职业组合、补给、维护和长期计划。
- 队伍成员、队员 HP、地图和聊天领域就绪后的精确人机协作。

### 2.3 第一阶段非目标

- 不让中央服务逐帧调用移动、跳跃、技能、拾取或用药。
- 不让 Bot Lua 直接访问网络、Docker API 或其他角色目录。
- 不引入 Redis、Kafka、RabbitMQ 或分布式共识。
- 不创建一份所有 Bot 都可读写的全局黑板。
- 不承诺跨宿主机生产部署；只冻结未来网络传输 envelope。
- 不承诺自动换频道、交易、组队任务 NPC 交互或全服经济调度。
- 不把同图邻近、朝向、怪物消失等近似事实解释为玩家真实目标或怪物归属。
- 不在共同怪物身份未经验证时承诺精确单怪集火。
- 不允许非 owner 玩家默认控制 Bot；可信副指挥必须显式配置。

## 3. 术语和标识

| 术语 | 含义 |
| --- | --- |
| Bot Runtime | 运行在角色 GUI 容器中的常驻 Lua tick 包，是该角色动作的唯一控制者。 |
| Coordinator | Bot Coordination Service 的队伍和全局协调核心。 |
| File Adapter | 同宿主模式下读取各工作台状态、写入各工作台分配文件的适配器。 |
| Local Agent | 多宿主模式下部署在每台 Bot 宿主机上的代理；Lua 仍只读写本地文件。 |
| Fleet | 一组由同一控制面管理的 Bot 注册集合，不等于游戏内队伍。 |
| Squad | 一个战术协调域；一个 Bot 同一时刻最多加入一个活动 Squad。 |
| Map Scope | 多个 Squad 在同一已确认场景中的地图级协调域。第一阶段只保留模型，不实现自动调度。 |
| Cohort | 被证明处于同一实际游戏场景、可以共享区域或目标分配的一组 Squad 成员。 |
| Observation | Bot 从本客户端读取并投影给协调器的事实。 |
| Intent | owner、内容包或全局计划提出的高层意图，如 `spread`、`focus`、`regroup`。 |
| Assignment | 协调器给单个 Bot 的带版本、期限和适用条件的建议。 |
| Lease | Assignment 对区域或目标的短期占用权；过期自动失效。 |
| Epoch | 协调器进程或 Squad 会话代次；用于拒绝旧进程遗留分配。 |
| Revision | 同一 epoch 内单调递增的分配版本。 |
| Shared Target Key | 经验证可在多个客户端共同识别同一怪物的键。未验证时不存在。 |

标识格式：

```text
bot_id       = workbench 标识，例如 dev/BotA
fleet_id     = 1～64 个小写字母、数字、短横线，例如 my-bots
scope_id     = squad:<fleet_id>:<name>
coordinator_epoch = 128 bit 随机十六进制字符串
intent_id    = 来源生成的幂等 ID
assignment_id = <epoch>:<revision>:<bot_id>
```

`bot_id` 是控制面身份，不等于游戏角色 ID。角色 ID 和名字由 Bot Observation 上报；`run_id/instance_id` 仅在宿主工作台能够可靠提供时由 File Adapter 补充，无法取得时保持 `null`，不能由 Lua 猜测。

## 4. 总体架构

```text
┌──────────────────────────────────────────────────────────────────┐
│ Docker 宿主机 / 控制机                                           │
│                                                                  │
│  ┌────────────────────────────────────────────────────────────┐  │
│  │ Bot Coordination Service                                   │  │
│  │  Registry / Scope Manager / Policy / Assignment / Metrics  │  │
│  └───────────────────────┬────────────────────────────────────┘  │
│                          │ File Adapter                           │
│         ┌────────────────┼────────────────┐                       │
│         ▼                ▼                ▼                       │
│  workbench BotA   workbench BotB   workbench BotC                │
│  bot/state.json   bot/state.json   bot/state.json                │
│  bot/coord.conf   bot/coord.conf   bot/coord.conf                │
│         │                │                │                       │
│         ▼                ▼                ▼                       │
│   GUI Bot 容器 A    GUI Bot 容器 B    GUI Bot 容器 C             │
│   Lua 唯一控制者    Lua 唯一控制者    Lua 唯一控制者              │
└──────────────────────────────────────────────────────────────────┘
```

### 4.1 组件职责

| 组件 | 负责 | 不负责 |
| --- | --- | --- |
| Bot Runtime | 本端观察、安全、路径、动作、效果核对、协调租约验证、降级 | 跨 Bot 聚合、容器生命周期、网络重试 |
| File Adapter | 解析工作台目录、读取状态、原子写分配、检查新鲜度 | 战术算法、游戏动作 |
| Registry | Bot 身份、能力、owner、在线状态、所属 Squad | 推断游戏内真实队伍 |
| Scope Manager | Fleet/Squad/Map Scope 生命周期和成员关系 | 逐帧场景读取 |
| Policy Engine | owner 权限、外部玩家礼让、模式优先级、内容策略 | 绕过本地安全 |
| Assignment Engine | 区域分配、目标选择容量、集火、编队槽、租约和滞回 | 直接写 `player` |
| Host Supervisor | 运行/重启协调服务，按现有工作台管理客户端 | 介入每次分配 |
| Local Agent（后续） | 跨宿主上传观察、接收分配、写本地文件 | Lua 策略和全局决策 |

### 4.2 单写者规则

- Bot Runtime 是本角色动作的唯一写者。
- Coordinator 是 Squad Assignment 的唯一写者。
- 每个 `fleet_id` 同一宿主只允许一个活动 Coordinator 进程。
- Bot 只能发布自己的 Observation，不能发布其他 Bot 的事实。
- File Adapter 只能写对应角色的 `coord.conf` 和协调回执目录，不修改账号、计划、脚本代码或运行目录。
- owner/聊天只产生 Intent，不直接生成共享怪物目标。
- 现有直达 Bot 邮箱的 `stop/stay/follow` 仍作为高优先级本地覆盖；Fleet 模式下的 `hunt` 只表示恢复协调狩猎，仍必须经过区域和租约过滤，不能退回单 Bot 自由选怪。
- 现有邮箱 `done/<id>=ok` 只证明命令被解析并应用到 Bot 状态，不证明角色移动、命中、拾取或模式目标已经在游戏中完成。

### 4.3 部署形态

第一阶段支持两种等价形态：

1. **宿主前台进程**：`tools/botfleet run ...`，由 systemd、DSH 或其他宿主监督器托管。
2. **独立协调服务容器**：只挂载显式列入 Fleet 的角色 `bot/` 目录和只读配置；不挂 Docker socket，不挂账号文件，不直接管理游戏进程。

开发与离线测试优先使用宿主前台进程。容器部署只改变 File Adapter 的根路径，不改变协议。

### 4.4 多宿主预留

```text
Bot Lua ↔ 本机 /work/bot 文件 ↔ Local Agent ↔ HTTPS/WebSocket ↔ Coordinator
```

第一阶段不实现 Local Agent 网络传输，但所有网络消息复用第 8 节 envelope。Lua 永远不直接处理证书、令牌、重连或服务器地址。

## 5. 协调域与权限层级

### 5.1 域模型

```text
Fleet
├── Squad alpha
│   ├── BotA
│   ├── BotB
│   └── HumanOwner
├── Squad beta
│   ├── BotC
│   └── HumanOwner2
└── 未编队 Bot 池
```

一个 Bot 可以属于一个 Fleet，但同一时刻最多属于一个活动 Squad。未来 Map Scope 可以包含多个 Squad，但不能直接改变 Squad 内某只 Bot 的战斗目标，只能给区域、密度或迁移建议。

### 5.2 决策优先级

```text
本地死亡/低血/输入释放/不可达等安全事实
> owner 的 stop、stay、regroup 等立即指令
> 内容包的强制任务阶段和失败条件
> Squad 战术 Assignment
> Map Scope 区域或密度建议
> Fleet 长期计划
> Bot 的受限本地兜底
```

低优先级只能提出意图，不得覆盖高优先级已经触发的动作。

### 5.3 权限角色

| 角色 | 默认权限 |
| --- | --- |
| owner | 全部可逆战术指令；不可逆动作仍按项目既有授权。 |
| trusted commander | `status`、`regroup`、`spread`、`yield`；不能改 owner、Fleet、长期计划。 |
| 其他人类队员 | 只作为协作对象，不执行其指令。 |
| 外部玩家 | 不执行指令；建立礼让区域。 |
| LLM/宿主计划 | 只能提交白名单 Intent，优先级低于 owner。 |

第一阶段真实队伍成员领域缺失，因此 `trusted_humans` 是配置名单，不声称等同于服务端队伍。

## 6. 宿主配置契约

### 6.1 Fleet 配置

配置使用标准 INI，避免自造动作 DSL。建议路径由调用方显式提供，不在角色目录中隐式发现。

```ini
[fleet]
schema = 1
id = alpha
environment = dev
owner_name = Owner
observation_stale_ms = 2500
offline_ms = 5000
assignment_lease_ms = 3000
reconcile_interval_ms = 500
external_player_radius = 300
human_loot_radius = 150
shared_target_identity = disabled

[squad "main"]
mode = spread
trusted_humans = FriendA,FriendB
content = field_hunt
looter_slot = 1
degraded_mode = follow_owner

[bot "a"]
workbench = dev/BotA
squad = main
role = melee
slot = 1

[bot "b"]
workbench = dev/BotB
squad = main
role = ranged
slot = 2
```

边界：

- `schema` 必须精确为 `1`。
- `id`、Squad 名和 Bot 别名必须匹配 `^[a-z0-9][a-z0-9-]{0,63}$`。
- `environment` 为 `dev` 或 `live`，每个 `workbench` 必须属于该分区。
- `workbench` 必须是 `dev/NAME` 或 `live/NAME`，不得包含 `..`、绝对路径或额外 `/`。
- 同一配置中的 `workbench`、Bot 别名和 `slot` 必须唯一。
- `owner_name` 第一阶段必须非空；为空时协调器拒绝进入 active，避免陌生聊天来源控制 Fleet。
- 未知 section、未知 key、重复 Bot、越界整数均为配置错误，服务不启动。
- `trusted_humans` 只接受逗号分隔的非空角色名；去除两侧空白，重复项报错。
- `role` 第一阶段允许 `melee`、`ranged`、`support`、`defender`。
- `shared_target_identity` 只允许 `disabled/verified`，默认 `disabled`；只有第 18.1 节证据通过并更新当前能力文档后才能配置 `verified`。
- `looter_slot` 必须指向该 Squad 的现有 Bot slot。
- `degraded_mode` 只允许 `follow_owner` 或 `idle`；owner 不可见时两者都实际落到 `idle`。

### 6.2 默认常量

| 常量 | 默认值 | 说明 |
| --- | --- | --- |
| `reconcile_interval_ms` | 500 | 协调循环周期，不等于 Lua tick。 |
| `observation_stale_ms` | 2500 | 超过后不分新目标。 |
| `offline_ms` | 5000 | 超过后视为离线并释放租约。 |
| `assignment_lease_ms` | 3000 | Assignment 本地最大有效期，必须为整秒。 |
| `lease_reassignment_margin_ms` | 1000 | 旧租约墙钟到期后的交接安全余量。 |
| `external_player_radius` | 300px | 外部玩家普通怪回避半径。 |
| `human_loot_radius` | 150px | 人类附近掉落礼让半径。 |
| `target_switch_improvement` | 0.20 | 新目标成本至少改善 20%。 |
| `target_switch_stable_ms` | 3000 | 改善持续至少 3 秒。 |
| `target_min_dwell_ms` | 10000 | 非失效原因下，目标至少持有 10 秒才允许成本型迁移。 |
| `handoff_cooldown_ms` | 1500 | 目标释放后的短暂交接冷却。 |
| `max_candidates_per_bot` | 8 | 每个 Bot 上报候选上限。 |
| `max_assignment_bytes` | 16384 | `coord.conf` 最大字节数。 |

默认值属于 v1 锁定契约；任务若要调整，先更新本文和对应任务单。

## 7. Bot 文件协议

### 7.1 本地身份：`coord-local.conf`

Bot Runtime 需要一个不依赖 Assignment 的本地身份，才能发布初始 Observation 并拒绝误投给其他角色的分配。Coordinator 在取得 Fleet 锁和角色 `coord-owner.lock` 后，先为每个角色原子写 `/work/bot/coord-local.conf`：

```ini
schema=1
bot_id=dev/BotA
fleet_id=alpha
squad_id=squad:alpha:main
role=melee
slot=1
owner_name=Owner
trusted_humans=FriendA,FriendB
degraded_mode=follow_owner
external_player_radius=300
human_loot_radius=150
shared_target_identity=disabled
```

契约：

- 所有字段必填，未知/重复字段拒绝；`role`、`slot`、`owner_name`、`trusted_humans`、`degraded_mode`、两个礼让半径和共享目标能力必须与 Fleet INI 一致。
- `trusted_humans` 使用逗号分隔；角色名不得含逗号、换行或 `=`。空名单仍写 `trusted_humans=`。
- Bot 只有在 `coord-local.conf` 有效时才发布 `coordination`，否则协调状态为 `disabled`。
- `bot_id` 是 Bot 校验 `coord.conf` 的本地权威；不能从 Assignment 自己学习身份。
- Lua 每 tick 的 owner/trusted/external 分类、礼让半径和 Assignment 失效后的 `follow_owner/idle` 降级只读取 `coord-local.conf`，不依赖已经过期的 `coord.conf`。
- File Adapter 启动前还必须读取每个角色现有 `/work/bot/config.conf`，确认 `owner_name` 非空且与 Fleet `owner_name` 完全一致；不自动改写该文件，避免绕过原生聊天桥的 owner 过滤。
- Coordinator 正常退出不删除 `coord-local.conf`；Assignment 到期后 Bot 降级。另一个 Fleet 只有取得同一角色锁后才能原子覆盖本地身份。
- 运行中发现有效本地身份改变时，Bot 先 `expire("coord_identity_changed")` 停止旧协调输入，再采用新身份；不能把旧 Assignment 迁移到新 Fleet。
- Bot Lua 重启时重新读取本地身份；旧 `coord.conf` 还必须通过 `bot_session_id/scene_generation/map_id` 才可能被接受。

### 7.2 Observation：扩展 `state.json`

保留现有顶层 `schema=1` 和既有字段，以可选新增字段的方式加入 `coordination.schema=1`；旧 Bot 没有 `coordination` 时不能加入活动 Fleet。未知值写 JSON `null`，不能用 `0`、空字符串或空数组伪造已知事实。

```json
{
  "schema": 1,
  "ts_ms": 1795872400000,
  "session_id": "script-123",
  "mode": "hunt",
  "map_id": 100020000,
  "scene_generation": 8,
  "x": -420,
  "y": 240,
  "hp": 500,
  "max_hp": 600,
  "coordination": {
    "schema": 1,
    "bot_id": "dev/BotA",
    "fleet_id": "alpha",
    "squad_id": "squad:alpha:main",
    "character_id": 123,
    "character_name": "BotA",
    "run_id": null,
    "platform": 3,
    "safety": {
      "dead": false,
      "retreating": false,
      "low_supply": false,
      "world_ready": true
    },
    "visible_players_complete": true,
    "visible_players": {
      "124": {"character_id": 124, "name": "BotB", "x": 120, "y": 240, "platform": 4},
      "200": {"character_id": 200, "name": "Owner", "x": -100, "y": 240, "platform": 3},
      "300": {"character_id": 300, "name": "Other", "x": 500, "y": 240, "platform": 4}
    },
    "combat_target": {
      "object_id": 456,
      "template_id": 100100,
      "platform": 3
    },
    "candidates": {
      "456": {
        "object_id": 456,
        "template_id": 100100,
        "platform": 3,
        "x": -300,
        "y": 240,
        "path_cost": null,
        "reachability": "reachable",
        "eligible": true
      }
    },
    "intent": {
      "id": "Owner:focus:1795872400",
      "source": "owner_party",
      "sender_name": "Owner",
      "kind": "focus",
      "created_ms": 1795872400000,
      "ttl_ms": 10000,
      "args": {}
    },
    "applied": {
      "coordinator_epoch": "ab12cd34ef567890ab12cd34ef567890",
      "revision": 27,
      "assignment_id": "ab12cd34ef567890ab12cd34ef567890:27:dev/BotA",
      "result": "active",
      "reason": null
    }
  }
}
```

字段要求：

- `visible_players` 是以十进制 `character_id` 字符串为键的 JSON 对象，只发布当前 `game.scene.players` 能观察到的最小身份和位置，不发布聊天正文、装备或其他无关信息。
- `visible_players_complete=false/null` 时，协调器不能用对象中缺少某键断言成员不在场。
- `candidates` 是以十进制 `object_id` 字符串为键、最多 8 项的 JSON 对象；空集合编码为 `{}`，与当前 Lua JSON 编码器一致，不要求新增空数组哨兵。
- `candidates` 由新协调观察逻辑从 `world.mobs` 过滤，不依赖当前只返回一个目标的 `combat.select`。先按本地距离截断，再对最多 8 个候选使用按 `(scene_generation, from_platform, to_platform)` 缓存的 `terrain.plan` 或同平台判断填写 `reachability=reachable|unreachable|unknown`；没有可靠代价时 `path_cost=null`。
- 只有 `reachability=reachable` 才能写 `eligible=true`。规划超预算或事实不完整写 `unknown`，不能伪装可达；协调器对 `path_cost=null` 使用平台/x 距离和固定不确定性惩罚。
- `eligible=false` 只用于解释候选为何不应分配；协调器不能把它改成可选。
- `combat_target` 是本端当前攻击目标，不代表协调器已经确认共享身份。
- `intent` 每次只投影尚未过期的最高优先级人类或宿主 Intent；必须包含规范化 `sender_name` 和按 kind 白名单解析的 `args` 对象。`stop` 仍由 Bot 本地立即执行。
- `applied` 是 Bot 对最近 Assignment 的投影确认，不是单独的动作成功证明。

发布频率：

- 常规不快于每秒一次。现有 `ts_ms=os.time()*1000` 只有秒级精度；File Adapter 以宿主文件 `mtime_ns` 作为新鲜度主依据，并把 JSON `ts_ms` 仅用于来源时间和异常诊断。
- 模式、地图、目标、外部玩家集合、安全状态、Intent 或 Assignment 应用结果变化时可以强制发布。
- 同一宿主帧只写一次；继续使用临时文件加 replace/rename。现有 Wine/Windows 覆盖回退可能先删除旧文件再 rename，允许出现短暂缺失窗口，因此 File Adapter 必须把单次缺失视为 unknown/transient，而不是新鲜空状态。

### 7.3 Assignment：`coord.conf`

Coordinator 为每个 Bot 写一个完整快照；后写覆盖旧版本，不使用命令邮箱槽位。

```ini
schema=1
fleet_id=alpha
squad_id=squad:alpha:main
bot_id=dev/BotA
coordinator_epoch=ab12cd34ef567890ab12cd34ef567890
revision=28
assignment_id=ab12cd34ef567890ab12cd34ef567890:28:dev/BotA
bot_session_id=script-123
scene_generation=8
issued_ms=1795872400500
lease_duration_ms=3000
lease_until_ms=1795872404000
mode=spread
role=melee
slot=1
map_id=100020000
cohort_id=cohort:ab12cd34ef567890ab12cd34ef567890:41
zone_platforms=3,4
zone_x_min=-800
zone_x_max=-50
target_key=
target_object_id=
target_template_id=
formation_anchor=owner
formation_offset_x=-100
formation_offset_y=0
external_player_radius=300
human_loot_radius=150
loot_allowed=1
looter_slot=1
reason=zone_assignment
```

解析规则：

- UTF-8、LF 或 CRLF；空行允许，注释和重复 key 不允许。
- 所有 v1 key 必须出现；可空字段仍写 `key=`。
- 未知 key、缺 key、重复 key、非法数字、非有限数、文件超过 16KiB均拒绝整份快照。
- `coordinator_epoch` 必须匹配 `^[0-9a-f]{32}$`；`revision` 是非负整数，同 epoch 必须严格大于已应用 revision。
- `bot_session_id` 必须等于当前 `context.tick.script_id`，`scene_generation` 和 `map_id` 必须等于当前本端观察；任一不符都把整份快照视为旧运行遗留并拒绝。
- 新 epoch 可以从 revision 0 开始。因为 epoch 是随机 ID、不可排序，Bot 只在角色独占锁保证单写者、当前 session/scene 匹配且 `issued_ms` 严格晚于最近已接受快照时接受 epoch 切换；旧写者隔离不能只依赖字符串比较。
- `issued_ms`、`lease_duration_ms` 和 `lease_until_ms` 使用 Unix 毫秒；`lease_duration_ms` 必须为 1000 的倍数，`lease_until_ms` 向上取整到整秒且大于 `issued_ms`。
- Bot 的 `os.time()*1000` 只有秒级精度。接受快照时同时计算 `local_deadline = context.tick.time + min(lease_duration_ms, lease_until_ms-wall_now)/1000`；租约必须同时满足墙钟未到期和本地单调 deadline 未到期。墙钟前跳会安全地提前过期，墙钟后跳不能把租约延长超过 `lease_duration_ms`。
- `cohort_id` 是服务端诊断键，不是本地场景证明；Bot 的接纳边界是 `bot_session_id + scene_generation + map_id`，任一变化立即停止提交该 Assignment 产生的新攻击/技能输入并撤销本地协调目标。
- `role` 必须与配置中的 `melee`、`ranged`、`support` 或 `defender` 一致；`slot` 必须是正整数，且二者都必须与 `coord-local.conf` 一致。
- `external_player_radius/human_loot_radius` 是快照中的审计副本，必须与 `coord-local.conf` 一致；Lua 实际礼让以本地配置为权威，避免旧 Assignment 改变安全边界。
- `loot_allowed` 为 `0/1`；仅 `loot_allowed=1` 且本 Bot `slot=looter_slot` 时允许协调模式下选择掉落。
- `zone_platforms` 是逗号分隔正整数；空表示不限制平台。
- `zone_x_min/max` 为空表示不限制 x；两者同时存在时 `min <= max`。
- `target_key` 为空表示没有精确目标；不允许只有 `target_object_id` 而没有已启用的共享目标能力。
- `formation_anchor` 为 `owner`、`objective`、`target` 或空。
- `mode` 允许 `idle`、`spread`、`assist`、`focus`、`defend`、`regroup`、`yield`。

### 7.4 Assignment 应用结果

Bot 在下次 `state.json` 发布中填写：

| `result` | 含义 |
| --- | --- |
| `active` | 快照有效并正在影响候选或站位。 |
| `accepted_waiting` | 快照有效，但目标/owner/地形暂不可见，Bot 安全等待。 |
| `completed` | 一次性 `regroup` 等目标已完成；等待新 revision。 |
| `expired` | 租约过期，已撤销战术动作。 |
| `rejected` | 整份快照无效。 |
| `superseded` | 已被更高 revision 替代。 |
| `safety_override` | 本地安全处理暂时覆盖 Assignment。 |

`reason` 使用第 20 节错误码。

### 7.5 原子写和文件所有权

- Bot Runtime 写 `state.json` 和 `events.jsonl`。
- Coordinator 在每个角色 `bot/coord-owner.lock` 上持有 OS 排他锁，并写 `coord.conf`；快照先写同目录临时文件，再 `os.replace`。
- Bot Runtime 只读 `coord.conf`，不删除、不改名，也不参与宿主锁竞争。
- Coordinator 不读取或修改账号、`plan.conf`、脚本会话文件和运行桥目录。
- 文件短暂缺失按“保留内存中最近有效 Assignment，直到租约到期”处理；不能把短暂缺失解释成立即 stop。

## 8. 服务 API 与传输抽象

### 8.1 服务内部接口

实现语言第一阶段使用 Python 标准库。核心逻辑与文件 I/O 分离：

```python
@dataclass(frozen=True)
class Observation:
    bot_id: str
    fleet_id: str
    squad_id: str
    received_ms: int
    payload: dict[str, object]

@dataclass(frozen=True)
class Intent:
    intent_id: str
    scope_id: str
    source: str
    kind: str
    created_ms: int
    ttl_ms: int
    args: dict[str, object]

@dataclass(frozen=True)
class Assignment:
    bot_id: str
    coordinator_epoch: str
    revision: int
    lease_until_ms: int
    payload: dict[str, object]

@dataclass(frozen=True)
class CoordinatorState:
    coordinator_epoch: str
    next_revision: int
    presence: dict[str, object]
    scopes: dict[str, object]
    leases: dict[str, object]
    intent_dedupe: dict[str, int]

@dataclass(frozen=True)
class ReconcileResult:
    state: CoordinatorState
    assignments: tuple[Assignment, ...]
    events: tuple[dict[str, object], ...]

class Coordinator:
    def reconcile(
        self,
        state: CoordinatorState,
        now_ms: int,
        observations: tuple[Observation, ...],
        intents: tuple[Intent, ...],
    ) -> ReconcileResult: ...
```

`Coordinator.reconcile` 是显式有状态的纯状态转移边界：不读文件、不睡眠、不调用 workbench、不发送网络请求。Cohort 连续轮数、区域保留、目标最短驻留、外部玩家去抖、租约和 Intent 去重都只能写入/读取 `CoordinatorState`。相同的 `state + observations + intents + now_ms` 必须产生相同结果，方便离线重放。

File Adapter 接口：

```python
class Adapter:
    def read_observations(self, now_ms: int) -> list[Observation]: ...
    def write_assignments(self, assignments: list[Assignment]) -> None: ...
    def write_service_state(self, state: dict[str, object]) -> None: ...
```

### 8.2 宿主 CLI

建议新增独立 `tools/botfleet`，不把多角色协调逻辑塞入现有单角色 `tools/botctl`。

```bash
tools/botfleet validate private/workbenches/fleets/alpha.ini
tools/botfleet once private/workbenches/fleets/alpha.ini --now-ms 1795872400000
tools/botfleet run private/workbenches/fleets/alpha.ini
tools/botfleet status private/workbenches/fleets/alpha.ini
tools/botfleet intent private/workbenches/fleets/alpha.ini --squad main --kind spread --ttl 30
tools/botfleet intent private/workbenches/fleets/alpha.ini --squad main --kind focus --target-key KEY --max-participants 2 --ttl 10
tools/botfleet intent private/workbenches/fleets/alpha.ini --squad main --kind regroup --ttl 30
tools/botfleet intent private/workbenches/fleets/alpha.ini --squad main --kind spread --ttl 30 --id operator-fixed-id
```

行为：

- `validate`：只解析配置并检查工作台/bot 目录边界，不启动客户端、不写文件，也不取得 Fleet/角色锁。
- `once`：取得与 `run` 相同的 Fleet 和全部角色锁，读取一次 Observation、计算并写一次 Assignment，输出完整 JSON 摘要后释放锁；用于测试和诊断，不能与 `run` 并发。
- `run`：前台持续运行，不自行 daemonize；收到 SIGINT/SIGTERM 时写服务停止事件并退出，不关闭 Bot 客户端。
- `status`：只读协调服务状态文件和各 Bot 最新 Observation/Assignment，不取得控制锁、不启动第二个 Coordinator。
- `intent`：向宿主 Intent 队列原子写一条幂等 Intent。`--id` 省略时由 CLI 生成；调用方重试时必须复用原 ID。focus 的 `--target-key` 和 `--max-participants` 映射到 `args`，不接受任意可执行字段；回执超时表示结果未知，不能自动重放。

退出码：

| 退出码 | 含义 |
| --- | --- |
| 0 | 成功。 |
| 2 | CLI 参数或配置错误。 |
| 3 | Fleet 锁或任一角色协调所有权锁已被其他活动进程持有。 |
| 4 | 工作台、状态文件或写入目录不可用。 |
| 5 | 协调循环发生不可恢复的协议错误。 |
| 130/143 | 收到 SIGINT/SIGTERM，由系统约定产生。 |

### 8.3 宿主 Intent 文件

路径由配置文件所在目录派生：

```text
<config-dir>/<fleet-id>/intent/slot1.cmd ... slot8.cmd
<config-dir>/<fleet-id>/intent/processing/claim-<epoch>-<counter>.cmd
<config-dir>/<fleet-id>/intent/done/<id>
<config-dir>/<fleet-id>/intent/rejected/<id>
<config-dir>/<fleet-id>/intent/ledger.json
```

字段：

```ini
schema=1
id=operator_1795872400000_abcd
scope_id=squad:alpha:main
kind=focus
source=host_operator
created_ms=1795872400000
ttl_ms=10000
args_json={}
```

允许 `kind`：`spread`、`focus`、`assist`、`defend`、`regroup`、`yield`、`idle`。`stop` 继续使用每个 Bot 现有命令入口直接下发，不依赖协调器。

`args_json` 按 kind 白名单解析：

- `focus`：允许 `target_key` 字符串和 `max_participants` 正整数；空对象表示让协调器只在唯一目标可判定时选择。
- `defend`：第一阶段只允许空对象，objective 由内容包提供。
- 其他 kind：必须是空对象。

安全队列协议复用现有 Bot 邮箱的非覆盖发布思路：

1. 生产者在 `intent/` 下写唯一临时文件。
2. 依次用硬链接或等价的 `O_EXCL` 创建 `slot1..8.cmd`，绝不覆盖已有槽位；全部占用时返回队列已满。
3. Coordinator 尚未读取内容，因此先把槽位原子 rename 为不依赖 Intent ID 的 `processing/claim-<epoch>-<counter>.cmd`，取得该槽的唯一处理权，然后才打开并解析文件。
4. 解析出的 `id` 必须匹配 `^[A-Za-z0-9._-]{1,128}$`。Coordinator 对规范化字段计算 SHA-256，在原子更新的 `ledger.json` 中记录 `id/hash/status/processed_ms/receipt`；processing 状态的 `receipt=null`，写入成功后才把 Intent 应用到协调状态。
5. ledger 已有同 ID、同 hash 时不重复应用；done/rejected 条目直接按 ledger 中保存的完整 receipt 重建缺失回执，同 ID、不同 hash 拒绝 `intent_id_conflict`。
6. 接受后把 ledger 原子更新为 done，并把完整 receipt 一并保存：`ok=1`、`intent_id`、触发的最高 revision；随后用同一内容写 `done/<id>`。这只证明 Intent 进入协调状态。
7. 拒绝后把 ledger 原子更新为 rejected，并保存/写出完整 receipt：`rejected=<error_code>`。连 ID 都无法解析的 claim 使用 claim 文件名写诊断事件后删除，不构造伪 ID 回执。
8. Coordinator 重启时扫描遗留 claim：若还没有 ledger 条目，说明崩溃发生在 processing ledger 落盘前，解析出 ID 后创建 `rejected=interrupted` 条目和回执；若 ledger 为 processing，同样原子改成 interrupted；若 ledger 已是 done/rejected，则按完整 receipt 补写回执并删除 claim。任何情况都不自动重新应用 Intent。
9. ledger 与 done/rejected 共同保留 24 小时；只删除已经超过窗口的同一批记录和回执。24 小时内 ID 绝不重新开放，窗口过后幂等保证结束，调用方必须生成新 ID。ledger 损坏时暂停宿主 Intent 消费并报警，不在空 ledger 上继续写。

Intent 仲裁顺序：`owner_whisper/owner_party > host_operator > trusted_commander > content_policy > fleet_plan`。同优先级后到者只在 `created_ms` 更晚且仍在 TTL 内时覆盖；`stop/stay/follow` 本地覆盖不通过此队列。

### 8.4 未来网络 envelope（非第一阶段实现契约）

第一阶段不开放端口，但冻结以下 envelope，File Adapter 的对象可以一一映射：

```json
{
  "schema": 1,
  "message_id": "01J...",
  "type": "bot.observation",
  "sent_ms": 1795872400000,
  "fleet_id": "alpha",
  "scope_id": "squad:alpha:main",
  "bot_id": "dev/BotA",
  "payload": {}
}
```

允许类型：

- `bot.register`
- `bot.heartbeat`
- `bot.observation`
- `human.intent`
- `bot.assignment`
- `bot.assignment_ack`
- `scope.snapshot`
- `protocol.error`

未来 REST 映射：

```text
POST /v1/bots/register
PUT  /v1/bots/{bot_id}/observation
POST /v1/scopes/{scope_id}/intents
GET  /v1/bots/{bot_id}/assignments?after_revision=N&wait_ms=25000
POST /v1/bots/{bot_id}/assignment-acks
GET  /healthz
GET  /readyz
```

HTTP 响应或 `bot.assignment_ack` 只证明协议消息被服务、Agent 或 Bot 状态层接受，不证明任何游戏动作及其效果。游戏效果仍从客户端观察核对。

HTTP 语义：

| 状态 | 含义 |
| --- | --- |
| 200 | 查询或幂等更新成功。 |
| 201 | 首次注册成功。 |
| 204 | 长轮询期限内无新 Assignment。 |
| 400 | schema、字段或值非法。 |
| 401 | 未认证。 |
| 403 | bot/fleet/scope 越权。 |
| 404 | 身份或 scope 不存在。 |
| 409 | epoch/revision/成员关系冲突。 |
| 413 | 消息超过限制。 |
| 429 | 频率超限。 |
| 503 | 服务未 ready，不应重放非幂等请求。 |

网络认证以后使用每个 Local Agent 的短期凭证或 mTLS；绝不把游戏账号密码作为协调认证。

## 9. 生命周期和状态机

### 9.1 Coordinator 生命周期

```text
starting
  ├─ 配置非法 ──────────────> failed
  ├─ 锁已占用 ──────────────> refused
  └─ 获得锁、生成 epoch ────> active
active
  ├─ SIGTERM/SIGINT ────────> draining -> stopped
  └─ 不可恢复协议/写入错误 ─> failed
```

启动顺序：

1. 解析配置并验证所有路径。
2. 在配置所属 Fleet 运行目录取得非阻塞独占锁。
3. 按 `bot_id` 排序，为每个成员角色取得独占 `bot/coord-owner.lock`；任一角色已被其他 Fleet/Coordinator 占用时释放本次取得的全部锁并拒绝启动。
4. 在覆盖任何文件前读取各角色现有 `coord.conf`；可解析时把旧 `lease_until_ms + lease_reassignment_margin_ms` 纳入启动静默截止，不可解析时至少从当前时刻等待一个完整 lease 加余量。
5. 生成随机 `coordinator_epoch`，写入本次 `coord-local.conf`。
6. 读取旧服务状态仅用于诊断，不复用旧 epoch 和目标租约。
7. 首轮读取 Observation；没有新鲜 Observation 时发布 idle/yield，不猜测场景。静默截止前不分共享目标、重叠区域或拾取者角色。
8. 写 `service-state.json` 后进入循环。

### 9.2 Bot Presence

```text
unknown -> online -> suspect -> offline
              ^         |
              └─────────┘ 新鲜 Observation
```

- Observation 年龄以宿主读取到的 `state.json` 文件 `mtime_ns` 计算；payload 的秒级 `ts_ms` 只做来源合理性核对。
- `online`：文件年龄 `<= observation_stale_ms`。
- `suspect`：年龄大于 stale 且 `<= offline_ms`；保留现有区域，不分新目标。
- `offline`：年龄 `> offline_ms`；停止续租并进入待释放状态，不能在旧租约安全截止前把同一目标/拾取者角色交给其他 Bot。
- 状态文件不存在、短暂缺失、JSON 损坏、身份不匹配分别记录；单次短暂缺失先保持上一状态到 stale，持续到 offline 才按离线处理。

### 9.3 Bot Coordination 状态

```text
disabled -> waiting -> active
                |          |
                v          v
             degraded <- safety_override
                |
                v
              waiting
```

- `disabled`：配置未启用协调。
- `waiting`：无有效 Assignment 或尚未形成 Cohort。
- `active`：Assignment 已接受并影响候选/站位。
- `safety_override`：本地喝药、撤退、死亡或输入释放暂时覆盖。
- `degraded`：租约、时钟、schema 或场景身份异常；只允许安全、follow/idle 和静态区域兜底。

### 9.4 Squad 模式

| 模式 | 普通怪容量 | 行为 |
| --- | --- | --- |
| `idle` | 0 | 停手并保持安全位置。 |
| `spread` | 1 | 按区域和成本分配普通怪。 |
| `assist` | 1 | 至多一个 Bot 协助人类附近普通目标，其余外围。 |
| `focus` | N | 对一个已验证共享目标集火并分配站位。 |
| `defend` | 按威胁 | 围绕 owner/objective 分区清理进入半径的威胁。 |
| `regroup` | 0 | 回到 owner/集合点的不同编队槽。 |
| `yield` | 0 | 礼让外部玩家或等待场景恢复。 |

模式切换来源和优先级必须写事件。Intent 过期后不自动恢复更高风险模式；若没有仍有效的计划，回 `spread` 或 `idle` 由 Squad 配置决定。

## 10. Cohort：确认成员处于同一场景

### 10.1 第一阶段判定

仅 `map_id` 相同不足以证明同一频道或实例。第一阶段按以下条件形成精确 Cohort：

1. Bot 均为 `online`；
2. `map_id` 相同且非空；
3. `visible_players_complete=true`；
4. 每个候选成员都能在自己的玩家列表中看到其他成员的角色 ID或唯一名字；
5. 配置的 owner 在需要人类锚点的模式下可见，或明确允许纯 Bot Squad；
6. 连续两轮协调循环满足，避免换图瞬间误合并。

任一成员不满足时：

- 该成员退出精确 Cohort；
- 立即撤销其共享目标 Assignment；
- 可以保留只依赖本地图静态平台的个人区域建议，但不能宣称与其他 Bot 协同。

### 10.2 完整性未知

`visible_players_complete` 为 `false/null` 时，不用“列表中没看到”断言成员离场。该成员进入 `waiting`，不分精确目标；其他完整成员可以继续自己的 Cohort。

### 10.3 后续增强

队伍、频道和实例领域可用后，Cohort Key 扩展为：

```text
server + channel + party_or_instance + map_id
```

在此之前不得从 `scene_generation`、本地引用或 map ID 单独构造共同实例键。

## 11. 区域分配

区域分配是第一阶段的基础能力，即使 Shared Target Key 尚未验证也能减少扎堆。

### 11.1 区域表示

```python
Zone = {
    "platforms": tuple[int, ...],
    "x_min": float | None,
    "x_max": float | None,
    "anchor": "owner" | "objective" | None,
}
```

平台编号来自同一地图静态 `terrain.navigation`。只有 Cohort 已确认时，协调器才比较不同 Bot 上报的平台编号。

### 11.2 分配顺序

1. 从在线成员中排除 `dead`、`retreating`、`low_supply` 或世界未就绪者。
2. 收集各 Bot 最多 8 个、已经本地确认 `reachability=reachable` 的候选怪平台；`path_cost` 可为空。
3. 移除外部玩家回避区域覆盖的普通怪和区域。
4. 优先保留仍有效且不冲突的旧区域，减少抖动。
5. 按 Bot `slot`、职业和当前位置分配连续平台或 x 区间。
6. 没有可用区域的 Bot 进入 `regroup` 或 `idle`，不能自动加入其他 Bot 的目标。

建议贪心算法：

```text
for bot in bots sorted by (可选区域数升序, slot升序):
    choices = 当前可达且未分配的区域
    选择 cost 最低的区域
    若无 choices，分配 idle/regroup
```

区域成本：

```text
zone_cost =
    min_reported_path_cost_or_local_distance
  + role_penalty
  + external_player_penalty
  + overlap_penalty
  + switch_penalty
  + uncertainty_penalty
```

若某 Bot 对一个区域没有任何 `reachable` 候选且自身不在该区域，区域不可分配给它；不能仅凭地图静态连通猜测角色当前一定可达。第一阶段不实现通用最优匹配。Bot 数量为 2～6 时，稳定、可解释的贪心比复杂求解器更适合验收。

### 11.3 职业偏好

- `melee`：优先宽平台、靠近 owner 或可快速换位的区域。
- `ranged`：优先能保持最小射程且遮挡较少的区域；本地 `combat` 仍最终验证弹道近似。
- `support`：优先 owner 所在区域或相邻区域，默认不抢普通怪。
- `defender`：优先 objective/owner 两侧入口区域。

职业偏好只是成本，不是可达性证明。

## 12. 目标分配与集火

### 12.1 Shared Target Key 能力门

配置和服务状态必须显式携带：

```text
shared_target_identity=disabled|verified
```

默认 `disabled`。只有第 18 节双客户端 spike 通过并把结论写入当前能力文档后，才允许设为 `verified`。

未验证时：

- `spread` 只下发区域，不下发 `target_object_id`；
- `focus` 若要求精确单怪，返回 `shared_target_identity_unavailable`；
- 内容包可以下发 objective 区域或 BOSS 模板过滤，但 Bot 可能选择不同实例，不得报告为精确集火。

### 12.2 共同目标键

验证通过后的 v1 键：

```text
target_key = <cohort_id>:<map_id>:<object_id>
```

`template_id`、坐标和平台只用于一致性核对；若两个成员对同一 key 报告不同 `template_id`，该 key 立即进入冲突状态并停止分配。

### 12.3 候选过滤

协调器只能从 Bot 已上报为 `eligible=true` 的候选中选择。过滤顺序：

1. Cohort、地图和目标身份有效；
2. 目标仍被至少一个新鲜 Observation 看到；
3. 本地安全状态允许战斗；
4. 目标不在外部玩家回避区域；
5. 目标符合内容包/BOSS 白名单；
6. 普通怪没有被其他 Bot 的有效租约占用；
7. Bot 的分配区域允许该目标；
8. 角色本地报告路径成本或可达性不是失败。

### 12.4 成本函数

```text
cost(bot, target) =
    normalized_path_cost
  + zone_penalty
  + role_penalty
  + formation_penalty
  + external_player_penalty
  + switch_penalty
  + uncertainty_penalty
```

同分时按 `(bot.slot, target.object_id)` 稳定排序。协调器不使用随机数，保证离线重放确定性。

### 12.5 普通怪目标选择单占

```text
capacity(normal_target) = 1
```

算法：

```text
保留仍有效的旧匹配
把未分配 Bot 按候选数升序排列
逐个选择最低成本且容量未满的目标
没有目标的 Bot 保持区域、regroup 或 idle
```

新目标只有在当前目标已经持有 `target_min_dwell_ms`、成本至少改善 `target_switch_improvement`，并持续 `target_switch_stable_ms` 后才替换。目标死亡、消失、越界、安全中断或租约失效不受最短驻留和滞回限制。

### 12.6 显式集火

进入条件之一：

- owner 的有效 `focus` Intent；
- 内容包把目标模板标为 BOSS/精英；
- `defend` 策略把某威胁提升为共同目标。

精确集火要求 Shared Target Key 已验证。容量：

```text
capacity(focus_target) = 当前可战斗 Bot 数或 Intent 指定上限
```

目标选择顺序：

1. Intent 显式共同 key；
2. 内容包唯一 BOSS key；
3. owner 周围符合内容规则的唯一共同候选；
4. 否则拒绝 `ambiguous_focus_target`，不让各 Bot 各自选“最近目标”。

退出条件：

- 目标消失并被新鲜完整观察确认；
- owner 发 `spread/regroup/stop`；
- 内容阶段改变；
- 超时；
- 共享身份冲突；
- 所有可战斗成员安全中断。

## 13. 编队站位、人类和外部玩家

### 13.1 编队槽

每个 Bot 有稳定 `slot`。默认水平偏移：

```text
slot 1: -100px
slot 2: +100px
slot 3: -180px
slot 4: +180px
slot 5: -260px
slot 6: +260px
```

- `regroup/assist` 以 owner 为锚点。
- `focus` 以目标或内容 objective 为锚点；近战左右交替，远程使用更远偏移，support 靠 owner。
- 偏移只是期望点；Bot 本地必须用地形和可达性选择安全落点。
- 本地无法到达指定槽时返回 `formation_unreachable` 并等待，不盲目直走或跳下不可返回平台。

### 13.2 人类队友

- owner 是默认锚点和唯一全权限指挥者。
- `assist` 模式中，人类附近普通怪容量仍为 1；默认只派一个 Bot 协助。
- 其他 Bot 负责外围区域、另一侧防守或保持编队，不因“没有独立目标”自动扎堆。
- 不从人类位置、朝向或邻近怪推断其真实攻击目标；精确集火需要 owner Intent 或内容包唯一目标。
- 不抢 NPC 对话、机关、任务提交和关键掉落；这些由内容包显式分工。
- `trusted commander` 的命令只允许低风险白名单。

### 13.3 外部玩家分类

第一阶段：

```text
Fleet Bot 名单中的可见角色 -> managed_bot
owner/trusted_humans          -> trusted_human
其他同图玩家                  -> external_player
```

Fleet 名单不是服务端队伍证明。队伍领域就绪前，无法确认的玩家一律保守归类为 external。

### 13.4 礼让规则

- 同一 external player 连续两次新鲜 Observation 满足“与目标欧氏距离不超过 `external_player_radius`”，或“同平台且水平距离不超过该半径”后，普通怪和对应局部区域才进入控制面礼让状态；不能因为处在同一个长平台就让出整个平台。
- Bot 本地每 tick 还执行即时礼让：一旦本端看到 external player 进入当前目标半径，下一 tick 起停止继续提交由该目标产生的新攻击/技能输入并退出追踪；Coordinator 的两次观察去抖只用于重新分区，不延迟本地停手。
- `player.attack/skill` 是非指定对象的输入意图，已经开始的原生动作或范围技能可能继续并命中邻近对象。第一阶段礼让验收使用已验证的单目标/小范围攻击；范围技能必须另有实际作用范围证据，不能仅凭撤销租约宣称“没有造成伤害”。
- external player 连续 2000ms 未再被完整玩家观察看到后才解除礼让；`visible_players_complete=false/null` 不能证明其已经离开，Bot 保留最后一次本地可见时间。
- 不把 external player 的移动方向、姿态或怪物消失解释为攻击归属。
- external player 周围 `human_loot_radius` 内的掉落不可拾取；trusted human 周围也默认礼让，内容包关键物品例外必须显式配置。
- 外部玩家长期占据所有可用区域时，Squad 进入 `yield` 或 `regroup`，不自动换频道。
- 公共 BOSS 只有内容包 `public_encounter=true` 时允许忽略普通怪礼让规则；仍不拾取无法确认归属的掉落。

### 13.5 拾取分工

第一阶段不假设掉落 `object_id` 能跨客户端共同识别，也不做逐掉落租约。每个 Squad 使用稳定槽位的单拾取者：

- Squad/内容包配置 `looter_slot`，Coordinator 对该 Bot 写 `loot_allowed=1`，其他 Bot 一律为 `0`。
- 只有 `loot_allowed=1` 的 Bot 可以进入现有 `loot.select/step`；其他 Bot 本地过滤全部掉落，不需要知道拾取者选中了哪一件。
- focus/defend 可以改变 `looter_slot`，但必须等上一任 Assignment 已确认撤销，或旧 lease 到期加交接余量后才启用新拾取者。
- 拾取者 stale/offline 时不立即把拾取权交给下一 Bot；先进入无拾取者状态，经过安全交接后才选择最低可用 slot。
- 当前无法证明掉落归属时，任何人类回避半径内的掉落均由拾取者本地过滤。
- `player.loot()` 受理和掉落消失都不单独证明拾取成功；仍以背包、金币和可确认的掉落变化核对。

后续只有在共享掉落身份经过双客户端验证后，才增加逐掉落候选和租约协议。

## 14. 租约、幂等和重分配

### 14.1 租约

- 每轮 Assignment 都是完整快照，默认本地最大租约 3000ms。
- Coordinator 每 500ms reconcile，但只在语义变化或需要续租时增加 revision。
- Bot 状态常规每秒发布；`applied.revision` 用于确认已看到分配。
- 未确认不等于未执行；Coordinator 不重复创建同语义的新 Assignment，只按租约续期。
- 租约约束的是 Bot 的目标选择、追踪和后续攻击/技能输入意图，不证明服务端伤害只命中该怪；范围技能和已开始的原生动作另按第 13.4 节与真实客户端验收处理。

### 14.2 撤销与安全交接

触发以下条件时，旧租约先进入 `retiring`，停止续租并向原 Bot 发布撤销/新模式，但**不能立即把相同目标、重叠区域或拾取者角色交给其他 Bot**：

- Bot `offline`、换图或退出 Cohort；
- Bot 报告 `dead/retreating/low_supply`；
- owner `stop/spread/regroup` 改变模式；
- target identity 冲突；
- Coordinator 重启产生新 epoch；
- 向原 Bot 写新 Assignment 失败。

资源重新可分配的最早时刻：

```text
min_reuse_at = old_lease_until_ms + lease_reassignment_margin_ms
```

只有以下证据允许提前：原 Bot 用当前 `bot_session_id` 明确上报旧 Assignment `superseded/expired/completed`，并且本地已经停止提交其产生的新攻击、技能或拾取输入。状态 stale/offline、写撤销失败或回执未知都不能作为提前交接证据。

目标在完整新鲜观察中确认消失时不需要把该已消失实例重新分配；若同一 object ID 可能被新生成怪复用，必须等身份 Spike 给出失效边界，不能用消失后立即复用的假设绕过安全期限。

区域租约在 Bot suspect 时只保留到当前 lease 到期且不续期；新的重叠区域也遵守 `min_reuse_at`。

### 14.3 交接冷却

安全期限结束后，释放资源仍在 `handoff_cooldown_ms` 内不重新分给原 Bot，除非：

- 目标是 focus/BOSS；
- 没有其他可战斗 Bot；
- 原释放原因只是同一 Bot 的 Assignment 被新 revision 无缝替代。

交接冷却用于防止来回抖动，不能替代 14.2 的旧租约安全期限。

### 14.4 Intent 幂等

- 宿主 Intent 必须携带调用方提供或 CLI 生成的唯一 `id`；第 8.3 节 persistent ledger 提供 24 小时跨重启幂等窗口。
- 队伍聊天同一消息会被多个 Bot 分别观察，协调器用 `sender + normalized_kind + args + 2 秒时间桶` 形成候选去重键。
- 聊天去重只合并同 sender、同 scope、同语义的消息；不同 sender 的相同命令不合并。
- 聊天候选不是可重试的宿主请求，仅在 `CoordinatorState` 中保留最近 1000 个或 10 分钟，以先到者为准；服务重启后不会从历史聊天重放，因此不要求跨重启 ledger。

## 15. 故障处理与恢复

### 15.1 Coordinator 停止

Bot 的有效 Assignment 到期后：

1. 撤销协调器指定的精确目标，停止继续提交由该 Assignment 产生的新攻击/技能输入；已经开始的原生动作可能完成，不能把 `skill(nil)` 当成即时取消伤害；
2. 保留安全、自保、复活和输入释放；
3. 保留最近静态区域最多一个额外宽限租约，但不跨区选怪；
4. 宽限后进入 `follow owner` 或 `idle`，由 Squad 配置决定；
5. 记录 `coord/lease_expired`。

不能降级成所有 Bot 各打最近怪。

### 15.2 Bot 停止或状态损坏

- 状态超过 stale 后不分新目标；超过 offline 后停止续租并进入 retiring，等待 14.2 的安全截止后才允许其他 Bot 接手同一目标、重叠区域或拾取者角色。
- JSON 损坏、schema 不支持、身份与配置不符时只隔离该 Bot，不停止其他 Squad，但隔离不等于已经撤销其本地旧动作。
- Bot 恢复后以新鲜现场观察重新加入，不恢复旧目标；新的 `bot_session_id` 使旧 `coord.conf` 自动失效。

### 15.3 双 Coordinator

- 同宿主对 Fleet 运行目录使用 OS 文件锁，并对每个角色取得 `coord-owner.lock`；既防止同一配置启动两次，也防止两个不同 Fleet 同时写同一 Bot。
- 锁必须持有到进程退出；第二个 `run` 返回退出码 3。
- 每次启动生成新 epoch。
- epoch 是随机代次而非可排序序号。Bot 在同一 `bot_session_id` 内只接受 `issued_ms` 更新且由当前单写者覆盖到 `coord.conf` 的 epoch；一旦接受切换，不再接受此前记录的 epoch。真正的旧写者隔离依赖上述角色锁，不能只依赖 epoch 字符串。
- 文件锁只约束共享同一宿主文件系统的进程。第一阶段明确禁止两个服务副本使用不同运行目录控制同一 Bot，也不支持自动跨宿主迁移。
- 多宿主阶段需要由 Local Agent 对角色持有本地所有权锁，并由中央服务提供可持久化 fencing token；第一阶段不设计分布式选主。

### 15.4 文件写入错误

- 单个 Bot 的 `coord.conf` 写失败时，不更新该 Bot 的服务端已发布 revision；其旧 Assignment 可能仍在执行，因此相关目标、重叠区域和拾取者角色在旧安全截止前保持 retiring，其他 Bot 不能接手。
- 连续写失败记录 `adapter/write_failed` 并把该 Bot 标记 unavailable。
- Fleet 运行目录或任一所有权锁失效属于不可恢复错误，Coordinator 停止写入并退出非零。
- 读取瞬时缺文件不立即撤销内存 Assignment，等待 lease 自然到期。
- Coordinator 重启无法证明旧 Assignment 已停止；启动后的 `assignment_lease_ms + lease_reassignment_margin_ms` 内只发布 `yield/idle` 和撤销快照，不分共享目标、重叠区域或新拾取者。

### 15.5 时钟

第一阶段所有进程在同一宿主。Coordinator 有高精度宿主时钟，Lua 的 `os.time()` 只有秒级；协议因此使用墙钟与本地 tick 单调上限的双重期限。

- Coordinator 内部超时使用 `time.monotonic_ns()`。
- 写入协议的 `issued_ms` 使用 `time.time_ns()` 转毫秒；`lease_until_ms` 向上取整到整秒。
- Bot 用 `os.time()*1000` 判断墙钟期限，同时用 `context.tick.time` 限制从接受开始最多运行 `lease_duration_ms`。
- 墙钟前跳会使 Assignment 提前过期，是安全失败；墙钟后跳不能越过本地单调 deadline。
- Bot 发现墙钟相对上一采样倒退超过 1000ms 时拒绝接受新 Assignment并进入 degraded；当前 Assignment仍受本地单调 deadline 限制。
- Coordinator 重分配旧资源时额外等待 `lease_reassignment_margin_ms=1000`，覆盖 Lua 秒级量化误差。
- 多宿主阶段增加服务端接收时间、最大时钟偏差和 fencing token，不能直接沿用同宿主墙钟假设。

## 16. 安全与隐私

- 协调服务不读取或保存 `account.json`、密码、服务端配置、游戏存档和 Docker socket。
- File Adapter 按配置解析主检出 `private/workbenches/{live,dev}/NAME/bot/`，拒绝路径逃逸和符号链接逃逸。
- `live` 与 `dev` Fleet 不能混用；配置一旦指定分区，成员必须全部匹配。
- 第一阶段 `owner_name` 必填；私聊入口中 owner 为空的历史宽松行为不能用于 Fleet。
- 非 owner Intent 默认拒绝并记录来源，不把完整聊天正文写进协调状态或长期指标。
- 事件最多保留规范化命令、来源角色名、scope、时间和结果；自然语言正文如需 LLM 处理，由另一个明确授权的组件保存。
- 网络阶段每个 Local Agent 使用独立凭证；权限限定到自己的 `fleet_id` 和 Bot 列表。
- Assignment 不能包含任意文件路径、Lua 代码、命令行或可执行表达式。
- 协调服务只能生成白名单模式、数字、ID 和区域，不成为远程代码执行入口。

## 17. 可观测性

### 17.1 服务状态文件

协调服务在 Fleet 运行目录原子写 `service-state.json`：

```json
{
  "schema": 1,
  "fleet_id": "alpha",
  "coordinator_epoch": "ab12cd34ef567890ab12cd34ef567890",
  "status": "active",
  "intent_consumer": "active",
  "started_ms": 1795872300000,
  "updated_ms": 1795872400000,
  "squads": {
    "main": {
      "mode": "spread",
      "cohort_id": "cohort:ab12cd34ef567890ab12cd34ef567890:41",
      "online": 2,
      "suspect": 0,
      "offline": 0,
      "assignments": 2
    }
  },
  "last_error": null
}
```

### 17.2 事件

服务事件使用 JSONL，单文件 1MiB 轮转：

- `service/started`
- `service/stopped`
- `bot/online`
- `bot/suspect`
- `bot/offline`
- `cohort/formed`
- `cohort/dissolved`
- `intent/accepted`
- `intent/rejected`
- `assignment/issued`
- `assignment/revoked`
- `lease/expired`
- `target/conflict`
- `external/yield`
- `adapter/read_failed`
- `adapter/write_failed`
- `protocol/rejected`

事件不得逐协调循环重复；仅在状态或语义变化时写。

### 17.3 指标

第一阶段指标：

- 在线/suspect/offline Bot 数；
- Cohort 建立和解散次数；
- Assignment 发布、接受、拒绝、过期次数；
- 普通怪重复占用冲突数；
- 目标切换次数和平均持有时间；
- `spread/focus/regroup/yield` 模式时长；
- external player 礼让次数；
- 服务循环耗时和文件读写失败数；
- Coordinator 重启次数。

不以“发出 Assignment”当作击杀或任务成功；游戏效果仍由 Bot 本端事件和真实客户端观察核对。

## 18. 必须先完成的验证 Spike

### 18.1 跨客户端共同怪物身份

开发服两个 GUI 客户端进入同一频道、同一地图，连续记录同一批怪物：

- 双方 `object_id/template_id/x/y/platform`；
- 怪物移动、受击、死亡和刷新过程；
- 换图重进、换频道、任务实例；
- 同模板多怪交叉移动。

通过条件：

- 同一怪物在 Cohort 成员中具有相同稳定 `object_id`；
- 不同怪物不会在重叠生命周期中复用同一 key；
- 场景边界可以使旧 key 明确失效。

未通过：Shared Target Key 保持 disabled，第一阶段只交付区域分散和非精确 focus 区域。

### 18.2 同场景身份

验证同地图不同频道/实例的玩家可见性，确认“成员互相可见 + 完整玩家列表”能否作为第一阶段 Cohort 门槛。若玩家列表完整性不足，必须先补可靠 channel/instance/party 标识，不能放宽为 map ID。

### 18.3 文件频率和 tick 预算

两个 Bot 连续运行至少 30 分钟：

- 状态每秒发布；
- 协调器每 500ms reconcile；
- 目标变化时强制发布；
- 观察 tick 预算、`tick/slow`、磁盘写入和状态缺失。

如果强制发布导致预算或 Wine 文件 I/O 问题，优先降低变化事件的发布频率，不把网络或 Python 调用放入 Lua tick。

## 19. 代码布局与模块接口

建议交付范围：

```text
bot/
  main.lua                 # 接入协调仲裁、停止指令和 Observation 发布
  lib/
    coord.lua              # 本地身份、coord.conf、租约、过滤和降级
    world.lua              # 投影全部同图玩家和协调所需平台字段
    io.lua                 # 在 state.json 增加 coordination 投影
    combat.lua             # 暴露 stop，并消费已过滤候选
    loot.lua               # 暴露 stop，并遵守静态 looter slot
  test/
    test_coord.lua
    test_coord_combat.lua

tools/
  botfleet                 # CLI、配置、循环、文件适配器和协调器装配

cli/test/
  test_botfleet.py         # 宿主 CLI/配置/文件适配器/纯决策测试

docs/
  BOT_COORDINATION_SERVICE.md
```

Lua 模块锁定接口：

```lua
local coord = require("lib.coord")

function coord.observe(ctx, world, graph, current_target) -> coordination_projection
function coord.poll(ctx, world, now) -> assignment | nil, reason
function coord.filter_mobs(ctx, world, mobs, assignment) -> filtered_mobs, reasons
function coord.filter_drops(ctx, world, drops, assignment) -> filtered_drops, reasons
function coord.formation_goal(ctx, world, assignment) -> goal | nil, reason
function coord.applied(ctx, assignment, result, reason)
function coord.expire(ctx, reason) -> {stop_combat=boolean, stop_loot=boolean, stop_move=boolean}

function combat.stop(ctx) -> nil
function loot.stop(ctx) -> nil
```

边界：

- `observe` 从当前 `world.players/mobs` 和地形图生成第 7.2 节投影；最多规划 8 个候选，并缓存同场景平台路径结果。它不写文件，最终序列化仍由 `io.publish` 完成。
- `poll` 最多每 0.5 秒读取一次文件；无变化时复用内存对象。
- 解析和边界验证只做一次；内部函数接收已验证 assignment。
- `filter_mobs/filter_drops` 只过滤/排序，不提交动作；本地 external player 即时礼让在这里每 tick 生效。
- `formation_goal` 返回期望坐标/平台，不直接调用 `player`。
- `expire` 只返回明确的停止指令。主流程按结果调用 `combat.stop`、`loot.stop` 和已有 `move.stop`；这些函数停止继续提交相关输入并清理模块活动目标，但不声称取消已开始的原生动作。
- 协调模块不读取其他角色文件、不发聊天、不调用 CLI。

主流程接入顺序：

```text
1. io.poll_commands
2. world.observe + terrain/platform projection
3. safety / sustain
4. coord.poll
5. mode / direct-command / intent arbitration
6. coordination candidate filtering / formation
7. move / combat / loot
8. coord.observe 生成本 tick 协调投影
9. io.publish
```

宿主模块建议仍在 `tools/botfleet` 单文件中起步，只有纯决策、配置或适配器被测试和复用后再按实际需要拆模块，避免第一版预建框架。

## 20. 错误码

| 错误码 | 所有者 | 行为 |
| --- | --- | --- |
| `coord_disabled` | Bot | 不应用协调，现有单 Bot 行为按配置运行。 |
| `coord_file_missing` | Bot | 保留最近有效 Assignment 到租约结束。 |
| `coord_invalid_schema` | Bot/服务 | 拒绝整份消息。 |
| `coord_unknown_field` | Bot/服务 | 拒绝整份消息。 |
| `coord_identity_mismatch` | Bot | 拒绝，不应用其他 Bot 的分配。 |
| `coord_session_mismatch` | Bot | `bot_session_id` 与当前 tick 会话不符，拒绝旧运行遗留。 |
| `coord_scene_mismatch` | Bot | `scene_generation/map_id` 与当前场景不符，停止新输入并拒绝。 |
| `coord_epoch_stale` | Bot | 当前会话已接受更新 epoch 后又看到旧 epoch，拒绝。 |
| `coord_epoch_transition_invalid` | Bot | epoch 改变但 issued/session/单写者条件不成立。 |
| `coord_revision_stale` | Bot | 忽略已应用或更旧版本。 |
| `coord_lease_expired` | Bot | 撤销协调目标，进入 degraded/waiting。 |
| `coord_lease_retiring` | 服务 | 旧租约等待安全截止，暂不重分配资源。 |
| `coord_clock_invalid` | Bot | 不延长租约，进入 degraded。 |
| `observation_missing` | 服务 | Bot unknown/offline。 |
| `observation_stale` | 服务 | Bot suspect，不分新目标。 |
| `observation_identity_mismatch` | 服务 | 隔离该 Bot。 |
| `cohort_unconfirmed` | 服务 | 只允许个人区域/等待，不分共享目标。 |
| `players_incomplete` | 服务 | 不用列表缺失断言离场。 |
| `shared_target_identity_unavailable` | 服务 | 拒绝精确 focus。 |
| `shared_target_conflict` | 服务 | 撤销该 key 的所有租约。 |
| `ambiguous_focus_target` | 服务 | 保持原模式或回 spread，不猜目标。 |
| `target_unavailable` | Bot/服务 | 等待或重分配。 |
| `target_outside_zone` | Bot | 拒绝该目标，继续区域策略。 |
| `external_player_nearby` | Bot/服务 | 撤销普通怪/掉落候选。 |
| `formation_unreachable` | Bot | 停止站位移动并上报。 |
| `safety_override` | Bot | 暂停 Assignment，安全处理优先。 |
| `adapter_read_failed` | 服务 | 保留其他 Bot，隔离失败成员。 |
| `adapter_write_failed` | 服务 | 不宣称 revision 已发布，旧资源进入 retiring。 |
| `fleet_lock_held` | CLI | 第二个协调器拒绝启动。 |
| `bot_coord_lock_held` | CLI | 某角色已被其他 Fleet/Coordinator 占用。 |
| `intent_queue_full` | CLI | 8 个宿主 Intent 槽均被占用。 |
| `intent_id_conflict` | 服务 | 相同 ID 对应不同规范化内容。 |
| `intent_interrupted` | 服务 | 重启发现遗留 processing，结果未知且不重放。 |
| `intent_ledger_corrupt` | 服务 | 暂停宿主 Intent 消费，保留现有协调状态并报警。 |
| `loot_not_assigned` | Bot | 当前 Bot 不是活动 looter，过滤全部掉落。 |

错误必须使用稳定英文码；中文说明只用于 CLI 展示和文档。

## 21. 离线测试

### 21.1 Lua

- `coord-local.conf` 和 `coord.conf` 正常解析；缺字段、重复字段、未知字段、超长、非法数字全部拒绝。
- 本地身份或策略改变先过期旧 Assignment，Bot 不把旧 Fleet 状态迁移到新 Fleet。
- `owner_name/trusted_humans` 分类、两个礼让半径和 `degraded_mode` 只从有效 `coord-local.conf` 生效。
- epoch/revision 顺序、合法 epoch 切换和旧消息拒绝。
- `bot_session_id`、scene generation、map 和角色身份不匹配。
- 租约有效、整秒量化、墙钟前跳/后跳、单调 deadline 和过期。
- safety override 不清除自保。
- zone 平台/x 过滤。
- external/trusted human 的本地即时怪物/掉落过滤，players incomplete 不提前解除。
- focus target 只允许指定共同 key。
- looter slot 只允许一个 Bot 进入拾取逻辑。
- 协调器文件短暂缺失时保留到 lease 到期。
- 换图/scene generation 变化停止新攻击/技能输入并撤销本地目标。
- `coord.expire` 返回停止指令，`combat.stop/loot.stop` 清理持续输入但不宣称取消已开始动作。

### 21.2 Python

- INI 配置所有边界、路径逃逸、成员唯一性、looter slot 和每个角色 `config.conf owner_name` 一致性。
- Fleet 锁、逐角色所有权锁、不同 Fleet 抢同一角色和第二进程拒绝；`once` 与 `run` 互斥。
- Observation 以文件 mtime 为主的新鲜度状态机和短暂缺失窗口。
- Cohort 互见判定和完整性未知。
- 区域贪心分配稳定性；无 reachable 候选不分区域。
- 普通怪目标选择容量 1；测试只证明协调层不发布冲突租约，不把它等同于服务端命中独占。
- focus 容量 N、歧义拒绝、身份能力门。
- 滞回、最短驻留和交接冷却。
- Bot offline/写撤销失败进入 retiring，旧安全截止前不重分配；明确撤销确认允许提前。
- Coordinator 重启的静默交接窗口。
- 外部玩家两次进入去抖、2 秒退出保持和本地即时礼让。
- 宿主 Intent 多生产者抢槽、无 ID claim、队列满、24 小时 persistent ledger、同 ID 同/异 hash、processing 崩溃恢复、ledger 损坏停消费和回执超时 unknown。
- 相同 `CoordinatorState + observations + intents + now` 产生相同结果。
- 原子写失败不更新已发布 revision，相关资源保持 retiring。
- SIGTERM 正常退出不关闭 Bot。

现有离线入口继续覆盖 Python 测试；Lua 测试接入 `bot/test/run.lua`。

## 22. 真实客户端验收

### 22.1 两 Bot 普通刷怪

条件：开发服、两个独立 GUI Bot、同频道同图、至少六只普通怪、无其他玩家。

通过：

- Cohort 形成并在状态中可见；
- 两 Bot 被分到不同平台/区域；
- 连续 10 分钟没有因为无目标而主动越区扎堆；
- Shared Target Key 验证通过时，普通怪同时被两个 Bot 持有有效租约的比例低于 5%；未验证时只验区域不重叠；
- 协调服务停止后，租约过期且 Bot 不恢复成自由抢最近怪。

### 22.2 怪少于 Bot

Shared Target Key 已验证时，一只普通怪、两个或三个 Bot 只有一个 Bot 获得该目标选择租约，其余维持区域、编队或 idle。未验证时改用区域验收：只有该怪所在区域的 owner 允许狩猎，其他 Bot 不进入重叠区域；不得把区域结果报告成精确单怪租约。

### 22.3 显式集火

Shared Target Key 已验证后，owner 发出 focus Intent：

- 2 秒内发布同一目标 key 的 Assignment；
- 可战斗 Bot 接受同一 target key，向同一目标推进并提交攻击输入；实际命中另从客户端观察核对；
- 站位槽不同；
- owner 发 spread/stop 后撤销集火。

未验证时应明确拒绝精确 focus，而不是让每个 Bot 各自选择最近怪。

### 22.4 人类队友

owner 与两个 Bot 同图：

- assist 默认最多一个 Bot 靠近 owner 的普通目标；
- 另一个 Bot 维持外围或编队；
- owner regroup 后 Bot 到不同站位槽；
- 非 owner 的普通队友不能改变高风险模式。

### 22.5 外部玩家

非可信玩家进入当前刷怪区域：

- 本端第一次看到其进入当前目标 300px 后，Bot 从下一 Lua tick 起停止继续提交该目标的新攻击/技能输入；已开始动作单独记录实际效果。
- 协调服务收到连续两次新鲜 Observation 后撤销其 300px 内普通怪和局部区域，不以一次抖动重分区。
- 拾取者本端看到其进入掉落 150px 后立即过滤该掉落。
- 所有区域被占时进入 yield/regroup。
- 只有完整玩家观察连续 2000ms 未再看到该玩家，并经过下一次 reconcile 后恢复；players incomplete 不触发恢复。

### 22.6 故障

- 关闭持有目标的 Bot：5 秒内服务标记 offline、停止续租；同一目标/重叠区域只在旧 `lease_until_ms + 1000ms` 已经过期后交给其他 Bot。
- 杀死 Coordinator：Bot 不晚于本地 3000ms 单调 deadline 停止提交协调产生的新攻击输入，自保继续；其他资源在安全余量前不交接。
- 启动第二个同 Fleet Coordinator：明确返回 `fleet_lock_held`；不同 Fleet 抢同一角色返回 `bot_coord_lock_held`。
- 写入一个 Bot 的 `coord.conf` 失败：其他 Squad/Bot 继续运行，失败 Bot 不收到虚假 revision，相关资源在旧安全截止前保持 retiring。

真实客户端证据记录提交、镜像、角色、地图、命令、预期和实际结果；服务端准备不能代替客户端行为。

## 23. 第一里程碑交付范围

里程碑“Bot 协调服务：队伍协同 MVP”包含：

1. 本文设计与契约。
2. 跨客户端共同怪物身份和同场景身份 Spike。
3. `tools/botfleet` 配置、锁、文件适配器、纯协调循环和状态/事件。
4. `bot/lib/coord.lua`、Observation 扩展和 Assignment 应用。
5. Cohort、区域分配、普通怪目标选择单占、租约和安全降级。
6. 人类 assist、外部玩家礼让和单拾取者策略。
7. Shared Target Key 验证通过后的精确 focus；若验证不通过，里程碑按区域 focus 降级并明确记录能力门，不伪造交付。
8. 离线测试和两个 Bot 的开发服真实验收。
9. 操作说明、配置示例和故障诊断。

不包含：

- 多宿主网络 Agent；
- 地图级多 Squad 自动调度；
- 全局任务/经济/补给规划；
- Redis 或高可用集群；
- 队伍 HP、交易、NPC 和组队任务闭环；
- LLM 自然语言规划。

## 24. 后续演进

### M2：多 Squad 与地图级调度

- 一个服务管理多个 Squad；
- 地图区域预约和 Bot 密度；
- 外部玩家拥挤度；
- 人工批准的换地图/换频道计划。

### M3：跨宿主

- Local Agent；
- HTTPS/长轮询或 WebSocket；
- Agent 身份和限权凭证；
- 时钟偏差、网络断线和重连测试。

### M4：全局 Bot 控制面

- 空闲池、补位和职业组合；
- 任务、BOSS、练级和维护日程；
- 人类 owner 上线时动态召回伴游队；
- 可选 LLM 只生成白名单 Intent。

全局控制面只协调受管 Bot，并基于它们的有限观察构建视图；不宣称掌握全服玩家、怪物或服务器内部状态。

## 25. 开发停止条件

执行任务遇到以下情况时停止并交回维护者，不自行改变契约：

- 共同怪物身份 Spike 得到否定结果时，Spike 本身按真实结论完成并把 `shared_target_identity` 锁为 disabled；只有精确目标单占/focus 的后续任务停止，区域分配继续。
- 同场景 Cohort Spike 无法用当前玩家观察可靠确认时，Spike 按真实结论完成；所有依赖跨 Bot 同场景协调的后续任务停止，先由维护者决定补 channel/instance/party 身份还是缩小范围。
- 需要把网络、Python 调用或阻塞 I/O 放进 Lua tick；
- 需要给 Bot 容器挂 Docker socket或其他角色完整工作目录；
- 需要放宽 owner 权限、记录完整聊天正文或执行任意代码；
- 文件发布频率导致 tick 预算或客户端稳定性不满足验收；
- 真实客户端行为与区域/租约验收不符，且无法在当前任务范围内修复；
- 实现必须改本文字段、错误码、默认常量或算法边界。

## 26. 最小端到端示例

配置：

```ini
[fleet]
schema = 1
id = alpha
environment = dev
owner_name = Owner
shared_target_identity = disabled

[squad "main"]
mode = spread
content = field_hunt
looter_slot = 1
degraded_mode = follow_owner

[bot "a"]
workbench = dev/BotA
squad = main
role = melee
slot = 1

[bot "b"]
workbench = dev/BotB
squad = main
role = ranged
slot = 2
```

启动：

```bash
tools/botfleet validate private/workbenches/fleets/alpha.ini
tools/botfleet run private/workbenches/fleets/alpha.ini
```

预期：

1. BotA/BotB 各自继续运行唯一常驻 Lua 会话。
2. 服务从两个角色的 `bot/state.json` 读取 Observation。
3. 两 Bot 互见且地图一致后形成 Cohort。
4. 服务分别写入两个角色的 `bot/coord.conf`，revision 单调增加。
5. BotA/BotB 按不同区域过滤候选怪。
6. Shared Target Key 已验证时，普通怪不足只向一名 Bot 发布该目标租约；未验证时仅由对应区域 owner 狩猎，其余等待或维持编队。
7. 服务停止后 Assignment 到期，Bot 停止协调攻击，自保和输入释放保持有效。
