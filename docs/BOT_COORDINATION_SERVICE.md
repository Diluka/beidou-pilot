# Bot 协调服务：v1 同图分区协同设计

- 状态：v1 细化设计基线，尚未实现；后续迭代见第 15 节
- 日期：2026-11-29
- 适用：北斗 V17 原版 GUI 客户端、伴游机器人 Lua 包、宿主工作台
- 目标里程碑：[Bot 协调服务：队伍协同 MVP](https://github.com/Diluka/beidou-pilot/milestone/2)
- 目标读者：维护者、客户端与 Bot 开发者、后续领取任务的执行会话

本文取代 2026-11-28 的详细设计。旧版的目标租约、普通怪单占、精确集火、Cohort、人类协作、Squad 模式和内容包不在 v1；里程碑范围需要由维护者按本文同步。

## 0. 一句话结论

v1 只解决同一张地图上多个 Bot 协同刷怪不扎堆。宿主侧协调服务只把**正在请求狩猎且现场安全的 Bot**纳入分段，按 `map_id` 给它们分配互不重叠的 x 区间；Bot 先进入自己的区间，再只在区间内选怪和巡逻。成员增减、换图和协调器重启都经过“收缩/等待/激活”的安全换段屏障，避免新分配与仍可能有效的旧租约重叠。

### 0.1 本轮细化收敛的三条关键决策

1. **参与者不是配置名单里的所有在线 Bot。** 只有 `mode=hunt`、世界就绪、未死亡、未撤退、观察新鲜且身份完整的 Bot 才申请分区；`idle`、`follow`、`travel` 和维护中的 Bot 不占区域。
2. **换段不能直接扩区。** Bot 增减或边界变化时，协调器先把旧持有者收缩到旧区间与新区间的交集，让新增 Bot 保持空区间；旧租约已被确认替换或自然到期后，才发布最终新区间。
3. **分到区间不等于已经协同。** Bot 必须能从当前平台规划到区间内的可达锚点；进入后，选怪和巡逻目标都受区间约束。没有可达锚点时停手并明确报告，不在区间外自由狩猎。

文件协议、epoch/revision、租约和回执继续作为后续迭代的通讯基础；v1 仍不做共享怪物身份、精确集火、组队任务导演或通用多智能体框架。

## 1. 范围

### 1.1 v1 目标

- 同一张地图、同一支配置队伍、2～6 个正在狩猎的 Bot，各自的可用目标 x 区间不重叠。
- 多个 Bot 即使从同一点启动，也会先进入各自可达区间，再开始协调狩猎。
- 成员加入、退出、死亡、撤退、换图和协调器重启时，任何仍可能有效的旧区间都不会与新激活区间重叠。
- 协调器停止或崩溃后，Bot 在租约到期时停止协调狩猎并退回 idle，不继续无约束抢怪。
- 协调器重启、Bot 掉线/重连、换图后自动恢复分段。
- 两个开发服 GUI Bot 有可复核的真实验收，能从状态和事件证明“分配、进入、狩猎、换段、过期”各阶段。

“不扎堆”的 v1 定义是**有效狩猎区间不相交，且选怪和巡逻目标落在本区间内**，不是保证角色始终保持物理距离、位于同一平台或同一屏。路径穿越、受击位移和当前拾取逻辑可能让角色短暂进入其他区域；这些情况必须可观察，但不扩展为 v1 的物理隔离承诺。

### 1.2 v1 不做

- 目标租约、共享怪物身份、普通怪单占和精确集火。
- 队伍成员、队员 HP、队友地图、频道/实例身份和 Cohort 验证。
- 聊天 Intent、命令白名单、权限角色和仲裁。
- Squad 模式（spread/assist/focus/defend/regroup/yield）。
- 内容包、BOSS/精英策略、拾取分工和掉落礼让。
- 事件通道、共享状态、组队任务阶段/角色/屏障。
- 动态区域、平台分区、按怪物密度或职业做负载均衡。
- 目标复用余量、长期区域迁移和跨协调器迁移。
- 多宿主网络、Local Agent、Redis 或高可用。

### 1.3 后续迭代

- **v2**：平台分区和自动区域生成、事件通道、队伍成员观察、外部玩家礼让、动态均衡；共享怪物身份验证通过后再做目标租约。
- **v3**：组队任务导演，用阶段/角色/目标/屏障组织多个 Bot；届时扩展消息 `kind` 和 Lua 内容，不改本版传输。
- **全服多域**：频道/实例身份、scope 层级和地图级调度；需要先补客户端观察能力。
- **命令层**：等协调语义稳定后再加；v1 不设计聊天命令或宿主 Intent。

## 2. 术语

| 术语 | 含义 |
| --- | --- |
| Party | 一支由同一协调器配置管理的 Bot 队伍；v1 以配置名单为准，不等同服务端队伍。 |
| Coordinator | 宿主侧协调服务，读取各 Bot 观察并写分配。 |
| Observation | Bot 从本端读取并投影给协调器的事实。 |
| Desired Plan | 按当前参与者和地图边界计算出的最终分段方案。 |
| Assignment | 协调器给单个 Bot 的带版本、期限和换段阶段的 x 区间快照。 |
| Band | Assignment 的 x 区间，使用 `x_min/x_max/x_max_inclusive` 显式表达右端点是否包含；不从 band index 推导。 |
| Plan Generation | 队伍级分段代次；参与者、地图或边界变化时递增。 |
| Phase | Assignment 的换段阶段：`active`、`drain` 或 `hold`。 |
| Barrier | 从旧方案切到新方案前，等待旧区间被 replacement 回执、身份变化或保守 guard 清除的安全屏障。 |
| Epoch | 协调器进程代次，32 个小写十六进制字符（128 bit），用于拒绝旧进程遗留分配。 |
| Revision | 同一 epoch 内每个 Bot 单调递增的 Assignment 版本。 |
| Bot Runtime | 角色 GUI 容器里的常驻 Lua tick 包，是本角色动作的唯一控制者。 |

## 3. 域和身份

- 一个协调器配置对应一支队伍，`party_id` 是队伍身份；v1 没有 Fleet/Squad 层级。
- `bot_id` 使用工作台标识，例如 `dev/BotA` 或 `live/BotA`；配置里的 `[bot "a"]` 只是别名。
- `coordinator_epoch` 在每次协调器启动时随机生成，格式为 32 个小写十六进制字符。
- `plan_generation` 是队伍级单调整数；参与者集合、地图分组或规范化地图边界变化时递增。协调器重启后可从 1 重新开始，epoch 负责区分进程代次。
- `revision` 每个 Bot 独立递增；同一 epoch 内新 Assignment 必须大于已应用的 revision。
- 分组只看 `map_id`。v1 不验证频道或地图实例；同图不同频道也会被分段，这只避免配置内 Bot 使用重叠目标区间，不构成同频道或真实组队的证明。
- 配置名单只定义“允许被该协调器管理的 Bot”；实际参与者由第 6.1 节的现场资格决定，不从服务端队伍推断。

## 4. 配置

### 4.1 协调器配置

配置使用标准 INI，路径由调用方显式提供，不在角色目录中隐式发现。建议放在 `private/botfleet/<party>.ini`，运行状态放在同级的 `private/botfleet/<party>/`。

```ini
[party]
schema = 1
id = alpha
environment = dev
reconcile_interval_ms = 500
observation_stale_ms = 2500
offline_ms = 5000
join_stable_ms = 1000
assignment_lease_ms = 3000
lease_renew_before_ms = 1500
rebalance_timeout_ms = 15000
band_gap = 100

[bot "a"]
workbench = dev/BotA

[bot "b"]
workbench = dev/BotB
```

边界：

- `schema` 必须精确为 `1`。
- `id` 匹配 `^[a-z0-9][a-z0-9-]{0,31}$`，并必须等于配置文件名去掉 `.ini` 的 stem；party 状态目录和 `.lock` 因而可在完整解析前由规范化配置路径唯一确定。取得锁后重读发现 id 或内容变化时按新内容重新校验，不能沿用锁前快照。
- `environment` 为 `dev` 或 `live`；配置中的所有 `workbench` 必须属于该分区。
- `workbench` 必须是 `dev/NAME` 或 `live/NAME`，不得包含 `..`、绝对路径或额外 `/`；对应目录必须存在并包含 `bot/`。
- `workbench` 和 Bot 别名必须唯一；别名匹配 `^[a-z0-9][a-z0-9-]{0,31}$`；不允许重复 section 或重复 key。
- `reconcile_interval_ms` 取 100～5000；`assignment_lease_ms` 取 2000～10000；`observation_stale_ms` 必须小于 `offline_ms`；`lease_renew_before_ms` 必须小于 `assignment_lease_ms`。租约下限为 2 秒，用于容纳 Bot 墙钟最多 1 秒的保守精度损失。
- `join_stable_ms` 取 0～5000；新 Bot 必须在这段时间内至少出现两份同身份、同地图、同场景代次的合格观察才加入。
- `rebalance_timeout_ms` 必须大于协议最大租期 10000ms 加 1000ms 时钟保护和一个协调周期，取值上限 60000；默认 15000。超时只进入 degraded，不越过屏障强行扩区。
- `band_gap` 取 0～500 像素。
- 未知 section、未知 key、越界整数、空 Bot 名单均为配置错误，服务不启动。
- 未知的旧设计字段（owner、role、slot、content、mode、shared_target_identity、looter_slot 等）不再接受，避免把旧配置当成有效输入。
- `environment=live` 的 `run`/`once` 必须显式带 `--allow-live`；`validate` 只做静态检查。

### 4.2 Bot 本地配置

Bot 的 `/work/bot/config.conf` 新增三个键，默认值在 `bot/defaults.lua`：

```ini
coordination=1
coord_band_margin=20
coord_entry_timeout_s=30
```

- `coordination=0` 时不读协调文件，行为与当前版本一致。
- `coordination=1` 时，本地 `hunt` 必须有有效 Assignment；没有有效 Assignment 时停止狩猎并保持 idle。需要自由狩猎时由操作者显式关闭 coordination，不提供会在协调器失效后继续抢怪的隐式回退。
- `coord_band_margin` 取 0～100 像素，用于选择区间内锚点和判断已经进入分区；区间过窄时自动缩小到可用宽度的四分之一。
- `coord_entry_timeout_s` 取 5～120 秒；进入区间超时后停手并报告 `coord_band_unreachable`，只在 Assignment 语义键、场景或地形代次变化后再试，纯续租不重试。
- 配置在脚本启动时读取，v1 不支持运行中热更新。

## 5. 文件协议

### 5.1 路径和所有权

- 协调器从 `git worktree list --porcelain` 解析主检出，再解析 `private/workbenches/{dev,live}/NAME/bot/`；只读取 `state.json`，写入 `coord.conf`、`coord.lock` 和启动隔离用的同目录 `coord.previous.<epoch>`。配置和角色路径都必须落在主检出下，不接受链接 worktree 或路径逃逸。
- 协调器在 `private/botfleet/<party>/` 写 `members-state.json`、`service-state.json`、`events.jsonl` 和 `.lock`；该目录是本地运行数据，不进入 Git。`members-state.json` 是安全重启所需状态，不能把它当普通日志删除。
- 协调器不读取或修改账号、`plan.conf`、脚本目录、运行桥目录、游戏存档或 Docker socket。
- Bot 只读 `coord.conf`，忽略 `coord.previous.*`；`coord.lock` 由协调器持有，Bot 忽略。
- `coord.previous.<epoch>` 只用于阻止重启后的 Bot 再读取旧 active。Barrier 清除并写入 `assignment/cleared` 后由创建它的协调器删除；异常退出遗留文件由下次协调器在取得角色锁后清理，不作为长期历史证据。
- v1 不引入 `coord-local.conf`、Intent 队列或回执目录。

### 5.2 Observation：`state.json`

保留现有顶层字段，新增可选的 `coordination` 对象。旧 Bot 没有该对象时，协调器把它标记为不支持协调，不参与分段。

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
    "character_id": 123,
    "intent": "hunt",
    "terrain_left": -1200,
    "terrain_right": 800,
    "safety": {
      "dead": false,
      "retreating": false,
      "world_ready": true
    },
    "applied": {
      "epoch": "ab12cd34ef567890ab12cd34ef567890",
      "plan_generation": 12,
      "revision": 7,
      "phase": "active",
      "result": "positioning",
      "reason": null,
      "x_min": -1200,
      "x_max": -200,
      "x_max_inclusive": false,
      "lease_until_ms": 1795872403500
    }
  }
}
```

字段要求：

- `session_id`、`mode`、`map_id`、`scene_generation`、`x/y` 继续使用顶层现有字段，`coordination` 不重复发布。
- `character_id` 取 `context.scene.character_id`；读不到时写 `null`。
- `intent` 只允许 `hunt` 或 `other`，由当前 Bot 模式投影；它说明是否申请协调狩猎，不等于协调器已经接纳。
- `terrain_left`/`terrain_right` 取 `context.scene.terrain.navigation` 的本图左右边界；地形不可用时写 `null`，不填 0。
- `safety.dead` 是三态：角色 HP 已知时按 `hp <= 0` 投影，否则使用 `game.world.dead` 的已知值；仍未知时写 `null`。
- `safety.retreating` 表示 Bot 正在补给撤退或主动离开狩猎；本地状态已初始化后必须给布尔值。
- `safety.world_ready` 取 `game.world.ready`，未知时写 `null`。
- `applied` 是协调器的屏障回执。`epoch/plan_generation/revision/phase/x_min/x_max/x_max_inclusive/lease_until_ms` 必须来自最近接受的 Assignment；没有有效 Assignment 时可为 `null`。
- `applied.phase` 只允许 `active`、`drain`、`hold` 或 `null`。`hold` 必须对应空区间。
- `applied.result` 只允许 `active`、`positioning`、`idle`、`fallback`、`expired`、`rejected`；`reason` 使用第 11 节错误码或 `null`。`positioning` 表示已接受非空区间但尚未进入可狩猎位置，`active` 才表示本端已进入区间并按区间过滤。
- `applied` 只证明本端接受并应用了哪份快照，不证明移动、攻击或拾取在游戏内成功。
- 未知值写 JSON `null`，不能用 `0`、空字符串或空数组伪造已知事实。

发布频率：

- 常规每秒一次，沿用现有 `io.publish` 节流。
- 模式、地图、安全状态或 `applied` 的 epoch/generation/revision/phase/result 变化时强制发布一次，但同一 tick 只写一次；这是安全换段屏障的确认通道。
- 目标变化不单独强制发布，避免战斗选怪刷写文件。
- 新鲜度以宿主读取到的 `state.json` 文件 `mtime_ns` 为主，JSON 的 `ts_ms` 只有秒级精度，只用于诊断。
- 写文件继续使用临时文件加 `os.replace`；Wine 覆盖回退可能造成短暂缺失，协调器必须容忍单次缺失。

### 5.3 Assignment：`coord.conf`

协调器为每个 Bot 写一份完整快照，先写同目录临时文件，再 `os.replace`。

```ini
schema=1
party_id=alpha
bot_id=dev/BotA
coordinator_epoch=ab12cd34ef567890ab12cd34ef567890
plan_generation=12
revision=7
phase=active
bot_session_id=script-123
map_id=100020000
scene_generation=8
issued_ms=1795872400500
lease_duration_ms=3000
lease_until_ms=1795872403500
band_index=0
band_count=2
x_min=-1200
x_max=-200
x_max_inclusive=0
reason=band
```

解析规则：

- UTF-8、LF 或 CRLF；空行允许；注释、未知 key、缺 key、重复 key 一律拒绝整份快照。
- `schema` 必须为 `1`；`coordinator_epoch` 必须匹配 `^[0-9a-f]{32}$`；`plan_generation` 和 `revision` 是非负整数。
- `phase` 只允许 `active`、`drain`、`hold`。`hold` 必须满足 `x_min == x_max`；`active` 和 `drain` 可以因地图过窄得到空区间。
- `bot_session_id` 必须等于当前 `context.tick.script_id`；`map_id` 和 `scene_generation` 必须等于当前本端观察；任一不符都拒绝整份快照。
- `issued_ms`、`lease_duration_ms`、`lease_until_ms` 使用 Unix 毫秒；`lease_duration_ms` 为 2000～10000；`lease_until_ms` 必须大于 `issued_ms`。
- `band_count >= 1`，`0 <= band_index < band_count`。屏障期间仍在新计划内的 Bot 填写最终 Desired Plan 的 index/count；已退出新计划但需要接收 hold 的旧持有者沿用旧 index/count。区间字段始终以当前 phase 的实际可用区间为准。
- `x_min <= x_max`；`x_max_inclusive` 必须为 `0` 或 `1`，直接决定右端点。`x_min < x_max` 时，0 表示 `[x_min, x_max)`，1 表示 `[x_min, x_max]`；`x_min == x_max` 一律为空区间且 `x_max_inclusive=0`，Bot 保持 idle。`band_index/count` 只用于诊断，不能推导端点语义。
- `reason` 只允许 `single_bot`、`band`、`band_too_narrow`、`rebalance_drain`、`rebalance_hold`，只用于诊断，不覆盖 phase 语义。
- `party_id` 和 `bot_id` 只用于诊断；v1 不要求 Bot 用本地配置校验它们，文件按角色目录隔离。
- 所有 v1 key 必须出现；没有可空 key。

接受规则：

- 同一 epoch 内，`revision` 必须严格大于已应用的 revision，且 `plan_generation` 不能倒退；否则忽略并记录 `coord_revision_stale` 或 `coord_generation_stale`。
- 新 epoch 只在 `issued_ms` 严格晚于最近已接受快照，或旧 Assignment 已经过期时接受；切换后不再接受旧 epoch 的快照。
- 接受新快照会立即替换本地旧 Assignment；`drain` 按收缩后的区间运行，`hold` 立即停止协调狩猎。Bot 在下一次状态发布中回报新 revision，协调器用它解除 Barrier。
- Bot 接受快照时以 `wall_upper_ms = (os.time() + 1) * 1000` 作为当前墙钟的保守上界，计算 `remaining_ms = min(lease_duration_ms, lease_until_ms - wall_upper_ms)`；`remaining_ms <= 0` 时按已过期拒绝。
- 本地单调 deadline 按 `context.tick.time + remaining_ms / 1000` 计算，而不是从接受时再给完整租期。这样延迟读到的快照只会缩短寿命，不会越过协议 `lease_until_ms`。
- `wall_upper_ms >= lease_until_ms` 或本地单调 deadline 到期，任一发生即视为过期。墙钟前跳会提前过期；检测到墙钟倒退时拒绝新快照，已接受快照仍由已计算的单调 deadline 退场。
- 文件短暂缺失或新快照无效时，保留内存中最近一次有效 Assignment，直到租约到期；不能把单次缺失解释成立即 stop。

### 5.4 持久化受保护名单

`private/botfleet/<party>/members-state.json` 原子写入，保存所有**曾由本 party 发布过 Assignment、但尚未完成安全退场**的工作台：

```json
{
  "schema": 1,
  "party_id": "alpha",
  "initialized_ms": 1795872000000,
  "bots": {
    "dev/BotA": {
      "workbench": "dev/BotA",
      "ever_assigned": true,
      "last_epoch": "ab12cd34ef567890ab12cd34ef567890",
      "last_revision": 7
    }
  }
}
```

- 首次运行前用 `tools/botfleet init` 创建；`run`/`once` 缺失该文件时拒绝启动，不自动假设“从未协调过”。
- 所有 members-state 更新使用固定持久化顺序：同目录临时文件写完并 `fsync(file)`，`os.replace` 原子替换，再 `fsync(parent_directory)`；任一步失败都不发布新 Assignment、不删除历史成员并进入 fail closed。
- 新 Bot 必须先完成上述持久化顺序，之后才能给它发布第一份 Assignment。
- `run`/`once` 必须先取得 party `.lock`，再重新读取配置和 `members-state.json`，计算“当前配置名单 ∪ members-state 名单”，随后在仍持有 party 锁时取得并集的全部角色锁、隔离遗留文件并建立 startup pending。等待 party 锁前读到的配置或名单只能用于提示，不能参与安全决策。
- 因此另一个协调器在本进程等待锁期间新增/删除成员，也会在取得锁后的重读中被纳入。重启前从配置删除的 Bot 仍会被安全停手。
- Bot 从配置删除后，只有它的 hold/身份变化/guard 已清除、磁盘 `coord.conf` 已隔离且 `assignment/cleared` 已落盘，才能从 `members-state.json` 删除。
- 受保护名单里的工作台缺失、路径越界或锁不可得时 fail closed，不给其余 Bot 扩区。
- 删除整个 party 状态目录会丢失历史成员边界，属于不支持的破坏性恢复。需要重建时必须先让旧名单所有 Bot 停止脚本并等待协议最大租期，再重新 `init`；v1 不提供绕过此条件的 `--force`。

### 5.5 服务状态和事件

`private/botfleet/<party>/service-state.json` 原子写入：

```json
{
  "schema": 1,
  "party_id": "alpha",
  "coordinator_epoch": "ab12cd34ef567890ab12cd34ef567890",
  "status": "active",
  "coordination_state": "rebalancing",
  "plan_generation": 12,
  "barrier": {
    "round": 3,
    "started_ms": 1795872400000,
    "timeout_remaining_ms": 11000,
    "pending": [
      {
        "bot_id": "dev/BotB",
        "old_epoch": "9911aa22bb33cc44dd55ee66ff778899",
        "old_revision": 6,
        "replacement_revision": 8,
        "write_succeeded": true,
        "guard_remaining_ms": 2350
      }
    ]
  },
  "started_ms": 1795872300000,
  "updated_ms": 1795872400000,
  "online": 2,
  "suspect": 0,
  "offline": 0,
  "bots": {
    "dev/BotA": {
      "presence": "online",
      "eligible": true,
      "map_id": 100020000,
      "phase": "drain",
      "band_index": 0,
      "band_count": 2,
      "x_min": -1200,
      "x_max": -400,
      "x_max_inclusive": false,
      "revision": 7,
      "applied_revision": 7,
      "lease_until_ms": 1795872403500
    }
  },
  "last_error": null
}
```

`service-state.json` 在语义变化时写，并至少每秒刷新一次；`status` 读取最新快照。`coordination_state` 只允许 `steady`、`rebalancing`、`degraded`：`steady` 表示 Desired Plan 已全部激活，`rebalancing` 表示 Barrier 尚未解除，`degraded` 表示边界冲突、协议错误或换段超时，服务不会越过安全条件继续扩区。`barrier` 在非 rebalancing 时为 `null`；pending 项必须给出当前 round、replacement revision、写入是否成功和单调 guard 剩余时间，不能只报一个队伍级 deadline。

`events.jsonl` 单文件 1MiB 后轮转为 `events.1.jsonl`。事件只在状态或语义变化时写：

- `service/started`、`service/stopped`
- `bot/online`、`bot/suspect`、`bot/offline`、`bot/unsupported`
- `plan/changed`、`rebalance/started`、`rebalance/ready`、`rebalance/degraded`
- `assignment/published`：记录 epoch/generation/round/revision/phase/session/map/scene/band/lease 和 replacement guard；纯续租可合并计数，不逐轮刷日志。
- `assignment/cleared`：记录被清除的旧 revision、清除原因（`applied`、`identity_changed`、`replacement_guard`）和对应 replacement revision。
- `band/empty`、`map/bounds_unavailable`、`map/bounds_conflict`
- `adapter/read_failed`、`adapter/write_failed`

事件是安全换段的审计历史，不能只靠覆盖式 `coord.conf` 和 `service-state.json` 复原过程。纯续租在区间、phase、generation 都未变化时不逐轮记录，避免事件被续租刷满。

## 6. 协调算法

### 6.1 Presence、参与资格和分组

1. 每个协调周期读取配置内所有 Bot 的 `state.json`；文件缺失或 JSON 损坏时沿用上一份成功观察，并继续按原文件 `mtime_ns` 计算年龄。
2. Presence 只描述观察新鲜度：`online` 为 `age <= observation_stale_ms`，`suspect` 为之后到 `offline_ms`，`offline` 为超过 `offline_ms`。
3. 一份观察同时满足以下条件才是“当前合格”：
   - Presence 为 `online`，且有 `coordination.schema=1`；
   - 顶层 `mode=hunt`，`coordination.intent=hunt`；
   - `session_id`、`map_id`、`scene_generation`、`character_id` 都已知；
   - `world_ready == true`、`dead == false`、`retreating == false`；
   - `terrain_left/terrain_right` 都是有限数，且 `terrain_right > terrain_left`。
4. 新 Bot 必须连续合格 `join_stable_ms`，并至少出现两份相同 session/map/scene 身份的观察后才进入 Desired Plan；初始化中的单帧状态不会立即触发全队换段。
5. 已在当前计划中的 Bot 进入 `suspect` 时停止续租，但在到达 `offline_ms` 前不立即从 Desired Plan 移除，其他 Bot 也不扩区。它若以相同 session/map/scene 恢复新鲜，继续使用原计划，不产生无意义的换段。
6. 已在计划中的 Bot 出现明确不合格事实（离开 `hunt`、死亡、撤退、换图、换 session 或换 scene）时立即从 Desired Plan 移除；安全换段仍按第 6.3 节等待旧 Assignment 被 replacement 回执、身份变化或保守 guard 清除。
7. 没有 `coordination` 对象的 Bot 标记 `bot_unsupported`；字段为 `null` 时按不合格处理，不把未知当安全。
8. 合格 Bot 按 `map_id` 分组；不同地图独立维护 Desired Plan 和 Barrier。`plan_generation` 使用协调器进程内的队伍级全局计数，任一地图组计划变化都递增，避免 Bot 换图后在同一 epoch 收到倒退 generation。
9. 同组所有 Bot 的规范化地形边界必须一致。边界缺失或冲突时该地图组进入 `degraded`，停止续租且不发布新 active Assignment；旧 Assignment 自然到期后 Bot 回退。

### 6.2 Desired Plan 和确定性分段

同组先把每份地形边界规范化为整数像素：`left = floor(terrain_left)`、`right = ceil(terrain_right)`。所有合格观察的 `left/right` 必须相同；不一致按 `map_bounds_conflict` 失败关闭，不从某个 Bot 随意选一份继续。

组内按 `bot_id` 字典序排序，`N` 为组内 Desired Plan 的 Bot 数：

- `N = 0`：Desired Plan 为空。
- `N = 1`：该 Bot 拿到整张地图 `[left, right]`，`reason=single_bot`。
- `N >= 2`：`width = (right - left) / N`；`gap = min(band_gap, width * 0.4)`。
- 第 `i` 个 Bot 的区间：
  - `x_min = left + i * width + (i == 0 ? 0 : gap / 2)`
  - `x_max = left + (i + 1) * width - (i == N - 1 ? 0 : gap / 2)`
- 区间夹到 `[left, right]`；`x_max <= x_min` 时写空区间并记 `band_too_narrow`。
- `band_index = i`，`band_count = N`，`reason = band`（空区间为 `band_too_narrow`）。
- Desired Plan 的最后一段写 `x_max_inclusive=1`，其他段写 0；内部切点不会被两个 Bot 同时包含。

Desired Plan 只决定最终区间，不直接决定本轮是否可以发布 active：

- 参与者、排序、地图或规范化边界任一变化时，协调器的队伍级 `plan_generation` 递增；各地图组的 Assignment 使用这次全局 generation。
- 不按怪物密度、职业、当前位置或路径成本调整宽度；v1 只做等分。
- 不使用随机数；相同输入必须产生相同区间，方便离线重放。
- Bot 是否能进入某段由本端地形图和第 7.3 节的锚点算法判断；协调器不复制 Lua 的平台图。

### 6.3 安全换段、分配和续租

直接把剩余 Bot 的区间扩大，会与离线 Bot 尚未到期的旧租约重叠。v1 因此把每次计划变化分成两个阶段：

```text
steady(active plan G)
  └─ Desired Plan 变化
       -> rebalancing: 发布 drain/hold
       -> Barrier：等待旧 Assignment 被确认替换或 guard 清除
       -> 发布 active plan G+1
       -> steady
```

#### A. 进入 rebalancing

1. 协调器保存所有“仍可能有效”的旧 Assignment：内存中已成功写出的快照、角色目录现存的 `coord.conf`，以及 `state.json.coordination.applied` 报告的快照。旧快照即使墙钟看似到期，也要走本节的替换确认或保守等待，不能单凭毫秒墙钟解除 Barrier。
2. Desired Plan 变化时递增 `plan_generation` 和 `barrier_round`，但不立即给任何 Bot 新增领地。
3. 对仍在新计划里的旧持有者，原子覆盖写入 `phase=drain`，区间为 `intersection(old_band, desired_band)`。交集必须同时计算数值端点和右端点包含性：上界来自较小区间时继承该区间的 `x_max_inclusive`，上界相等时取两者逻辑与；空交集写 `x_max_inclusive=0`。因此 drain 不会因 Bot 在新计划中变成最后一段而把旧开区间端点扩大为闭区间。
4. 对新增 Bot、没有旧区间的 Bot、已退出计划的旧持有者，以及交集为空的 Bot，原子覆盖写入 `phase=hold` 和空区间。即使 Bot 当前 offline，只要有旧 session/map/scene 身份也写 hold，防止它恢复后重新读取旧 active 文件。
5. 每次成功覆盖 drain/hold 后记录 `replacement_revision`、写入时的单调时间和 `replacement_guard_until = write_monotonic + max_possible_old_lease_ms + 1000ms`。`max_possible_old_lease_ms` 取该 Bot 所有尚未确认替换快照的最大租期；历史不完整时取协议上限 10000ms。1000ms 覆盖 Bot 的秒级墙钟上界；即使旧快照恰好在覆盖前被读取，它也必须在该 guard 前由本地 deadline 退场。
6. 旧身份无法解析但角色目录可写时，把现存 `coord.conf` 原子改名为同目录 `coord.previous.<new_epoch>`，阻止 Bot 后续再读取旧 active，再以协议最大租期 `10000ms + 1000ms` 建立 guard。文件本来就缺失时同样按最大租期等待，覆盖“旧快照仅存在于 Bot 内存”的情况。角色目录不可用或旧文件无法覆盖/隔离时，pending 不能靠时间自动清除，服务进入 degraded。
7. 每份 drain/hold 都使用新 generation 和新 revision；Bot 接受后立即按收缩区间运行或停手，并在 `applied` 中回报 revision。

#### B. Barrier 解除

Barrier 中的每个旧持有者满足任一条件才可视为已清除：

- 对应 Bot 的新鲜 `applied` 已回报**当前 barrier round** 的 drain/hold epoch、generation 和 replacement revision；
- 新鲜观察证明 Bot 的 session/map/scene 身份已经变化，旧快照按协议无法再被当前 Runtime 使用；
- drain/hold 已成功覆盖旧文件，且协调器单调时钟到达该次写入的 `replacement_guard_until`。

只看到旧 `lease_until_ms` 的墙钟到期不构成解除条件；没有成功覆盖文件时也不能用 guard 代替。只有当前 round 的全部 pending 项都清除后，协调器才给 Desired Plan 的所有 Bot 发布 `phase=active` 最终区间。新增 Bot 在此之前始终 hold；扩区 Bot 在此之前只保留交集。因此任意时刻都不会出现“一个 Bot 仍持旧区间，另一个 Bot 已拿到与它重叠的新区间”。

#### C. 重入、重启和超时

- rebalancing 期间 Desired Plan 再次变化时，不复用当前 round 已收到的回执。协调器递增 generation/round，向旧持有者与最新参与者的并集全部发布新 hold，重建 pending 集合；只有这一轮 hold 被确认或超过各自 replacement guard 后，才激活最新 Desired Plan。重入时宁可全队短暂停手，也不推理多层交集的隐含状态。
- 协调器启动时把受保护名单中每个 Bot 的旧控制状态视为未知，**统一使用协议最大租期**，不能因磁盘上恰好可见一份较短快照而缩短等待。能读到旧身份时先覆盖写入新 epoch 的 hold；无法读到身份时先把现存 `coord.conf` 隔离为 `coord.previous.<new_epoch>`。无论哪种情况，startup guard 都是隔离/覆盖成功时刻加 `10000ms + 1000ms`；旧文件缺失时从 service start 起等待同样时长，覆盖只存在于 Bot 内存的旧快照。收到新 epoch hold 回执或观察到身份变化可以提前清除；文件无法隔离时不能按时间自动清除。最终 active 在全部 startup pending 清除后发布。
- 启动保守等待覆盖“旧 active 已在 Bot 内存、磁盘却已被前一个崩溃协调器覆盖”的情况，因此安全性不依赖完整恢复历史 `coord.conf` 或新鲜 `applied`。
- `rebalance_timeout_ms` 到达而 Barrier 仍未解除时进入 `degraded`，停止续租；超时不能成为强行扩区的理由。已成功写 replacement 的 pending 可继续按 guard 清除，写入失败或路径不明的 pending 必须修复后重新换段。

#### D. 稳态续租

- 每个 Bot 在内存中保存 `epoch`、`plan_generation`、`revision`、`phase`、`band`、`session_id`、`scene_generation`、`map_id`、`lease_until_ms`。
- 稳态下只有没有旧分配、快照语义变化，或剩余租约 `<= lease_renew_before_ms` 时才写新 Assignment。
- 每次成功写入都递增该 Bot 的 `revision`，并重算 `issued_ms`、`lease_until_ms`；不需要写入时跳过，避免每 500ms 刷文件。
- Bot 进入 `suspect` 后不续租，但也不触发其他 Bot 扩区；恢复新鲜则续原区间，达到 `offline_ms` 才进入安全换段。
- 写 `coord.conf` 失败时，不更新内存中的已发布 revision；旧分配按租约继续有效，下一轮重试并记录 `adapter/write_failed`。

### 6.4 纯函数边界

协调器核心做成显式的纯函数和状态对象，便于离线重放：

```python
@dataclass(frozen=True)
class Observation:
    bot_id: str
    session_id: str | None
    mode: str | None
    intent: str | None
    character_id: int | None
    map_id: int | None
    scene_generation: int | None
    terrain_left: float | None
    terrain_right: float | None
    dead: bool | None
    retreating: bool | None
    world_ready: bool | None
    received_ms: int

@dataclass(frozen=True)
class BandPlan:
    bot_id: str
    map_id: int
    band_index: int
    band_count: int
    x_min: float
    x_max: float
    x_max_inclusive: bool
    reason: str

@dataclass(frozen=True)
class BarrierPending:
    bot_id: str
    barrier_round: int
    old_epoch: str
    old_revision: int
    replacement_revision: int | None
    replacement_written: bool
    guard_duration_ms: int | None

@dataclass(frozen=True)
class TransitionPlan:
    plan_generation: int
    barrier_round: int
    phase: str
    assignments: tuple[BandPlan, ...]
    pending: tuple[BarrierPending, ...]

def eligible_participants(
    observations: Sequence[Observation],
    membership: MembershipState,
    now_ms: int,
    config: Config,
) -> tuple[Participant, ...]: ...

def plan_bands(
    participants: Sequence[Participant],
    band_gap: float,
) -> tuple[BandPlan, ...]: ...

def plan_transition(
    current: Sequence[PublishedAssignment],
    desired: Sequence[BandPlan],
    plan_generation: int,
) -> TransitionPlan: ...
```

这些函数不读文件、不睡眠、不写文件、不调用 workbench；输入相同就必须输出相同。文件适配器、mtime/presence、revision、锁和定时循环由外层处理。离线测试必须直接覆盖“旧两段 → 新一段”“旧一段 → 新两段”“成员替换”“协调器重启恢复旧租约”四类 TransitionPlan。

## 7. Bot 行为

### 7.1 模块接口

`bot/lib/coord.lua` 只做本端协调逻辑：

```lua
local coord = require("lib.coord")

function coord.enabled() -> boolean
function coord.poll(ctx, now) -> assignment | nil, reason
function coord.hunt_gate(ctx, world, graph, mover) -> "ready" | "positioning" | "idle", reason
function coord.filter_mobs(mobs) -> filtered_mobs
function coord.patrol_target(platform) -> x | nil
function coord.observe(ctx, world) -> coordination_projection
function coord.applied() -> {epoch, plan_generation, revision, phase, result, reason, x_min, x_max, x_max_inclusive, lease_until_ms}
function coord.expire(reason)
```

- `poll` 最多每 0.5 秒读一次 `coord.conf`；无变化时复用内存对象。接受新 revision 后设置一次 `force_publish`，让 Barrier 尽快收到回执。
- `hunt_gate` 是协调模块唯一可以驱动 mover 的入口；它只负责进入区间和保持区间资格，不选怪、不攻击、不拾取。
- `filter_mobs` 只过滤，不提交动作；`x` 缺失的怪在启用区间时一律排除。右端点是否包含只看 Assignment 的 `x_max_inclusive`，不看 band index。
- `patrol_target` 先求内缩区间与平台可站立范围的交集；交集非空时返回“区间中心夹到交集”的 x，否则返回 `nil`。hunt 用它同时筛选平台和完成到点，路径本身可以经过其他区间。
- 协调模块不读取其他角色文件、不发聊天、不调用 CLI、不访问网络。

### 7.2 模式仲裁和 Assignment phase

协调只约束本地已经进入 `hunt` 的路径：

- `coordination=0` 时不读 `coord.conf`，行为与当前版本一致。
- 本地安全、自保、死亡处理和显式 `stop`/`stay`/`follow`/`travel` 优先于协调；这些模式不需要 Assignment，也不因 Assignment 缺失被改写成 hunt。
- `coordination=1`、本地模式为 `hunt` 且没有有效 Assignment 时，停止攻击、狩猎巡逻和协调移动，保留安全、自保和喝药；`applied.result=fallback`。自由狩猎必须由操作者先把 `coordination` 关闭并重启脚本。
- `phase=hold` 或空区间：立即释放攻击和狩猎 mover，`applied.result=idle`。
- `phase=drain`：把收缩后的区间当作当前有效区间；若角色或当前目标已在交集外，先释放目标，再按第 7.3 节重新进入交集。
- `phase=active`：进入区间后才允许选怪和巡逻。
- 地图、场景代次或会话变化时，当前 Assignment 立即失效，进入回退；协调器在下一轮按新身份重新分段。

### 7.3 进入区间和区间内巡逻

有效非空 Assignment 不直接等于 active。`hunt_gate` 每 tick 按下面顺序工作：

1. 计算内缩区间。左右各保留 `coord_band_margin`；若区间不足两倍 margin，则把 margin 缩到区间宽度的四分之一。
2. 角色 x 已在内缩区间，且当前平台与原始区间有水平交集时，返回 `ready`，`applied.result=active`。
3. 否则进入 `positioning`：释放攻击、拾取和旧 patrol。对每个平台先求 `usable_x = inner_band ∩ platform_walkable_x`；交集为空的平台不是候选。
4. 候选锚点为 `clamp(inner_band.center, usable_x.left, usable_x.right)`，因此必定位于区间和平台可站立范围的交集内；从当前平台调用现有 `terrain.plan`，排除不可达候选。同平台的零边路径仍要追加一段有界 walk 到锚点。
5. 候选按路径总代价（含最后同平台 walk）、距区间中心距离、平台 index 依次排序，选择第一个；用现有 mover 执行路径，路径可以穿过其他区间，但最终目的地必须在 `usable_x` 内。
6. 到达锚点后重新观察实际位置，只有第 2 条成立才开始狩猎。动作受理、到达目标平台或 mover done 都不能代替实际 x 到点。
7. 全部候选不可达，或定位持续超过 `coord_entry_timeout_s`，停止输入，写 `applied.result=idle/reason=coord_band_unreachable`。重试键只包含 `epoch/plan_generation/phase/x_min/x_max/x_max_inclusive/session/map/scene/terrain_generation`；纯续租只改变 revision 和期限，不触发重试。语义键、场景代次或地形图变化后才重新规划。

进入区间后：

- `combat.select` 只接收 `filter_mobs` 后的怪；目标 x 缺失或移出区间时下一 tick 释放攻击并重新选怪。
- `hunt.step` 只把 `patrol_target(platform)` 非空的平台加入 patrol order；到达目标平台后还要完成同平台 walk 到返回的 x，实际 x 进入区间才算本次 patrol 到达。没有可见怪时仍只在本区间的可达点间巡逻，不再全图随机走动。
- 远程攻击按怪物当前 x 判断；角色可在本区间边缘攻击另一平台，但不能选择区间外目标。
- 当前掉落选择和拾取逻辑不按区间过滤，v1 不做掉落所有权或拾取分工；因此拾取可能造成短暂跨区移动，事件与验收不把它解释为战斗区间失效。
- 目标或怪移动越过区间边界时，v1 不保证它从未被两个 Bot 先后攻击，只保证同一时刻各 Bot 的可选目标区间不重叠。

### 7.4 状态与事件

- `applied` 在每个 `state.json` 发布中更新；Assignment 或 positioning 状态变化时强制发布一次。
- Bot 记录 `coord/assignment`（epoch/generation/revision/phase/session/map/scene/band/lease、是否语义变化）、`coord/positioning`（候选平台、锚点、结果）、`coord/active`、`coord/expired` 和 `coord/band_unreachable`。纯续租只更新 applied 快照，不重复写语义不变的 assignment 事件。
- 防御事件 `coord/out_of_band` 包含 Assignment 身份、目标 x、角色 x 和当前 hunt action；正常运行时不应出现。
- `applied.result=active` 只表示本端已进入区间并启用过滤，不证明本次攻击命中或怪物由该 Bot 击杀。

### 7.5 主流程接入顺序

```text
1. io.poll_commands
2. world.observe + terrain/platform projection
3. safety / sustain
4. coord.poll
5. 本地命令和模式仲裁
6. hunt 模式调用 coord.hunt_gate
   ├─ positioning：本 tick 只执行进入区间
   ├─ idle/fallback：释放狩猎动作并停止
   └─ ready：继续区间过滤
7. filter_mobs + patrol_target -> move / combat / loot
8. coord.observe 生成 coordination 投影
9. io.publish
```

`io.publish` 增加一个可选参数接收 coordination 投影，不改变公开 tick Lua API。协调模块必须在现有 hunt 选择怪物和 `hunt.step` 生成 patrol order 之前介入；只在战斗调用后补一层检查无法阻止全图巡逻。

## 8. 生命周期和故障

### 8.1 协调器启动和停止

```text
starting
  ├─ 配置/路径非法 ───────> failed
  ├─ 锁已被占用 ─────────> refused
  └─ 取得协调器锁和全部角色锁，生成 epoch
       ├─ 没有可能有效的旧区间 -> active/steady
       └─ 存在旧区间或信息不完整 -> active/rebalancing|degraded
active
  ├─ SIGINT/SIGTERM ─────> stopped
  └─ 不可恢复错误 ───────> failed
```

- 启动顺序：可先预解析配置用于快速报错；随后取得 `<state-dir>/.lock`，在锁内重新读取配置与 members-state、计算受保护并集、校验全部工作台路径，再按 `bot_id` 排序取得全部角色 `bot/coord.lock`，生成 epoch、隔离遗留文件、为每个不确定 Bot 写新 epoch hold 或建立统一 11 秒 startup guard。只有全部 startup pending 清除，或首次初始化能证明受保护名单从未发布过 Assignment，才写第一轮 active。
- 任一角色锁被其他进程持有，释放本次取得的全部锁并退出 3。
- `run` 在前台持续运行，不自行 daemonize；收到 SIGINT/SIGTERM 时写 `service/stopped` 并退出，不关闭 Bot 客户端。
- `once` 执行一轮状态转移后释放锁退出；写出的快照在配置的 `assignment_lease_ms` 内有效。它适合诊断 steady 续租或启动 drain/hold，不承诺单次调用完成多轮 Barrier。
- `status` 只读 `service-state.json`、各 Bot 的 `state.json` 和 `coord.conf`，不取得控制锁。

### 8.2 协调器崩溃或重启

- 协调器停止后，续租中断；Bot 在本地租约到期后进入 `expired`/回退。
- 重启生成新 epoch；新进程不假设磁盘 `coord.conf` 或新鲜 `applied` 能完整代表 Bot 内存，按第 6.3 节为受保护名单内每个 Bot 写 hold 或建立统一协议上限 startup guard。
- 新 epoch hold 可以逐个替换旧 epoch；最终 active 必须等 hold 回执、身份变化或对应保守 guard 清除全部 pending 后再发，避免 Bot 接收新 epoch 的速度不同导致交叉。
- 两个协调器抢同一支队伍或同一个工作台时，由协调器锁和角色锁拒绝，第二个进程返回退出码 3。

### 8.3 Bot 掉线、死亡和换图

- 状态进入 `suspect` 后停止续租但不扩区；达到 `offline_ms` 才生成移除该 Bot 的 Desired Plan，并经过 Barrier 后让其他 Bot 扩区。
- Bot 死亡、撤退或离开 hunt 时立即从 Desired Plan 移除；其他 Bot 先保持旧区间或收缩交集，旧持有者 Assignment 被 replacement 回执、身份变化或保守 guard 清除后才扩区。
- Bot 复活或重新进入 hunt 后按 `join_stable_ms` 作为新增参与者；旧成员先 drain，新成员先 hold，Barrier 解除后再一起 active。
- Bot 换图后旧 Assignment 因 `map_id/scene_generation` 不符被拒绝；旧地图组和新地图组分别维护换段状态。
- Bot 脚本重启后 `bot_session_id` 变化，旧 `coord.conf` 被拒绝；协调器把新 session 当作待稳定的新参与者。

### 8.4 时钟和文件故障

- 协调器内部超时使用 `time.monotonic_ns()`；协议时间使用宿主墙钟毫秒。
- Bot 的 `os.time()` 只有秒级精度，接受时用下一秒边界作为墙钟上界，只把剩余租期转换成本地单调 deadline；延迟接收不会获得完整新租期。
- 协调器 Barrier 不以旧 `lease_until_ms` 单独解除，而以 replacement 回执或“成功覆盖/隔离时刻 + 旧快照租期（未知时取协议最大 10000ms）+ 1000ms”的单调 guard 解除。
- 墙钟倒退超过 1000ms 时，Bot 不延长租约，拒绝接受新快照并记录 `coord_clock_invalid`；已接受分配的本地 deadline 仍然控制退场。
- 协调器写 `coord.conf` 失败时保留旧分配，记录事件，下一轮重试；不把未写成功的新 revision 当作已发布。
- 单次文件缺失或 JSON 损坏按 transient 处理，沿用上一轮观察；持续到 `offline_ms` 才按离线处理。

## 9. CLI

新增独立 `tools/botfleet`，不把多角色协调塞进 `tools/botctl`。

```bash
tools/botfleet validate private/botfleet/alpha.ini
tools/botfleet init     private/botfleet/alpha.ini
tools/botfleet plan     private/botfleet/alpha.ini
tools/botfleet once     private/botfleet/alpha.ini
tools/botfleet run      private/botfleet/alpha.ini
tools/botfleet status   private/botfleet/alpha.ini
tools/botfleet run      private/botfleet/alpha.ini --allow-live
```

- `validate`：只解析配置并检查工作台目录边界，不启动客户端、不写文件、不取得锁。
- `init`：首次为 party 创建 `members-state.json`。它先取得 party 锁，再在锁内重新读取配置并取得当前配置角色锁；要求这些角色没有可接受的 `coord.conf`、没有 applied active/drain/hold，才按临时文件 fsync → replace → 父目录 fsync 的顺序写空历史名单。已有 members-state 时拒绝重复初始化。它不启动客户端、不发布 Assignment。
- `plan`：只读一轮观察和 members-state，输出 protected roster、presence、参与资格、Desired Plan 和是否需要 Barrier；不取得角色锁、不写 Assignment。
- `once`：取得与 `run` 相同的锁，只执行一次协调状态转移。稳态时可续租；需要换段时最多写 drain/hold 并返回 `rebalance_pending`，不会在同一调用中跨过 Barrier 激活新区间。
- `run`：前台持续运行；SIGINT/SIGTERM 写停止事件并退出，不关闭 Bot。
- `status`：只读状态文件和分配，不取得控制锁。
- `environment=live` 的 `run`/`once` 必须带 `--allow-live`；缺失时退出 2。`init` 只建立本地受保护名单，不发布 Assignment，不需要该 flag。
- v1 没有 `intent` 子命令。

退出码：

| 退出码 | 含义 |
| --- | --- |
| 0 | 成功；`once` 写入 drain/hold 并返回 `rebalance_pending` 也属于成功。 |
| 2 | CLI 参数或配置错误。 |
| 3 | 协调器锁或某个角色锁已被占用。 |
| 4 | 工作台、状态文件或写入目录不可用。 |
| 5 | 协调循环的不可恢复协议错误。 |
| 130/143 | 收到 SIGINT/SIGTERM，由系统约定产生。 |

## 10. 代码布局

```text
bot/
  main.lua                 # 接入 poll/hunt_gate/filter/patrol_target/observe
  lib/
    coord.lua              # 快照解析、租约、进入区间、过滤、投影
  test/
    test_coord.lua

tools/
  botfleet                 # CLI、配置、文件适配器、presence、分段和循环

cli/test/
  test_botfleet.py         # 通过 SourceFileLoader 加载 tools/botfleet

docs/
  BOT_COORDINATION_SERVICE.md
```

- `tools/botfleet` 先保持单文件，纯函数和 I/O 分层；只有被测试和复用后再拆模块。
- `cli/test/test_botfleet.py` 沿用 `cli/test/test_botctl.py` 的加载方式，不要求把工具放进 Python 包。
- `bot/test/test_coord.lua` 接入现有 `bot/test/run.lua`。

## 11. 错误码

Bot 侧：

| 错误码 | 行为 |
| --- | --- |
| `coord_disabled` | 未启用协调，行为不变。 |
| `coord_file_missing` | 保留最近有效 Assignment 到租约结束，到期后回退。 |
| `coord_invalid` | 整份快照格式非法；保留旧 Assignment 到租约结束。 |
| `coord_session_mismatch` | `bot_session_id` 不符，拒绝旧运行遗留。 |
| `coord_scene_mismatch` | 场景代次不符，拒绝并进入回退。 |
| `coord_map_mismatch` | 地图不符，拒绝并进入回退。 |
| `coord_revision_stale` | 忽略旧 revision。 |
| `coord_generation_stale` | 同一 epoch 下 plan generation 倒退，拒绝快照。 |
| `coord_rebalance_hold` | 接受 hold 空区间，停止协调狩猎并等待 Barrier。 |
| `coord_band_unreachable` | 非空区间没有可达锚点或进入超时；跨纯续租保持停手，等待语义键、场景或地形代次变化。 |
| `coord_lease_expired` | 撤销区间，进入回退。 |
| `coord_clock_invalid` | 不延长租约，拒绝新快照；保留已接受分配至本地 deadline。 |

服务侧：

| 错误码 | 行为 |
| --- | --- |
| `observation_missing` | 无状态文件，Bot 不参与分段。 |
| `observation_stale` | 超过新鲜度；现有成员不续租，新成员不加入。 |
| `join_unstable` | 合格观察尚未满足 join_stable 条件，不加入 Desired Plan。 |
| `bot_ineligible` | 非 hunt、死亡、撤退、身份或安全字段不完整，不参与分段。 |
| `bot_unsupported` | 无 `coordination` 对象，不参与分段。 |
| `map_bounds_unavailable` | 缺地图边界，地图组进入 degraded。 |
| `map_bounds_conflict` | 组内规范化边界不一致，地图组进入 degraded，不选第一份继续。 |
| `band_too_narrow` | 区间为空，Bot 保持 idle。 |
| `rebalance_pending` | drain/hold 已发布，Barrier 尚未解除。 |
| `rebalance_timeout` | Barrier 超时，进入 degraded；已成功 replacement 的项可等 guard，写入/隔离失败项必须修复，不强行扩区。 |
| `coordinator_lock_held` | 第二个协调器拒绝启动。 |
| `bot_lock_held` | 某个角色已被其他协调器占用。 |
| `adapter_read_failed` | 保留上一轮观察，记录事件。 |
| `adapter_write_failed` | 不宣称新 revision 已发布。 |
| `roster_state_missing` | `run`/`once` 缺少 members-state，拒绝启动并提示先 init。 |
| `protected_bot_unavailable` | 历史成员工作台缺失、越界或无法锁定，fail closed。 |
| `config_invalid` | 配置错误，退出 2。 |
| `live_requires_allow` | live 配置缺少 `--allow-live`，退出 2。 |

错误码使用稳定英文；中文说明只用于 CLI 展示和文档。

## 12. 离线测试

Lua（`bot/test/test_coord.lua`）：

- `coord.conf` 正常解析；缺 key、重复 key、未知 key、非法数字、非法 epoch/revision/band 全部拒绝。
- `bot_session_id`、`scene_generation`、`map_id` 不匹配。
- 同 epoch 旧 revision 和倒退 generation 忽略；新 epoch 在 `issued_ms` 更新或旧租约过期后接受。
- `active/drain/hold` 语义、hold 必须空区间、接受新 revision 后强制发布一次 applied 回执。
- 秒边界和延迟读取：`wall_upper_ms`、剩余租期、本地 deadline；任何接受时刻都不能把快照寿命延长到协议 lease 之后。
- 墙钟前跳/后跳、文件缺失保留旧分配、新快照非法保留旧分配。
- `x_max_inclusive` 显式端点语义；`x` 缺失的怪排除；空区间进入 idle；不从 band index 推导闭合端点。
- `coordination=0` 不读文件；`coordination=1` 无有效分配时停止狩猎并报告 fallback。
- `follow`/`stop`/`travel` 不受区间过滤；只有本地 hunt 进入协调 gate。
- 从区间外定位到可达锚点；锚点必须来自 inner band 与 platform walkable range 的交集；候选排序、路径不可达和进入超时。
- `coord_band_unreachable` 跨纯续租 revision 保持停手；只有语义键、scene 或 terrain generation 变化才重试。
- hunt patrol 只选择区间内 patrol x；到达平台后完成最后同平台 walk；路径允许穿越其他区间；目标移出区间后释放。
- `applied` 的 phase/result/reason 投影。
- 不读其他角色文件、不发网络请求。

Python（`cli/test/test_botfleet.py`）：

- 配置 schema、未知 key、重复 Bot、workbench 格式、分区不匹配、整数边界、live 缺 flag、路径逃逸和符号链接。
- `init` 建立 members-state、重复 init 拒绝、run 缺 roster 拒绝；临时文件 fsync、replace、父目录 fsync 任一步失败都不能给新 Bot 发 Assignment。
- 进程 B 等待 party 锁期间，进程 A 新增成员并发布 Assignment；B 取得锁后必须重读名单并保护该成员。
- 重启前从配置删除 Bot 时，protected roster 仍含旧 Bot；取得旧角色锁并完成 hold/guard 后才删历史成员。
- 协调器锁、当前配置与历史成员逐角色锁、第二个进程拒绝；`once` 与 `run` 互斥。
- presence 状态机：mtime 年龄、单次缺失沿用、online/suspect/offline；suspect 不续租但不触发扩区。
- 新成员 join_stable；已在计划成员的显式 ineligible 立即退出；按 `map_id` 分组。
- 分段公式：`N=0/1/2/3`、等分、gap、空区间、内部半开/末段闭合；相同输入产生相同输出。
- 地图边界缺失/冲突 fail closed，不按第一个 Bot 继续。
- TransitionPlan：一段变两段、两段变一段、成员替换、死亡/撤退、换图、rebalancing 中再次变化。
- drain 只取旧/新区间交集，并保留交集端点包含性；覆盖 `band_gap=0`、末段身份变化和端点怪物。新增/退出 Bot hold；只有 applied、identity change 或成功 replacement 的单调 guard 才清除 pending，不能只看旧 lease 墙钟。
- rebalancing 中计划再次变化时递增 round、全员 hold 并重建 pending；旧 round 的回执不能清除新 round。
- 协调器重启不依赖完整历史恢复：能写则全员新 epoch hold，不能证明时等待 `assignment_lease_ms + 1000ms` startup guard。
- revision 递增、续租阈值、写失败不能启动 guard、rebalance 超时进入 degraded。
- `service-state.json` 的 steady/rebalancing/degraded、逐 Bot Barrier 明细和事件轮转。
- `assignment/published` 与 `assignment/cleared` 事件可离线重放，并证明每次 active 前 pending 已清空。
- CLI `plan`、`once` 的单步语义、退出码和 `--allow-live`。
- 不涉及目标租约、共享怪物身份和 Intent。

现有离线入口继续覆盖 Python 测试：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest discover -s cli/test -t cli -v
```

## 13. 真实客户端验收

### 13.1 两 Bot 从同一点进入各自区域

条件：开发服、两个独立 GUI Bot、同一张有多平台且两侧都有怪的地图、`coordination=1`、协调器运行。两个 Bot 先站在同一侧，再发送 hunt。

通过：

- 新成员稳定后，`service-state.json` 先显示 hold/drain（如需要），随后进入 `steady`，两个 active 区间不重叠且 `band_count=2`。
- 两个 Bot 都先出现 `applied.result=positioning` 或已在本区间，30 秒内进入 `active`；`coord/positioning` 能给出所选平台和锚点。
- 每个 Bot 的已选怪 x 和 patrol 目标平台都落在自己的区间；没有 `coord/out_of_band`。
- 两个 Bot 都持续有狩猎行为，不是一方因没有看到远端怪而长期 idle。
- 连续 10 分钟没有因观察抖动反复改变 plan generation；角色可因路径或拾取短暂穿越，但狩猎目标区间始终不重叠。

### 13.2 协调器停止与重启

- 杀掉协调器后一个 `assignment_lease_ms` 加一次 poll 间隔内，两个 Bot 停止协调狩猎，`applied.result=fallback`、`reason=coord_lease_expired`。
- 在旧租约尚未到期时重启协调器，服务先进入 startup rebalancing；新 epoch 的 drain/hold 被逐个确认，最终 active 只在旧区间全部解除后发布。
- 用协调器 `assignment/published`、`assignment/cleared` 与两个 Bot 的 `coord/assignment` 事件重放全过程；覆盖式 `service-state.json`/`applied` 只作现场快照。重放结果中每个 active 发布前当前 round 的 pending 都已清空。

### 13.3 Bot 增减和安全换段

- 先在协调器运行中关闭一个 Bot，再停止协调器并从配置删除该 Bot；重启后 members-state 仍把它列入受保护名单，另一个 Bot 在旧租约仍可能有效期间保持旧区间，`coordination_state=rebalancing`。
- 被关闭者的 pending 被 replacement guard 清除后，剩余 Bot 才收到覆盖全图的 active Assignment；该时刻不得早于旧租约的安全上界。
- 重新打开第二个 Bot 后，它先满足 join_stable 并收到 hold；原 Bot 收到 drain 小区间并回报 applied；Barrier 解除后两者同时进入两段 active。
- 把一个 Bot 从 hunt 切到 follow、触发撤退或死亡，重复验证相同流程；显式不合格不等待 offline_ms 才开始换段。
- 汇总并重放双方 `coord/assignment` 与协调器 `assignment/published`/`assignment/cleared` 事件，证明不存在某个旧区间仍可能有效时另一个 Bot 已拿到重叠扩区；单个时刻的 `coord.conf` 或 `applied` 快照不能单独作为证明。

### 13.4 换图

- 两个 Bot 一起换到另一张地图后，旧 Assignment 因 `map_id/scene_generation` 不符立即失效；新地图观察满足 join_stable 后重新生成计划。
- 两个 Bot 在新地图重新执行 hold/drain/active 和 positioning，不复用旧地图锚点、patrol 或 blocked edge。
- 旧地图 `coord.conf` 不会跨图生效。

### 13.5 失败关闭

- 人为让一个 Bot 的 `terrain_left/right` 与另一个冲突，地图组进入 `degraded`，不选第一份边界继续分段；现有租约到期后两个 Bot 回退。
- 人为让一个区间与所有可达平台不相交，对应 Bot 在 `coord_entry_timeout_s` 内停手并报告 `coord_band_unreachable`，不会回到区间外自由狩猎。
- `once` 遇到需要换段时只写 drain/hold 并报告 `rebalance_pending`，不会单次调用直接跨过 Barrier。
- 删除或损坏 `members-state.json` 后，`run` fail closed 并报告 `roster_state_missing`；不会把当前配置误当完整历史名单。

真实客户端证据记录提交、镜像、角色、地图、命令、预期和实际结果，并在事件轮转前保存本次协调器与 Bot 事件切片；服务端准备不能代替客户端行为。原始证据留在所属开发工作台。

## 14. 已知缺口和假设

- **怪物观察覆盖范围**：Bot 会先进入本区间，并在本区间平台间巡逻；这降低“只看到视野内怪物”的影响，但不证明场景领域覆盖全图。到达区间后仍长期看不到怪时会等待/巡逻，不跨区抢目标。
- **没有频道/实例身份**：只按 `map_id` 分组。同图不同频道也会被分段，这不会制造目标区间重叠，但不能证明同一个频道或队伍。
- **没有队伍成员观察**：队伍是配置名单，不是服务端队伍。
- **没有共享怪物身份**：v1 不承诺同一只怪从未被两个 Bot 先后攻击；怪越过边界或攻击动作已经开始时，另一方可能补刀。
- **物理距离**：分段只保证可选战斗目标和 patrol 目的地区间不相交；gap 减少贴身，但路径、受击和拾取仍可能让角色靠近。
- **路径穿越**：Bot 可以为了进入自己的区间或到达本区间平台而穿过另一段，v1 不限制路径，只限制目的地和选怪。
- **换段延迟**：安全 Barrier 通常等待 applied 回执；回执缺失时最多牺牲一个租约周期、1000ms 秒级时钟保护和轮询延迟。重入换段会让全队 hold，短暂闲置是明确取舍。
- **墙钟**：`issued_ms` 依赖同一宿主的墙钟；明显回拨可能让新 epoch 晚一个租约生效。单调 deadline 仍然保证退场，Barrier 不以墙钟异常为由强行激活。
- **单宿主**：`flock` 只约束同一宿主的进程；v1 不支持跨宿主。
- **均衡**：按合格参与者数量等分，不按怪物密度或职业调整；某个区间没有怪时该 Bot 会巡逻或 idle。
- **Bot 配置**：`coordination=1` 由角色本地配置开启；v1 不支持运行中热更新。

## 15. 演进

- **v2**：平台分区或自动区域、按密度均衡、事件通道、队伍成员观察、外部玩家礼让。共享怪物身份验证通过后，再加目标租约和精确集火；验证不通过时只保留区域结果。
- **v3**：组队任务导演。消息增加 `kind` 和 `type`，例如 `directive{scenario, stage, role, objective}`、`event{seq, type}`、`shared_state{stage, roles, barrier}`；Bot 的 Lua 内容按 `scenario/stage/role` 实现行为，未知 `kind` 忽略并回执。传输层和文件路径不变。
- **全服多域**：补频道/实例身份（原生观察已有 `world_id`/`channel`，tick Lua 尚未暴露）、scope 层级和地图级调度；协调器从“队伍分区”扩展到“地图/频道资源预约”。
- **命令层**：等协调语义稳定后再加，作为独立消息类型；v1 不设计聊天命令或宿主 Intent。

## 16. 相关文档

- [文档索引](README.md)
- [伴游机器人设计与路线](COMPANION_BOT.md)
- [客户端能力边界](CLIENT_LIMITATIONS.md)
- [Tick Lua API](LUA_TICK_API.md)
- [工作台指南](../workbenches/README.md)
