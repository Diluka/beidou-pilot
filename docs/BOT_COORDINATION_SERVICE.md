# Bot 协调服务：v1 可选分区附件设计

- 状态：v1 细化设计基线，尚未实现；后续迭代见第 15 节
- 日期：2026-11-29
- 适用：北斗 V17 原版 GUI 客户端、伴游机器人 Lua 包、宿主工作台
- 目标里程碑：[Bot 协调服务：队伍协同 MVP](https://github.com/Diluka/beidou-pilot/milestone/2)
- 目标读者：维护者、客户端与 Bot 开发者、后续领取任务的执行会话

本文取代 2026-11-28 的详细设计。旧版的目标租约、普通怪单占、精确集火、Cohort、人类协作、Squad 模式和内容包不在 v1；里程碑范围需要由维护者按本文同步。

## 0. 一句话结论

Bot 本身始终可以独立运行，协调器只是可选附件。没有协调器或 Assignment 失效时，Bot 按现有逻辑自由 `hunt`；协调器在线时，通过“认领 hold → 分区 active”的显式握手，把当前可观察且申请协同的 Bot 临时组成协调会话，再按 `map_id` 分配互不重叠的 x 区间。区间不重叠只承诺于有效协调会话内，独立运行阶段允许多个 Bot 自由选择同一片区域。

### 0.1 本轮细化收敛的三条关键决策

1. **协调器不再是 Bot 的运行前提。** `coordination=auto` 时，没有有效 Assignment 就执行原有自由狩猎；`hold/drain/active` 暂时接管 hunt，`release` 立即交还控制。
2. **接管必须显式认领。** 协调器启动、重启或准备接纳新 Bot 时，先给当前候选者发布 `hold`；只有所有候选者回报当前 epoch/revision，证明已经停止自由狩猎，才发布互不重叠的 active 区间。超时不会强行接管，Bot 在 hold 租约结束后自动恢复独立运行。
3. **协调保证有明确边界。** 会话内的成员变更继续使用 drain/hold Barrier；任一成员失联或 Barrier 超时会结束该地图组的旧会话，优先 release 并停止续租，让全部成员回到独立运行。后续新会话只覆盖当时可观察且完成 claim 的候选者，不把已残缺的旧会话继续标成安全。

文件协议、epoch/revision、租约和回执继续作为后续迭代的通讯基础；v1 仍不做共享怪物身份、精确集火、组队任务导演或通用多智能体框架。

## 1. 范围

### 1.1 v1 目标

- 单个 Bot 在协调器未安装、未启动、崩溃或 Assignment 过期时，仍能按现有逻辑独立狩猎。
- 同一张地图、同一支配置队伍、2～6 个已被当前协调会话认领的 Bot，各自的可用目标 x 区间不重叠。
- 多个 Bot 即使从同一点启动，也会先接受 hold、进入各自可达区间，再开始协调狩猎。
- 协调器启动、重启和新成员加入都必须先取得当前 epoch 的 hold 回执，不能用等待时间代替 Bot 的接管确认。
- 会话内的安全成员变化使用 drain/hold Barrier；成员失联或换段超时则结束整组协调，优先 release，未收到 release 的 Bot 由租约到期兜底恢复独立运行。
- 两个开发服 GUI Bot 有可复核的真实验收，能观察“独立运行、认领、分区、脱离、恢复独立运行、重新认领”各阶段。

“不扎堆”的 v1 定义是：当地图组处于 `steady` 协调会话时，**参与者的有效狩猎区间不相交，且选怪和巡逻目标落在本区间内**。协调器缺失、会话正在认领/脱离、Assignment 已过期，或某个 Bot 不属于当前会话时，不提供多 Bot 避让保证。即使在 steady，会话也不保证角色始终保持物理距离、位于同一平台或同一屏。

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
| Standalone | Bot 没有有效 Assignment 时的默认状态；沿用现有 hunt 逻辑独立运行。 |
| Coordination Session | 当前 coordinator epoch 在某个地图组内已显式认领的一组 Bot；只有该会话内承诺分区不重叠。 |
| Desired Plan | 按当前候选者和地图边界计算出的最终分段方案。 |
| Assignment | 协调器给单个 Bot 的带版本、期限和换段阶段的 x 区间快照。 |
| Band | Assignment 的 x 区间，使用 `x_min/x_max/x_max_inclusive` 显式表达右端点是否包含；不从 band index 推导。 |
| Plan Generation | 队伍级分段代次；参与者、地图或边界变化时递增。 |
| Phase | Assignment 的阶段：`active`、`drain`、`hold` 或一次性撤销用的 `release`。 |
| Claim Barrier | 从 Standalone 接入协调会话前，等待所有候选 Bot 显式应用当前 epoch hold 的认领屏障。 |
| Rebalance Barrier | 协调会话内部切换方案时，等待旧区间被当前 round 的 drain/hold/release 回执、本地 tombstone 或 session/map/scene 失配清除的换段屏障。 |
| Epoch | 协调器进程代次，32 个小写十六进制字符（128 bit），用于拒绝旧进程遗留分配。 |
| Revision | 同一 epoch 内每个 Bot 单调递增的 Assignment 版本。 |
| Bot Runtime | 角色 GUI 容器里的常驻 Lua tick 包，是本角色动作的唯一控制者。 |

## 3. 域和身份

- 一个协调器配置对应一支队伍，`party_id` 是队伍身份；v1 没有 Fleet/Squad 层级。
- `bot_id` 使用工作台标识，例如 `dev/BotA` 或 `live/BotA`；配置里的 `[bot "a"]` 只是别名。
- `coordinator_epoch` 在每次协调器启动时随机生成，格式为 32 个小写十六进制字符。
- `plan_generation` 是队伍级单调整数；参与者集合、地图分组或规范化地图边界变化时递增。协调器重启后可从 1 重新开始，epoch 负责区分进程代次。
- `revision` 每个 Bot 独立递增；协调器新 Assignment 必须大于本端最高 published revision，Bot 只接受大于 Runtime 高水位的 revision。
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
assignment_lease_ms = 8000
lease_renew_before_ms = 4000
claim_timeout_ms = 2500
rebalance_timeout_ms = 2500
attach_retry_base_ms = 10000
attach_retry_max_ms = 120000
attach_retry_limit = 3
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
- `reconcile_interval_ms` 取 100～5000；`assignment_lease_ms` 取 3000～10000；`observation_stale_ms` 必须小于 `offline_ms`；`lease_renew_before_ms` 必须小于 `assignment_lease_ms`。
- 固定协议预算为 Bot 读取 `coord.conf` 最多 500ms、强制状态发布/宿主可见最多 1000ms、Bot 秒级墙钟保护 1000ms。配置必须满足 `2 * reconcile_interval_ms + 500 + 1000 + 1000 <= lease_renew_before_ms`：一个协调周期覆盖“刚错过阈值”后的检测延迟，另一个覆盖回执读取；否则配置直接拒绝。
- `join_stable_ms` 取 0～5000；新 Bot 必须在这段时间内至少出现两份同身份、同地图、同场景代次的合格观察才加入。
- `claim_timeout_ms` 和 `rebalance_timeout_ms` 取 2000～8000，且至少为 `reconcile_interval_ms + 500 + 1000`；同时满足 `timeout + lease_renew_before_ms + 1000 <= assignment_lease_ms`。一轮 Barrier 不跨 hold/drain 租约续期，最后的 active 写入和回执使用预留余量。
- `attach_retry_base_ms` 取 5000～60000，`attach_retry_max_ms` 取 base～600000，`attach_retry_limit` 取 1～10。相同候选身份集合连续认领失败时按 `min(base * 2^(failures-1), max)` 退避；达到 limit 后进入 `attach_suspended`，不再自动发布 hold。只有候选 Bot 集合或 session 身份连续稳定 `max(join_stable_ms, 1000ms)` 后发生变化、或操作者以 `run/once --retry-attach` 显式重试，才清除失败预算；单帧 mode/session 抖动不清零。
- `band_gap` 取 0～500 像素。
- 未知 section、未知 key、越界整数、跨字段时间预算不成立、空 Bot 名单均为配置错误，服务不启动。
- 未知的旧设计字段（owner、role、slot、content、mode、shared_target_identity、looter_slot 等）不再接受，避免把旧配置当成有效输入。
- `environment=live` 的 `run`/`once` 必须显式带 `--allow-live`；`validate` 只做静态检查。

### 4.2 Bot 本地配置

本节是协调服务尚未实现的**设计预留**，不属于当前公开配置契约：`bot/defaults.lua` 当前不包含下列键，实现该服务时才登记，并同步 `bot/README.md`、`docs/PHASE1.md` 与 `bot/legacy/test/test_config_contract.lua`。当前 T6 只预留 `config.conf` 的 `domain_channel` 通道开关（见 `docs/BOT_FRAMEWORK.md` §8），它不是协调服务配置。以下是协调服务实现时的键名与取值草案：

```ini
coordination=auto
coord_band_margin=20
coord_entry_timeout_s=30
```

- `coordination=auto` 是设计默认值：Bot 始终可以独立运行；存在有效 Assignment 时临时进入协调行为，没有文件、快照非法或租约到期时恢复现有自由 hunt。
- `coordination=off` 完全忽略 `coord.conf`，不发布协调申请，用于明确禁止该 Bot 被附件接管。
- 只接受 `auto` 或 `off`；v1 不提供“协调器缺失就 idle”的 required 模式。协调器是增强附件，不是 Bot 的可用性依赖。
- `coord_band_margin` 取 0～100 像素，用于选择区间内锚点和判断已经进入分区；区间过窄时自动缩小到可用宽度的四分之一。
- `coord_entry_timeout_s` 取 5～120 秒；进入区间超时后报告 `coord_band_unreachable` 并拒绝该 Assignment。协调约束立即撤销，Bot 下一 tick 回到 Standalone；同一语义键不重复尝试，直到 Assignment、场景或地形代次变化。
- 设计上配置在脚本启动时读取，v1 不支持运行中热更新；当前版本没有读取这些键。

## 5. 文件协议

### 5.1 路径和所有权

- 协调器从 `git worktree list --porcelain` 解析主检出，再解析 `private/workbenches/{dev,live}/NAME/bot/`；只读取 `state.json`，写入 `coord.conf` 和 `coord.lock`。配置和角色路径都必须落在主检出下，不接受链接 worktree 或路径逃逸。
- 协调器在 `private/botfleet/<party>/` 写 `attach-state.json`、`service-state.json`、`events.jsonl` 和 `.lock`。这些文件只属于可选附件，不是 Bot 启动或自由 hunt 的前提；其中 `attach-state.json` 用于避免协调器进程崩溃后丢失认领熔断预算。
- 协调器不读取或修改账号、`plan.conf`、脚本目录、运行桥目录、游戏存档或 Docker socket。
- Bot 只读自己的 `coord.conf`；文件不存在、损坏或过期都不会阻止 Standalone。`coord.lock` 由协调器持有，Bot 忽略。
- v1 不引入持久化成员名单、`coord-local.conf`、Intent 队列或回执目录。协调器重启后重新认领当前可观察候选者，不恢复一个强制控制域。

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
    "policy": "auto",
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
      "lease_until_ms": 1795872408500
    }
  }
}
```

字段要求：

- `session_id`、`mode`、`map_id`、`scene_generation`、`x/y` 继续使用顶层现有字段，`coordination` 不重复发布。
- `policy` 取本地配置，只允许 `auto` 或 `off`。`off` 的 Bot 不进入候选集合，但仍可发布对象供状态诊断。
- `character_id` 取 `context.scene.character_id`；读不到时写 `null`。
- `intent` 只允许 `hunt` 或 `other`，由当前 Bot 模式投影；它说明是否愿意被协调器临时认领，不等于协调器已经接纳。
- `terrain_left`/`terrain_right` 取 `context.scene.terrain.navigation` 的本图左右边界；地形不可用时写 `null`，不填 0。
- `safety.dead` 是三态：角色 HP 已知时按 `hp <= 0` 投影，否则使用 `game.world.dead` 的已知值；仍未知时写 `null`。
- `safety.retreating` 表示 Bot 正在补给撤退或主动离开狩猎；本地状态已初始化后必须给布尔值。
- `safety.world_ready` 取 `game.world.ready`，未知时写 `null`。
- `applied` 是协调器的屏障回执。`epoch/plan_generation/revision/phase/x_min/x_max/x_max_inclusive/lease_until_ms` 必须来自最近接受的 Assignment；没有有效 Assignment 时可为 `null`。
- `applied.phase` 只允许 `active`、`drain`、`hold`、`release` 或 `null`。`hold/release` 必须对应空区间；`release` 的 `result` 为 `standalone`。
- `applied.result` 只允许 `standalone`、`active`、`positioning`、`hold`、`expired`、`rejected`；`reason` 使用第 11 节错误码或 `null`。`standalone` 表示当前没有协调约束，Bot 正按现有 hunt 逻辑运行；`positioning` 表示已接受非空区间但尚未进入可狩猎位置。
- 从未接受 Assignment 时，`applied` 的身份、区间和期限字段为 `null`，`result=standalone`、`reason=coord_absent`。租约到期时先强制发布一次 `result=expired`；下一 tick 变为 `standalone/reason=coord_lease_expired`，但继续保留最后 epoch/generation/revision/phase/reason 终态投影。release、local-mode tombstone、安全 tombstone 和 unreachable 也持续保留其终态投影，直到接受更高 revision 或 script session 结束，不能被下一次普通 Standalone 发布覆盖。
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
lease_duration_ms=8000
lease_until_ms=1795872408500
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
- `phase` 只允许 `active`、`drain`、`hold`、`release`。`hold/release` 必须满足 `x_min == x_max`；`active` 和 `drain` 可以因地图过窄得到空区间。`release` 是一次性撤销，不在租约内维持等待。
- `bot_session_id` 必须等于当前 `context.tick.script_id`；`map_id` 和 `scene_generation` 必须等于当前本端观察；任一不符都拒绝整份快照。
- `issued_ms`、`lease_duration_ms`、`lease_until_ms` 使用 Unix 毫秒；`lease_duration_ms` 为 3000～10000；`lease_until_ms` 必须大于 `issued_ms`。
- `band_count >= 1`，`0 <= band_index < band_count`。屏障期间仍在新计划内的 Bot 填写最终 Desired Plan 的 index/count；已退出新计划但需要接收 hold 的旧持有者沿用旧 index/count。区间字段始终以当前 phase 的实际可用区间为准。
- `x_min <= x_max`；`x_max_inclusive` 必须为 `0` 或 `1`，直接决定右端点。`x_min < x_max` 时，0 表示 `[x_min, x_max)`，1 表示 `[x_min, x_max]`；`x_min == x_max` 一律为空区间且 `x_max_inclusive=0`；hold/空 active/drain 在租约内保持等待，release 则立即恢复 Standalone。`band_index/count` 只用于诊断，不能推导端点语义。
- `reason` 只允许 `band`、`band_too_narrow`、`claim_hold`、`rebalance_drain`、`rebalance_hold`、`detach`，只用于诊断，不覆盖 phase 语义。
- `party_id` 和 `bot_id` 只用于诊断；v1 不要求 Bot 用本地配置校验它们，文件按角色目录隔离。
- 所有 v1 key 必须出现；没有可空 key。

接受规则：

- Runtime 保存 `last_accepted_epoch/revision/generation/issued_ms` 高水位；即使 Assignment 已过期、release、生效失败或本地模式离开 hunt，也不清除这些值。
- 同一 epoch 内，`revision` 必须严格大于高水位 revision，且 `plan_generation` 不能倒退；否则忽略并记录 `coord_revision_stale` 或 `coord_generation_stale`。因此磁盘中同一份旧 `coord.conf` 不会在每个租期后反复接管 Bot。
- 新 epoch 只在 `issued_ms` 严格晚于最近已接受快照，或旧 Assignment 已经过期时接受；切换后不再接受旧 epoch 的快照。
- 接受新快照会立即替换本地旧 Assignment；`drain` 按收缩后的区间运行，`hold` 立即释放自由狩猎目标和 patrol，进入临时等待。Bot 在下一次状态发布中回报新 revision，协调器用它解除 Claim/Rebalance Barrier。
- 接受 `release` 时立即调用 `coord.expire("coord_released")`，撤销区间、协调目标和 mover，强制发布该 revision 的 `phase=release/result=standalone`；下一 tick 执行自由 hunt。release 不需要等自身租约到期。
- Bot 接受快照时以 `wall_upper_ms = (os.time() + 1) * 1000` 作为当前墙钟的保守上界，计算 `remaining_ms = min(lease_duration_ms, lease_until_ms - wall_upper_ms)`；`remaining_ms <= 0` 时按已过期拒绝。
- 本地单调 deadline 按 `context.tick.time + remaining_ms / 1000` 计算，而不是从接受时再给完整租期。这样延迟读到的快照只会缩短寿命，不会越过协议 `lease_until_ms`。
- `wall_upper_ms >= lease_until_ms` 或本地单调 deadline 到期，任一发生即视为过期。墙钟前跳会提前过期；检测到墙钟倒退时拒绝新快照，已接受快照仍由已计算的单调 deadline 退场。
- 文件短暂缺失或新快照无效时，保留内存中最近一次有效 Assignment，直到租约到期；租约到期后清除区间、目标和协调 mover，下一 tick 进入 Standalone。单次缺失不会立即打断仍有效的协调会话。

### 5.4 认领熔断状态

`private/botfleet/<party>/attach-state.json` 保存跨协调器进程的失败预算：

```json
{
  "schema": 1,
  "party_id": "alpha",
  "groups": {
    "100020000": {
      "candidate_fingerprint": "sha256:8e2f...",
      "attach_failures": 3,
      "next_attach_ms": null,
      "suspended": true,
      "last_reason": "claim_timeout",
      "updated_ms": 1795872400000
    }
  }
}
```

- 第一次运行时，在发布任何 hold 前创建空状态；之后每次取得 party `.lock` 都先恢复失败次数、退避和 suspended 状态，普通崩溃或服务管理器自动拉起不能清零。
- 失败、成功认领、候选身份指纹稳定变化和显式重试都要更新该文件。写入顺序为同目录临时文件、`fsync(file)`、`os.replace`、`fsync(parent_directory)`；持久化失败时不再发起 claim，服务进入 `attach_suspended`，Bot 保持 Standalone。
- 已存在 party 状态目录但文件缺失、schema 不符或损坏时，不把它当零失败预算；服务显示 `attach_state_invalid`，等待 `--retry-attach` 明确重置。整个 party 状态目录不存在视为第一次运行，可创建空状态。
- 删除整个 party 状态目录会显式重置附件的退避/熔断历史，可能触发新一轮 claim，但不会影响 Bot 独立运行或旧 Assignment 的本地高水位。

### 5.5 服务状态和事件

`private/botfleet/<party>/service-state.json` 原子写入：

```json
{
  "schema": 1,
  "party_id": "alpha",
  "coordinator_epoch": "ab12cd34ef567890ab12cd34ef567890",
  "status": "active",
  "coordination_state": "attaching",
  "plan_generation": 12,
  "barrier": {
    "kind": "claim",
    "round": 3,
    "started_ms": 1795872400000,
    "timeout_remaining_ms": 2500,
    "pending": [
      {
        "bot_id": "dev/BotB",
        "expected_revision": 8,
        "ack_required": true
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
      "candidate": true,
      "claimed": true,
      "map_id": 100020000,
      "phase": "hold",
      "band_index": 0,
      "band_count": 2,
      "x_min": 0,
      "x_max": 0,
      "x_max_inclusive": false,
      "revision": 7,
      "applied_revision": 7,
      "lease_until_ms": 1795872408500
    }
  },
  "last_error": null
}
```

`service-state.json` 在语义变化时写，并至少每秒刷新一次；`status` 读取最新快照。`coordination_state` 允许 `standby`、`attaching`、`activating`、`steady`、`rebalancing`、`detaching`、`attach_suspended`、`degraded`：`standby` 表示当前没有协调会话；`attaching` 等待 claim hold；`activating` 已写 active 并等待所有 Bot 应用；`steady` 表示最终分区已被全部参与者接受；`rebalancing` 表示会话内换段；`detaching` 表示正在 release 或等待旧租约解除；`attach_suspended` 表示相同候选集合连续失败且不会自动打断 Bot；`degraded` 表示配置、路径或适配器错误。`barrier` 在 attaching/activating/rebalancing 时存在，pending 项给出 barrier kind、round、预期 revision 和是否必须显式回执。standby/suspended 还要公开候选身份指纹、`attach_failures`、`next_attach_ms` 和 suspension reason。

`events.jsonl` 单文件 1MiB 后轮转为 `events.1.jsonl`。事件只在状态或语义变化时写：

- `service/started`、`service/stopped`
- `bot/online`、`bot/suspect`、`bot/offline`、`bot/unsupported`、`bot/coord_off`
- `session/attach_started`、`session/activating`、`session/attached`、`session/detaching`、`session/detached`、`session/attach_failed`、`session/attach_suspended`
- `plan/changed`、`rebalance/started`、`rebalance/ready`、`rebalance/aborted`
- `assignment/published`：记录 epoch/generation/round/revision/phase/session/map/scene/band/lease；纯续租可合并计数，不逐轮刷日志。
- `assignment/cleared`：记录旧 revision、清除原因（`applied`、`identity_changed`、`local_tombstone`、`release`、`session_detached`）和当前 Barrier 期望的 revision。
- `band/empty`、`map/bounds_unavailable`、`map/bounds_conflict`
- `adapter/read_failed`、`adapter/write_failed`

事件用于区分 Standalone、认领、稳态、换段和脱离，不能只靠覆盖式 `coord.conf` 和 `service-state.json` 复原过程。纯续租在区间、phase、generation 都未变化时不逐轮记录，避免事件被续租刷满。

## 6. 协调算法

### 6.1 Presence、参与资格和分组

1. 每个协调周期读取配置内所有 Bot 的 `state.json`；文件缺失或 JSON 损坏时沿用上一份成功观察，并继续按原文件 `mtime_ns` 计算年龄。
2. Presence 只描述观察新鲜度：`online` 为 `age <= observation_stale_ms`，`suspect` 为之后到 `offline_ms`，`offline` 为超过 `offline_ms`。
3. 一份观察同时满足以下条件才是“当前候选者”：
   - Presence 为 `online`，且有 `coordination.schema=1`、`coordination.policy=auto`；
   - 顶层 `mode=hunt`，`coordination.intent=hunt`；
   - `session_id`、`map_id`、`scene_generation`、`character_id` 都已知；
   - `world_ready == true`、`dead == false`、`retreating == false`；
   - `terrain_left/terrain_right` 都是有限数，且 `terrain_right > terrain_left`。
4. 新候选者必须连续合格 `join_stable_ms`，并至少出现两份相同 session/map/scene 身份的观察后才进入 Claim Barrier；初始化中的单帧状态不会让协调器打断自由狩猎。
5. 候选者只有回报当前 epoch 的 claim hold revision 后才成为“已认领参与者”。等待回执期间该地图组不发布 active；认领超时后 release 已 hold 的 Bot，进入 `detaching`，并累计该候选身份集合的退避/熔断预算。
6. steady 会话中的参与者进入 `suspect`、状态文件持续不可读或 Assignment 写入失败时，协调器结束整个地图组会话并停止给该组所有 Bot 续租；不保留一部分分区 Bot 与可能已恢复 Standalone 的失联 Bot 并行运行。
7. 参与者切换 `follow/stay/travel`、死亡或撤退时，Bot 必须先 tombstone 当前 applied Assignment 并在 `applied` 回报；若协调器已发布更高 revision，还要用更高 release 覆盖并取得回执。session/map/scene 变化则由协议字段直接使旧快照失配。协调器只有拿到这些证据，才可按第 6.3 节换段。
8. 没有 `coordination` 对象的 Bot 标记 `bot_unsupported`；`policy=off` 标记 `bot_coord_off`。两者都不属于协调会话，仍可独立运行。
9. 候选者按 `map_id` 分组；不同地图独立维护协调会话、Desired Plan 和 Barrier。`plan_generation` 使用协调器进程内的队伍级全局计数。
10. 同组候选者的规范化地形边界必须一致。边界缺失或冲突时不发起认领；已有会话则进入 `detaching`，停止续租，让 Bot 回到 Standalone。

### 6.2 Desired Plan 和确定性分段

同组先把每份地形边界规范化为整数像素：`left = floor(terrain_left)`、`right = ceil(terrain_right)`。所有候选观察的 `left/right` 必须相同；不一致按 `map_bounds_conflict` 拒绝认领，已有会话进入 detaching，不从某个 Bot 随意选一份继续。

组内按 `bot_id` 字典序排序，`N` 为组内 Desired Plan 的 Bot 数：

- `N = 0` 或 `N = 1`：Desired Plan 为空，不发起协调会话；单个 Bot 继续 Standalone，没有必要为整图狩猎增加一次接管。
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

### 6.3 认领、换段、脱离和续租

协调器不能假设候选 Bot 已经停下自由狩猎。只有同图至少两个稳定候选者时才尝试接管；地图组先经过 Claim Barrier，成功后才形成 Coordination Session：

```text
standalone
  └─ 协调器发现稳定候选者
       -> attaching: 全员 claim hold
       -> activating: 发布 active 并等待应用回执
       -> steady
       └─ 连续失败超预算 -> attach_suspended

steady
  ├─ 可安全处理的成员变化 -> rebalancing -> activating -> steady
  └─ 失联、写入失败或超时 -> detaching -> release/lease expiry -> standalone
```

#### A. Claim Barrier：从独立运行接入

1. 协调器启动、重启，或一个没有有效会话的地图组出现稳定候选者时，递增 `plan_generation` 和 `barrier_round`。
2. 协调器给本轮全部候选者写 `phase=hold`、空区间、`reason=claim_hold`。Bot 接受后立即释放自由狩猎目标和 patrol，并强制发布 applied 回执。
3. 只有新鲜 `applied` 精确回报当前 epoch、generation 和 revision，才算该候选者已被认领。旧 epoch 回执、租约等待、文件覆盖成功和墙钟到期都不能代替认领确认。
4. 全部候选者在 `claim_timeout_ms` 内回执后，协调器在同一协调周期发布 active Desired Plan；配置校验为这一步预留 `lease_renew_before_ms` 和 1000ms 时钟余量。active 按角色逐个写入也安全，因为其他成员仍处于有效 hold 或同一份互不重叠的计划。
5. active 文件全部写成功后状态进入 `activating`，Barrier 改为等待每个 Bot 回报对应 active revision，`result` 可以是 `positioning` 或 `active`。全部回执后才进入 `steady`；文件写成功本身不能把服务状态提前标成 steady。activating 使用本轮剩余的 `lease_renew_before_ms` 预算，超时或任一 Bot 报告 rejected/standalone 时整组 detaching。
6. 任一候选者 hold 写入失败、身份变化、退出 hunt 或 claim 超时，整轮认领失败。协调器尽力 release 已 hold 的 Bot，并按第 C 节脱离。
7. 认领失败按稳定候选身份指纹（排序后的 `bot_id/session_id/map_id/scene_generation`）累计次数并指数退避；达到 `attach_retry_limit` 后进入 `attach_suspended`，不再自动写 hold。候选集合或 session 变化必须连续稳定 `max(join_stable_ms, 1000ms)` 才建立新的失败预算；单帧 mode/session 抖动沿用旧预算。只有 `run/once --retry-attach` 才是显式重试；普通重启恢复持久化预算。
8. 新 coordinator epoch 必须重新执行 Claim Barrier。旧 active Assignment 即使仍有效，也不能直接成为新进程的参与者证明。

#### B. Rebalance Barrier：会话内安全换段

1. 只有当前会话仍完整可观察，且新计划仍有至少两个参与者时才原地换段。新候选者加入可以启动换段；旧成员离开 hunt、死亡或撤退时，必须先观察到它对当前 revision 的本地 tombstone 回执。新计划只剩一个 Bot 时直接 detaching，让它恢复 Standalone。
2. 启动 Rebalance 前，每个参与者最近新鲜 `applied` 所确认的 active Assignment，其保守剩余租期都必须至少为 `rebalance_timeout_ms + 1000ms`。只写到文件但尚未回执的续租不能计入预算。不满足时直接 release/detach；待全员 Standalone 后再对最新候选集合执行 Claim Barrier。
3. 对仍在新计划里的旧参与者发布 `phase=drain`，区间为 `intersection(old_band, desired_band)`。交集同时保留数值端点和 `x_max_inclusive`；空交集改为 hold。
4. 新候选者先收到 hold；它的回执证明已经从 Standalone 停手。旧成员本地 tombstone 后，协调器先比较该 revision 与本端记录的最高 published revision；若磁盘可能还有更高的在途快照，必须写一个高于最高 published 的 release fence，并等待该 release 回执，不能直接扩区。
5. 当前 round 的每个参与者满足以下任一条件才可清除 pending：精确回报本轮 drain/hold/release revision；session/map/scene 身份变化使所有旧快照协议失配；或新鲜 tombstone 回报的 revision 不小于协调器最高 published revision。仅观察到 mode/dead/retreating 字段变化，或只 tombstone 较旧的 applied revision，都不足以扩区。
6. Assignment 租约到期不是换段成功条件，因为 `coordination=auto` 的 Bot 到期后会恢复自由狩猎。无法取得明确回执或协议失配事实时必须放弃整组会话，不能给其他 Bot 扩区。
7. 全部 pending 在 `rebalance_timeout_ms` 内清除后，协调器在同一周期发布最终 active 计划，并进入 `activating` 等待 active revision 回执。
8. rebalancing 期间计划再次变化时，不能只重置 timeout。协调器先对“当前参与者与最新候选者并集”逐个检查最近 applied Assignment 的保守剩余租期，重新满足第 2 项预算后，才递增 generation/round、发布新 hold 并建立新 pending；任一 Bot 余量不足或尚无可证明 applied 时立即 release/detach。连续重入不能靠刷新队伍级 deadline 跨过某个 Bot 的本地租期。

#### C. Detach：协调失败时恢复独立运行

- 任一 steady 参与者进入 suspect、状态持续不可读、Assignment 写入失败、Claim/Rebalance Barrier 超时或地图边界冲突时，协调器把整个地图组标记为 `detaching`，停止续租该组所有旧 Assignment。
- 协调器尽力给身份仍新鲜且角色目录可写的参与者发布 `phase=release/reason=detach`；这些 Bot 读到后立即恢复 Standalone。release 写入失败或 Bot 不可达时，旧 Assignment 继续到原 deadline，随后自动解除。协调器不会写“继续停手”的永久文件。
- detaching 从发布第一份 release 或决定停止续租时开始，协调会话的不重叠保证立即结束；release 接收和旧租约到期可能发生在不同 tick，之后各 Bot 均可自由狩猎。
- 所有已观察 Bot 回报本轮 release 的 `standalone`、报告 `expired`，或对应旧租约上界已经过去后，状态转为 `standby`；满足 backoff 后可对当时可观察的候选者发起新的 Claim Barrier。仍离线、状态陈旧、配置外或 policy=off 的 Bot 属于 Standalone 外部者，不纳入新会话的不重叠保证。

#### D. 稳态续租

- 每个 Bot 分别跟踪 `published_revision/lease_until_ms` 与最近新鲜 `applied_revision/lease_until_ms`；协调器的安全预算只使用 applied 值。
- 稳态下只有快照语义变化，或 applied 剩余租约 `<= lease_renew_before_ms` 时才写新 Assignment。
- 每次成功写入都递增 published revision 并重算期限；Bot 回报该 revision 后才更新 applied lease。未回执期间旧 applied Assignment 仍是唯一可证明的本端状态。
- 续租写入失败，或新 revision 未能在旧 applied lease 的回执预算内被确认时，立即让该地图组 release/detach；不继续为其他成员制造部分存活的协调会话。
- 不需要写入时跳过，避免每 500ms 刷文件。

### 6.4 纯函数边界

协调器核心做成显式的纯函数和状态对象，便于离线重放：

```python
@dataclass(frozen=True)
class Observation:
    bot_id: str
    session_id: str | None
    mode: str | None
    policy: str | None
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
    expected_epoch: str
    expected_generation: int
    expected_revision: int
    ack_required: bool

@dataclass(frozen=True)
class SessionState:
    epoch: str
    map_id: int
    state: str
    participant_ids: tuple[str, ...]

@dataclass(frozen=True)
class TransitionPlan:
    plan_generation: int
    barrier_round: int
    phase: str
    assignments: tuple[BandPlan, ...]
    pending: tuple[BarrierPending, ...]

def coordination_candidates(
    observations: Sequence[Observation],
    now_ms: int,
    config: Config,
) -> tuple[Participant, ...]: ...

def plan_bands(
    participants: Sequence[Participant],
    band_gap: float,
) -> tuple[BandPlan, ...]: ...

def plan_transition(
    session: SessionState | None,
    candidates: Sequence[Participant],
    desired: Sequence[BandPlan],
    plan_generation: int,
    barrier_round: int,
) -> TransitionPlan: ...
```

这些函数不读文件、不睡眠、不写文件、不调用 workbench；输入相同就必须输出相同。文件适配器、mtime/presence、revision、锁和定时循环由外层处理。离线测试至少覆盖“Standalone → claim hold → activating → steady”“旧两段 → 新一段”“旧一段 → 新两段”“在途 revision → release fence”“认领失败 → detach/suspend”“协调器重启恢复熔断，显式 retry 后重新认领”六类 TransitionPlan。

## 7. Bot 行为

### 7.1 模块接口

`bot/lib/coord.lua` 只做本端协调逻辑：

```lua
local coord = require("lib.coord")

function coord.policy() -> "auto" | "off"
function coord.poll(ctx, now) -> assignment | nil, reason
function coord.hunt_gate(ctx, world, graph, mover) -> "standalone" | "hold" | "positioning" | "ready", reason
function coord.filter_mobs(mobs) -> filtered_mobs
function coord.patrol_target(platform) -> x | nil
function coord.observe(ctx, world) -> coordination_projection
function coord.applied() -> {epoch, plan_generation, revision, phase, result, reason, x_min, x_max, x_max_inclusive, lease_until_ms}
function coord.expire(reason)
```

- `poll` 最多每 0.5 秒读一次 `coord.conf`；无变化时复用内存对象。接受新 revision 后设置一次 `force_publish`，让 Barrier 尽快收到回执。
- `hunt_gate` 只有在有效 hold/drain/active 下才能清理或驱动协调 mover；返回 `standalone` 时不提交动作，让现有 hunt 完整接管该 tick。
- `expire` 只撤销协调器创建的目标、patrol、mover 和区间状态，不改写本地 `mode=hunt`；撤销完成后返回 Standalone。
- `filter_mobs` 只过滤，不提交动作；`x` 缺失的怪在启用区间时一律排除。右端点是否包含只看 Assignment 的 `x_max_inclusive`，不看 band index。
- `patrol_target` 先求内缩区间与平台可站立范围的交集；交集非空时返回“区间中心夹到交集”的 x，否则返回 `nil`。hunt 用它同时筛选平台和完成到点，路径本身可以经过其他区间。
- 协调模块不读取其他角色文件、不发聊天、不调用 CLI、不访问网络。

### 7.2 模式仲裁和 Assignment phase

协调只约束本地已经进入 `hunt` 的路径：

- `coordination=off` 时不读 `coord.conf`，行为与当前版本一致，`applied.result=standalone`。
- 本地安全、自保、死亡处理和显式 `stop`/`stay`/`follow`/`travel` 优先于协调。有效 Assignment 期间一旦离开 hunt、死亡或进入 retreating，Bot 立即 tombstone 当前 revision：调用 `coord.expire`、保留接收高水位、强制发布相同 revision 的 `result=standalone/reason=coord_local_mode|coord_safety_exit`。即使马上恢复 hunt，磁盘中的旧 active 也不会重新生效，必须等待更高 revision 的新 hold/active。
- `coordination=auto` 且没有有效 Assignment 时直接执行现有 hunt，`applied.result=standalone`。协调文件不存在是正常状态，只在“有协调约束 → Standalone”等语义变化时记事件，不按每次 poll 刷错误；非法文件仍记录诊断，但不阻止自由 hunt。
- `phase=hold` 或空区间：立即释放攻击、拾取目标和狩猎 mover，在快照租约内保持等待，`applied.result=hold`。
- `phase=drain`：把收缩后的区间当作当前有效区间；若角色或当前目标已在交集外，先释放目标，再按第 7.3 节重新进入交集。
- `phase=active`：进入区间后才允许按区间选怪和巡逻。
- `phase=release`：立即清除协调状态和协调产生的目标/mover，本 tick 不再提交协调动作，下一 tick 恢复 Standalone。
- Assignment 到期、地图/场景/会话不匹配或定位不可达时执行同样清理并恢复 Standalone；不把旧区间过滤残留到自由狩猎。

### 7.3 进入区间和区间内巡逻

有效非空 Assignment 不直接等于 active。`hunt_gate` 每 tick 按下面顺序工作：

1. 计算内缩区间。左右各保留 `coord_band_margin`；若区间不足两倍 margin，则把 margin 缩到区间宽度的四分之一。
2. 角色 x 已在内缩区间，且当前平台与原始区间有水平交集时，返回 `ready`，`applied.result=active`。
3. 否则进入 `positioning`：释放攻击、拾取和旧 patrol。对每个平台先求 `usable_x = inner_band ∩ platform_walkable_x`；交集为空的平台不是候选。
4. 候选锚点为 `clamp(inner_band.center, usable_x.left, usable_x.right)`，因此必定位于区间和平台可站立范围的交集内；从当前平台调用现有 `terrain.plan`，排除不可达候选。同平台的零边路径仍要追加一段有界 walk 到锚点。
5. 候选按路径总代价（含最后同平台 walk）、距区间中心距离、平台 index 依次排序，选择第一个；用现有 mover 执行路径，路径可以穿过其他区间，但最终目的地必须在 `usable_x` 内。
6. 到达锚点后重新观察实际位置，只有第 2 条成立才开始狩猎。动作受理、到达目标平台或 mover done 都不能代替实际 x 到点。
7. 全部候选不可达，或定位持续超过 `coord_entry_timeout_s`，释放该 Assignment 产生的输入和目标，写 `applied.result=standalone/reason=coord_band_unreachable`，下一 tick 恢复自由 hunt。重试键只包含 `epoch/plan_generation/phase/x_min/x_max/x_max_inclusive/session/map/scene/terrain_generation`；同一语义键即使纯续租也不再接管，直到语义、场景或地形变化。

进入区间后：

- `combat.select` 只接收 `filter_mobs` 后的怪；目标 x 缺失或移出区间时下一 tick 释放攻击并重新选怪。
- `hunt.step` 只把 `patrol_target(platform)` 非空的平台加入 patrol order；到达目标平台后还要完成同平台 walk 到返回的 x，实际 x 进入区间才算本次 patrol 到达。没有可见怪时仍只在本区间的可达点间巡逻，不再全图随机走动。
- 远程攻击按怪物当前 x 判断；角色可在本区间边缘攻击另一平台，但不能选择区间外目标。
- 当前掉落选择和拾取逻辑不按区间过滤，v1 不做掉落所有权或拾取分工；因此拾取可能造成短暂跨区移动，事件与验收不把它解释为战斗区间失效。
- 目标或怪移动越过区间边界时，v1 不保证它从未被两个 Bot 先后攻击，只保证同一时刻各 Bot 的可选目标区间不重叠。

### 7.4 状态与事件

- `applied` 在每个 `state.json` 发布中更新；Assignment 或 positioning 状态变化时强制发布一次。
- Bot 记录 `coord/standalone`、`coord/assignment`（epoch/generation/revision/phase/session/map/scene/band/lease、是否语义变化）、`coord/positioning`（候选平台、锚点、结果）、`coord/active`、`coord/expired` 和 `coord/band_unreachable`。纯续租只更新 applied 快照，不重复写语义不变的 assignment 事件。
- 防御事件 `coord/out_of_band` 包含 Assignment 身份、目标 x、角色 x 和当前 hunt action；正常运行时不应出现。
- `applied.result=active` 只表示本端已进入区间并启用过滤，不证明本次攻击命中或怪物由该 Bot 击杀。`standalone` 表示协调约束已解除，不表示 Bot 停止狩猎。
- 协调器看到当前会话参与者报告 `standalone`、`expired` 或 `coord_band_unreachable` 时，立即让该地图组进入 detaching。

### 7.5 主流程接入顺序

```text
1. io.poll_commands
2. world.observe + terrain/platform projection
3. safety / sustain
4. coord.poll
5. 本地命令和模式仲裁
6. hunt 模式调用 coord.hunt_gate
   ├─ standalone：执行现有自由 hunt
   ├─ hold：释放狩猎动作并等待
   ├─ positioning：本 tick 只执行进入区间
   └─ ready：继续区间过滤
7. standalone 走原有 move/combat/loot；ready 走 filter_mobs + patrol_target
8. coord.observe 生成 coordination 投影
9. io.publish
```

`io.publish` 增加一个可选参数接收 coordination 投影，不改变公开 tick Lua API。协调模块必须在现有 hunt 选择怪物和 `hunt.step` 生成 patrol order 之前介入；没有有效 Assignment 时不改写原有分支，hold/drain/active/release 只影响各自被接受的 tick。

## 8. 生命周期和故障

### 8.1 协调器启动和停止

```text
starting
  ├─ 配置/路径非法 ───────> failed
  ├─ 锁已被占用 ─────────> refused
  └─ 取得锁并生成 epoch ─> standby
standby ──发现稳定候选者──> attaching
attaching ──全部 hold 回执──> activating
activating ──全部 active 回执──> steady
attaching/activating
  ├─ 超时/变化/写失败 ──> detaching
  └─ 同一候选连续失败 ──> attach_suspended
steady/rebalancing
  └─ 失联/错误/超时 ─────> detaching
detaching ──release/租约结束──> standby
```

- 启动顺序：解析配置、校验当前配置工作台、取得 `<state-dir>/.lock`、恢复或首次创建 `attach-state.json`、按 `bot_id` 排序取得各角色 `bot/coord.lock`、生成 epoch、读取观察并进入 standby/attach_suspended。普通重启必须保留失败预算；只有显式 `--retry-attach` 或稳定身份集合变化才重置。旧 `coord.conf` 只有在仍有效且身份匹配时影响 Bot，新 epoch 仍必须重新 claim。
- 任一角色锁被其他进程持有，释放本次取得的全部锁并退出 3；Bot 不受影响，继续 Standalone 或沿用尚未到期的旧 Assignment。
- `run` 在前台持续运行，不自行 daemonize；收到 SIGINT/SIGTERM 时先尽力给当前参与者写 release，再写 `service/stopped` 并退出，不关闭 Bot 客户端。Bot 未及时读取 release 时仍由旧租约兜底恢复 Standalone。
- `once` 只执行一轮状态转移后释放锁。没有现有 steady 会话时，它最多发布 claim hold 并返回 `claim_pending`；进程退出后 hold 到期，Bot 自动恢复 Standalone。它不在单次调用中跨过 hold 或 active 回执屏障。
- `status` 只读 `service-state.json`、各 Bot 的 `state.json` 和 `coord.conf`，不取得控制锁；状态目录不存在时显示 `standalone/no_coordinator`，不是错误。

### 8.2 协调器崩溃或重启

- 正常 SIGINT/SIGTERM 会尽力发布 release，Bot 读到后立即恢复 Standalone；协调器崩溃、被强杀或 release 写入失败时，续租中断，Bot 使用最后一份有效 Assignment 到本地 deadline，再记录 `coord_lease_expired` 并恢复自由 hunt。
- 各 Bot 到期时间可能略有差异，因此从协调器停止到新会话重新 steady 之间不承诺分区不重叠；这是可选附件模式的明确边界。
- 重启生成新 epoch，并对当前稳定候选者重新执行 Claim Barrier。旧 active 回执不能代替新 epoch hold 回执；所有候选者明确停下 Standalone 后才发布新 active。
- 两个协调器抢同一支队伍或同一个工作台时，由协调器锁和角色锁拒绝第二个进程；Bot 仍可独立运行。

### 8.3 Bot 掉线、死亡和换图

- steady 参与者进入 `suspect` 时立即结束该地图组会话并停止全组续租；不等待 offline 后给其他 Bot 扩区。所有成员在各自租约到期后恢复 Standalone。
- Bot 死亡、撤退或切换 follow/stay/travel 时本地立即 tombstone 当前 applied revision。协调器确认不存在更高 published revision，或用更高 release fence 取得回执后，才可对其余参与者换段。Bot 快速复活或切回 hunt 也不能复用旧 active，必须作为新候选者接收更高 revision。
- Bot 复活或重新进入 hunt 后按 `join_stable_ms` 成为新候选者；它先收到 hold，旧成员收到 drain/hold，全部回执后再激活新计划。
- Bot 换图后旧 Assignment 因 `map_id/scene_generation` 不符立即解除，本端直接恢复该模式应有的 Standalone 行为；新地图满足稳定条件后重新认领。
- Bot 脚本重启后 `bot_session_id` 变化，旧 `coord.conf` 被拒绝；新 Runtime 先独立运行，直到当前协调器完成新 session 的 Claim Barrier。

### 8.4 时钟和文件故障

- 协调器内部超时使用 `time.monotonic_ns()`；协议时间使用宿主墙钟毫秒。
- Bot 的 `os.time()` 只有秒级精度，接受时用下一秒边界作为墙钟上界，只把剩余租期转换成本地单调 deadline；延迟接收不会获得完整新租期。
- Claim/Rebalance Barrier 只接受显式 applied 回执或新鲜的安全身份/模式事实；墙钟到期不能证明一个 `auto` Bot 已停止自由狩猎。
- 墙钟倒退超过 1000ms 时，Bot 不延长租约，拒绝新快照并记录 `coord_clock_invalid`；已接受分配由本地 deadline 退场，随后恢复 Standalone。
- 协调器写 `coord.conf` 失败时不宣称新 revision 已发布，并让对应地图组进入 detaching；旧分配到期后各 Bot 独立运行。
- 单次状态文件缺失或 JSON 损坏按 transient 处理，沿用上一轮观察；已有会话持续到 `observation_stale_ms` 后进入 detaching。没有会话时读取失败只影响协调器认领，不影响 Bot。

## 9. CLI

新增独立 `tools/botfleet`，不把多角色协调塞进 `tools/botctl`。

```bash
tools/botfleet validate private/botfleet/alpha.ini
tools/botfleet plan     private/botfleet/alpha.ini
tools/botfleet once     private/botfleet/alpha.ini
tools/botfleet run      private/botfleet/alpha.ini
tools/botfleet run      private/botfleet/alpha.ini --retry-attach
tools/botfleet status   private/botfleet/alpha.ini
tools/botfleet run      private/botfleet/alpha.ini --allow-live
```

- `validate`：只解析配置并检查工作台目录边界，不启动客户端、不写文件、不取得锁。
- `plan`：只读一轮观察，输出 presence、候选资格、Desired Plan 和需要执行的 claim/rebalance；不取得角色锁、不写 Assignment。
- `once`：取得与 `run` 相同的锁，只执行一次协调状态转移。steady 时可续租；没有会话时最多写 claim hold 并返回 `claim_pending`，需要换段时最多写 drain/hold 并返回 `rebalance_pending`，不会在同一调用中越过回执屏障。
- `run`：前台持续运行；SIGINT/SIGTERM 尽力 release、写停止事件并退出，不关闭 Bot。
- `run/once --retry-attach`：在取得 party 锁并读取观察后，明确清除当前稳定候选身份集合的失败/退避/suspended 预算，持久化 `attach-state.json` 并记录 `session/attach_retry_requested`，随后才允许重新 claim。没有该 flag 的普通重启必须恢复旧预算。
- `status`：只读状态文件和分配，不取得控制锁；协调器从未运行时也能显示当前 Bot 为 standalone，并展示 attach failures、next retry 和 suspended reason。
- `environment=live` 的 `run`/`once` 必须带 `--allow-live`；缺失时退出 2。`--retry-attach` 不替代 live 授权。
- v1 没有 `intent` 子命令。

退出码：

| 退出码 | 含义 |
| --- | --- |
| 0 | 成功；`once` 返回 `claim_pending` 或 `rebalance_pending` 也属于成功。 |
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
| `coord_disabled` | `coordination=off`，始终 Standalone。 |
| `coord_absent` | 没有有效 Assignment，按现有逻辑独立运行。 |
| `coord_file_missing` | 有效旧 Assignment 继续到租约结束；否则 Standalone。 |
| `coord_invalid` | 整份快照格式非法；有效旧 Assignment 继续到租约结束，否则 Standalone。 |
| `coord_session_mismatch` | `bot_session_id` 不符，拒绝旧运行遗留。 |
| `coord_scene_mismatch` | 场景代次不符，拒绝并恢复该场景的 Standalone。 |
| `coord_map_mismatch` | 地图不符，拒绝并恢复当前地图的 Standalone。 |
| `coord_revision_stale` | 忽略旧 revision。 |
| `coord_generation_stale` | 同一 epoch 下 plan generation 倒退，拒绝快照。 |
| `coord_claim_hold` | 接受认领 hold，临时停止自由 hunt 并等待 active。 |
| `coord_rebalance_hold` | 接受换段 hold，临时停止狩猎并等待 Barrier。 |
| `coord_released` | 接受 release，立即撤销协调约束并恢复 Standalone。 |
| `coord_local_mode` | 本地离开 hunt，tombstone 当前 revision。 |
| `coord_safety_exit` | 死亡或撤退触发本地 tombstone。 |
| `coord_band_unreachable` | 非空区间没有可达锚点或进入超时；拒绝该语义键并恢复 Standalone。 |
| `coord_lease_expired` | 撤销区间和协调 mover，恢复 Standalone。 |
| `coord_clock_invalid` | 不延长租约，拒绝新快照；已接受分配到本地 deadline 后恢复 Standalone。 |

服务侧：

| 错误码 | 行为 |
| --- | --- |
| `observation_missing` | 无状态文件，Bot 不参与分段。 |
| `observation_stale` | 超过新鲜度；新候选者不加入，steady 成员触发整组 detaching。 |
| `join_unstable` | 合格观察尚未满足 join_stable 条件，不加入 Desired Plan。 |
| `bot_ineligible` | 非 hunt、死亡、撤退、身份或安全字段不完整，不参与分段。 |
| `bot_unsupported` | 无 `coordination` 对象，不参与分段；Bot 自身仍可运行。 |
| `bot_coord_off` | 本地 policy=off，不参与分段。 |
| `map_bounds_unavailable` | 缺地图边界，不发起认领；已有会话进入 detaching。 |
| `map_bounds_conflict` | 组内边界不一致，不选第一份继续；已有会话进入 detaching。 |
| `band_too_narrow` | 区间为空，认领/换段失败并脱离，Bot 恢复 Standalone。 |
| `claim_pending` | claim hold 已发布，等待所有候选者显式回执。 |
| `claim_timeout` | 认领超时，release 已 hold Bot，并增加失败预算。 |
| `attach_suspended` | 相同候选身份集合连续失败达到上限，不再自动发布 hold。 |
| `attach_state_invalid` | 熔断状态缺失于已有状态目录、损坏或无法持久化；不发起 claim，等待显式 `--retry-attach`。 |
| `activation_pending` | active 已发布，等待所有参与者回报 active revision。 |
| `rebalance_pending` | drain/hold 已发布，等待当前 round 回执。 |
| `rebalance_timeout` | 换段超时，结束整组会话，不强行扩区。 |
| `group_detaching` | 该地图组停止续租，等待成员恢复 Standalone。 |
| `coordinator_lock_held` | 第二个协调器拒绝启动。 |
| `bot_lock_held` | 某个角色已被其他协调器占用。 |
| `adapter_read_failed` | 保留上一轮观察，记录事件。 |
| `adapter_write_failed` | 不宣称新 revision 已发布；对应地图组进入 detaching。 |
| `config_invalid` | 配置错误，协调器退出 2；Bot 独立运行。 |
| `live_requires_allow` | live 配置缺少 `--allow-live`，退出 2。 |

错误码使用稳定英文；中文说明只用于 CLI 展示和文档。

## 12. 离线测试

Lua（`bot/test/test_coord.lua`）：

- `coord.conf` 正常解析；缺 key、重复 key、未知 key、非法数字、非法 epoch/revision/band 全部拒绝。
- `bot_session_id`、`scene_generation`、`map_id` 不匹配。
- 同 epoch 旧 revision 和倒退 generation 忽略；过期/release 后仍保留接收高水位，同一磁盘旧文件跨多个租期不会再次接管；新 epoch 在 `issued_ms` 更新或旧租约过期后接受。
- `active/drain/hold/release` 语义；hold/release 必须空区间；release 立即 Standalone；接受新 revision 后强制发布 applied 回执。
- 秒边界和延迟读取：`wall_upper_ms`、剩余租期、本地 deadline；任何接受时刻都不能把快照寿命延长到协议 lease 之后。
- 墙钟前跳/后跳、文件缺失保留旧分配、新快照非法保留旧分配。
- `x_max_inclusive` 显式端点语义；`x` 缺失的怪排除；空区间临时 hold、租约结束后 Standalone；不从 band index 推导闭合端点。
- `coordination=off` 始终 Standalone；`coordination=auto` 在文件缺失、非法、过期或从未有协调器时继续自由 hunt。
- `follow`/`stop`/`travel`、死亡和撤退立即 tombstone 当前 revision；立刻切回 hunt、快速复活或撤退状态抖动都不能复用旧 active，只能等待更高 revision。
- 从区间外定位到可达锚点；锚点必须来自 inner band 与 platform walkable range 的交集；候选排序、路径不可达和进入超时。
- `coord_band_unreachable` 拒绝当前语义键并恢复 Standalone；纯续租不重复定位，新语义、scene 或 terrain generation 变化才重试。
- hunt patrol 只选择区间内 patrol x；到达平台后完成最后同平台 walk；路径允许穿越其他区间；目标移出区间后释放。
- `applied.result=standalone/hold/positioning/active/expired/rejected` 的投影和强制发布；release/tombstone/expired/unreachable 终态身份持续保留到更高 revision 或 session 结束。
- 不读其他角色文件、不发网络请求。

Python（`cli/test/test_botfleet.py`）：

- 配置 schema、未知 key、重复 Bot、workbench 格式、分区不匹配、整数边界、live 缺 flag、路径逃逸和符号链接；拒绝最大 reconcile + 最小 lease、回执链预算不足、Barrier 余量不足等跨字段组合。
- 协调器锁、当前配置逐角色锁、第二个进程拒绝；`once` 与 `run` 互斥；状态目录不存在不影响 Bot 独立运行。
- presence 状态机：mtime 年龄、单次缺失沿用、online/suspect/offline；steady 成员进入 suspect 后整组 detaching。
- 新候选者 join_stable、policy=off 排除、按 `map_id` 分组。
- 分段公式：`N=0/1` 不建会话，`N=2/3` 等分、gap、空区间、内部半开/末段闭合；相同输入产生相同输出。
- 地图边界缺失/冲突不发起 claim；已有会话停止续租并 detach。
- Claim Barrier：所有候选者先收 hold；只有当前 epoch/generation/revision 的显式 applied 回执才能发布 active。
- active 文件写成功后进入 activating；只有全部 active revision 回执为 positioning/active 才进入 steady，任一拒绝或超时都 detach。
- claim 写失败、候选者变化或超时后优先 release；相同候选身份集合使用指数退避，达到 limit 后 attach_suspended，mode 抖动不能清零预算。`attach-state.json` 按 file fsync → replace → directory fsync 持久化；崩溃重启仍 suspended，只有稳定身份变化或 `--retry-attach` 清除。
- Rebalance Barrier：开始前检查 applied 旧租约余量；余量不足直接 detach/reclaim。drain 保留交集端点包含性；新成员 hold；租约到期不能当作换段成功。
- follow 后立即 hunt、快速复活和撤退抖动：只有覆盖最高 published revision 的 tombstone/release 回执或 session/map/scene 协议失配才能清除 pending。覆盖“续租 revision 8 已写但仅 applied 7 时切 follow”的竞态，必须发布 revision 9 release fence，revision 8 不得复活。
- rebalancing 中计划再次变化时，先重新检查每个相关 Bot 的最新 applied 租约预算；余量充足才递增 round、全员 hold 并重建 pending，旧 round 回执不能清除新 round。覆盖连续重入累计耗时跨越旧租期的场景，必须 detach 而不是重置队伍级 deadline。
- 协调器重启生成新 epoch 并重新 claim；旧 active/applied 不能直接恢复会话。
- steady 续租分别跟踪 published/applied lease；未回执续租不能扩充安全预算，旧 applied lease 临近结束时整组 detach。
- steady 任一成员写失败、失联或报告 standalone/unreachable 时整组 release/detach，不维持部分协调。
- `service-state.json` 的 standby/attaching/activating/steady/rebalancing/detaching/attach_suspended/degraded、逐 Bot Barrier 明细和事件轮转。
- `assignment/published`、`assignment/cleared`、`session/activating`、`session/attached`、`session/detached` 事件可离线重放，证明 steady 前 hold 与 active 两层 pending 都已清空。
- CLI `plan`、`once` 的单步语义、退出码和 `--allow-live`。
- 不涉及目标租约、共享怪物身份和 Intent。

现有离线入口继续覆盖 Python 测试：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest discover -s cli/test -t cli -v
```

## 13. 真实客户端验收

### 13.1 没有协调器时独立运行

条件：开发服、一个或两个 GUI Bot、`coordination=auto`，不启动 `tools/botfleet`，删除或暂时移走旧的 `coord.conf`。

通过：

- Bot 进入 hunt 后正常选怪、巡逻和攻击，`applied.result=standalone`、`reason=coord_absent`。
- 不需要 party 配置、状态目录、`init` 或协调器进程；Bot 重启后行为相同。
- 两个 Bot 可以进入相同区域或选择同一只怪；这是 Standalone 的预期行为，不算协调缺陷。

### 13.2 两 Bot 从自由狩猎接入分区

条件：两个 Bot 已在同一地图自由 hunt，再启动协调器。

- `service-state.json` 先进入 `attaching`；两个 Bot 都收到 claim hold，释放当前目标和 patrol，并回报当前 epoch/revision 的 `applied.result=hold`。
- 所有 claim pending 清空前不得出现 active Assignment；active 文件写完后先进入 `activating`，两个 Bot 都回报对应 revision 的 positioning/active 后才进入 `steady`。两个区间不重叠且 `band_count=2`。
- 两个 Bot 先定位到自己的可达锚点，再开始区间内狩猎；已选怪 x 和 patrol x 落在自己的区间。
- 连续 10 分钟没有因观察抖动反复 attach/detach；steady 期间没有 `coord/out_of_band`。

### 13.3 协调器停止与重启

- 用正常 SIGTERM 停止协调器：服务发布 release，两个 Bot 在一个 coord poll 内回报 `standalone/coord_released` 并继续自由狩猎。
- 再用强杀模拟崩溃：没有 release 时，两个 Bot 在各自 Assignment 到期前继续原区间；一个 `assignment_lease_ms` 加 poll 误差内都恢复 Standalone，而不是 idle。
- detaching/Standalone 阶段允许两个 Bot 再次进入相同区域，事件明确标记协调保证已经结束。
- 重启协调器后生成新 epoch，先重新发布 claim hold；旧 active/applied 不能直接恢复 steady。hold 和随后 active 的两层回执都完成后才重新进入 steady。
- 用 `session/attached`、`session/detached`、`assignment/published` 和 Bot 的 `coord/standalone`/`coord/assignment` 事件重放全过程。

### 13.4 Bot 增减、失联和安全换段

- steady 中加入第三个稳定候选者：新 Bot 先从 Standalone 接受 hold，旧 Bot 收到 drain/hold；全部回执后才激活三段计划。
- 三个以上参与者时，在某 Bot 已写出但尚未 applied 的续租 revision 后切到 follow/撤退/死亡，再立即切回 hunt/复活：协调器必须写更高 release fence 并看到回执，磁盘中的在途 active 不会复活；它之后作为新候选者接收更高 revision。若其余只剩一个参与者，整组 detaching。
- 在旧 applied active 租约接近 Rebalance 最小余量时加入新 Bot：协调器不得直接 drain，必须 release/detach 后重新 claim；事件中不出现旧租约先过期而服务仍宣称 rebalancing 安全。
- 让一个 steady Bot 停止发布状态或模拟 `coord.conf` 写失败：协调器进入 `detaching` 并尽力 release 全组，不给剩余 Bot 扩区；不可达 Bot 最迟在旧租约到期后恢复 Standalone。
- claim 反复失败时验证指数退避；达到 `attach_retry_limit` 后状态为 `attach_suspended`。杀掉并由服务管理器自动重启协调器，仍不得给健康 Bot 写 hold；只有候选 session/成员集合稳定变化或以 `--retry-attach` 显式启动，才清除持久化预算。

### 13.5 换图

- Bot 换图后旧 Assignment 因 `map_id/scene_generation` 不符立即失效，本端直接恢复新地图的 Standalone 行为。
- 新地图观察满足 join_stable 后重新执行 claim hold、active 和 positioning，不复用旧地图锚点、patrol 或 blocked edge。
- 旧地图 `coord.conf` 不会跨图生效。

### 13.6 故障回退

- 人为制造 `terrain_left/right` 冲突：协调器不选第一份边界继续；已有会话进入 detaching，能写入的 Bot 立即 release，其余 Bot 到期后继续 Standalone。
- 人为让一个区间与所有可达平台不相交：对应 Bot 报告 `coord_band_unreachable` 并恢复自由 hunt，协调器让整组 detaching。
- `once` 在没有会话时只写 claim hold 并报告 `claim_pending`；进程退出后 hold 到期，Bot 自动继续 hunt。
- 删除整个 `private/botfleet/<party>/` 状态目录不影响 Bot，但等同显式清除附件熔断历史；重新启动协调器会创建空 `attach-state.json` 并按新 epoch 重新认领，CLI 必须提示这次重置。

真实客户端证据记录提交、镜像、角色、地图、命令、预期和实际结果，并在事件轮转前保存本次协调器与 Bot 事件切片；服务端准备不能代替客户端行为。原始证据留在所属开发工作台。

## 14. 已知缺口和假设

- **怪物观察覆盖范围**：steady 会话中的 Bot 会先进入本区间，并在本区间平台间巡逻；这降低“只看到视野内怪物”的影响，但不证明场景领域覆盖全图。区间不可达时该 Bot 退出协调并恢复 Standalone。
- **没有频道/实例身份**：只按 `map_id` 分组。steady 会话可能把同图不同频道的候选者分段；这不会让会话内区间重叠，但不能证明同一个频道或真实组队。
- **没有队伍成员观察**：队伍是配置名单，不是服务端队伍。
- **Standalone 重叠**：协调器缺失、认领失败、会话脱离或 Bot 不在当前会话时，各 Bot 独立选怪，可能扎堆或攻击同一只怪。这是可选附件模式的预期边界。
- **没有共享怪物身份**：即使 steady，v1 也不承诺同一只怪从未被两个 Bot 先后攻击；怪越过边界或攻击动作已经开始时，另一方可能补刀。
- **物理距离**：分段只保证可选战斗目标和 patrol 目的地区间不相交；gap 减少贴身，但路径、受击和拾取仍可能让角色靠近。
- **路径穿越**：Bot 可以为了进入自己的区间或到达本区间平台而穿过另一段，v1 不限制路径，只限制目的地和选怪。
- **认领和换段延迟**：Claim/Rebalance/Activation Barrier 等待显式 applied；期间 Bot 可能短暂 hold。超时后优先 release，最迟在旧租约结束后恢复 Standalone；相同候选集合连续失败会指数退避并最终 suspend，避免附件长期周期性打断 Bot。
- **墙钟**：`issued_ms` 依赖同一宿主的墙钟；明显回拨可能让 Bot 拒绝新 Assignment，但不会阻止其 Standalone。单调 deadline 保证旧协调约束最终解除。
- **单宿主**：`flock` 只约束同一宿主的进程；v1 不支持跨宿主。
- **均衡**：按已认领参与者数量等分，不按怪物密度或职业调整；某个区间没有怪时该 Bot 会巡逻，区间不可用时退出协调并自由 hunt。
- **Bot 配置**：默认 `coordination=auto`，协调器可随时安装、启动或停止；`off` 明确拒绝附件接管。v1 不支持运行中热更新。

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
