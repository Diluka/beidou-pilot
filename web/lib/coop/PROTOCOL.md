# 协作事件 v1：验证与重放

[TypeScript `validateEvent`](protocol.ts) 与 [Python `validate_event`](../../../cli/beidou_pilot/coop_protocol.py) 都接收 `(event, raw, options)`。`event` 是事件名；`raw` 是已解码的 JSON。通过时返回 `{ok:true, code:"accept", message:原消息}`，不改写时间、身份和样本；拒绝时只返回 `{ok:false, code}`。验证器不读文件、不联网、不提交状态。**通过仅表示消息符合契约**，不代表动作已执行、样本已写入或队友在同一现场。

## 调用方提供的依据

- `binding` 来自认证和本地核实。至少绑定 `environment + workbench + runId`；当前角色快照和任务事件还需 `instanceId + characterId + sessionId`。初连可在未入图时协商，随后由网关核实新增身份。下行以 `source:{environment,serverId}` 标识服务端，以 `target` 绑定角色，调用方传 `options.serverId`。
- `now` 是同宿主 Unix 毫秒。`observedAt` 不得在未来；有期限的事件在 `now >= expiresAt` 时返回 `expired`。验证器不把接收时间写成观察时间。
- 任务事件按 `options.context` 核对 `missionId、stageId、attempt、groupId、rosterVersion、sceneId` 和可选 `partyRef`。现场未共享时用本端视图引用。阶段、尝试、分组或现场不符返回 `stale_attempt`。分工还须提供 `options.assignment:{assignmentId,assignment}`，按当前授权核对完整分工。执行端仍须检查本地请求、单调时钟和写权。
- `capabilities` 是本次协商允许的事件名。接入层只开放已支持且协商通过的事件；验证器识别事件形状不等同于运行时提供该能力。未知事件、版本、能力分别返回 `unsupported_event`、`unsupported_version`、`unsupported_capability`。无脚本或任意输入字段，载荷不合约返回 `invalid_payload`。
- `lastSequence` 和 `lastMessageId` 来自同一来源运行、会话、事件类的已提交记录，重连不按连接号清空。重复 ID 返回 `duplicate`，序号未递增返回 `stale_sequence`。调用方在提交成功后再推进水位；不确定时用原 ID、序号重试，不借重试延长租期。遥测另按本地轮次及采样序号去重。

## 数据来源及有效范围

| 事件 | 数据和范围 |
| --- | --- |
| `session.hello` / `sync.snapshot` | 初连上行能力列表、下行已协商能力与可选 `cursors`（本地轮次到连续序号），空 `context`。 |
| `presence.heartbeat` / `state.update` | 连接心跳空载荷，最多 5 秒。主控快照来自[本地发布](../../../bot/lib/io.lua)，传地图、场景代次、坐标、`coordination` 和可选 `support`、`battlefield`、`intent` 白名单；序号为 `sample_seq`，最长 2.5 秒，连接心跳不能续期。 |
| `telemetry.samples` | 空 `context`，无 `expiresAt`。每批 1～64 个原格式 [HuntSample](../hunt-analysis.ts)，同轮次、角色、地图、场景代次；终态可带 `gap`。独猎不要求队伍或任务。旧日志只用机器身份回补，按 `ts_ms` 入桶，不更新当前角色。 |
| `fact.observed` / `barrier.ready` | 来源观察含本端地图和场景代次。线索区分直接、转述、推断；`scene.map` 只接受直接观察且值等于 `mapId`。就绪可用 `ready:false` 撤回。 |
| `assignment.update` / `assignment.cancel` / `assignment.result` / `fault.reported` | [分工](../fleet/protocol.ts)沿用本地 `request_id、goal_id、map_id、scene_generation、party_id、party_generation、epoch、generation、revision` 等字段；`expiresAt` 与 `lease_until_ms` 一致，租期最多 8 秒。等宽和解除用 schema 2，平台范围仅用于 schema 3 的 `active`，实际地形由接收端复核。回执的 `unknown` 不等于未提交。 |

## 自动分工的区域建议

`session.hello` 成功 ACK 顶层返回 `advisory_version:1`，不改严格校验的 `sync.snapshot`。新版 bot-link 仅在收到此版本后透传主控的 `coordination.advisory_version:1` 及建议回执。该版本是可选数字，缺省即不支持。Web 只在队伍偏好为 `auto` 且所有参与者的磁盘和网络快照都确认该能力时签发建议。手选分区、独立文件协调器或旧端混队沿用原硬分区。

等宽和平台的 `phase=active` 分配可带 `advisory:true`（`coord.conf` 中为 `advisory=1`），只供本端选场参考。`coordination.applied` 必须原样回显，且同一快照须报告支持版本；生效回执为 `result=active`，不接受 `positioning`。硬分区、`hold`、`release` 均省略标志，不能传 `false`、数字或 `null`。自动和手选互换或建议能力变化时，即使范围未变也先撤约再换代。遥测沿用 `fixed` / `experience` 和实际签发的范围，按 `scope` 区分代次。此建议与下文无分区租约时的共享战场建议相互独立。

## 同队支援事实

主控报告本人的 `support`：`activity` 取 `idle/hunt/busy`，可选完整资源组 `hp/max_hp/mp/max_mp` 和最多 32 项 `states`。每项包含属性 `stat`、异常标记 `disease` 和可读的 `value/source/remaining_ms`。来源是状态包编号，不能证明施法者。属性冲突或列表不可读时省略列表，空数组只说明当前收包缓存无记录，不证明入场前没有效果。活动、持有技能或在线都不保证可提供支援。

普通 Hunt 的 tick Lua 判断本人有短期恢复压力时，可在同一份 `support` 报告 `pressure:true`。只接受布尔 `true`，且须 `activity=hunt`、资源组完整、`0 < hp < max_hp`。其余情况省略，缺报不表示安全。该事实随原观察失效，不是施法指令。来源磁盘已经撤销压力，或生命上限、请求、目标发生变化时，网关不再转发这份带旧求助的观察，等新消息抵达再核对。

同区双方开启协同、当前同队同图、完整名册一致且互见，网关再查活跃会话、原生现场和主控发布。成功 `state.update` ACK 可携带 `support:{forMessage,peers}`，至多包含五份队友原观察，剔除旧分工回执与任务详情，不经 Redis、硬分工、网页或遥测补发。双方同时发布时，若队友磁盘刚好领先一拍，仍须复核新版与当前原生现场的身份、时效和互见；只能返回原已认证观察，不拿新版续期。此路径不要求双方正在 Hunt。场景与队伍代次只在来源内比较。

[适配器](../../../cli/beidou_pilot/bot_link/support.py) 在 ACK 后重查本人，独立写 `support.conf`。主控在本地 `state.json` 查看 `teammates.peers[角色号]`，不转发该视图。`missing_hp` 为实读缺口，0 表示满血，缺字段表示未知；`states` 按 `buff:`、`disease:` 区分。`observed_ms` 是远端原发布时间，`expires_ms` 取双方原截止较早者，读取历史快照时也必须检查期限。Lua 用跨秒前最后一拍收紧秒级时钟的时间上界，据此保守扣减时长。原生零时长状态不按时间清除，仍受上报截止限制。`not_visible`、`no_fresh_report`、`expired` 等原因只表示不能沿用旧事实，不推测离场动机、技能可用性或净化许可。

`support.conf` 的 `peer` 行仅在有压力时于原 16 列后追加 ` pressure`。先升级网关和所有角色的适配器，再统一切换同队 Lua。未报压力的旧快照仍可用；旧网关会拒绝带新字段的 `state.update`，旧适配器上报时会过滤该字段、收到该字段时会撤下整组支援和战场投影，旧 Lua 会拒绝含 17 列行的整份支援文件。

## 同队战场观察

带 `support` 的快照可同时报告 `battlefield:{terrain,complete,platform,rows}`。`terrain` 为 `t1-` 加八位小写十六进制数，必须等于 `coordination.terrain_version`。`complete` 为布尔值，`platform` 为本人的站位平台（1～65535，0 表示未知）。`rows` 是最多 96 个 `[平台,模板,数量]` 整数组，平台另允许 -1 表示飞行、0 表示未定位，模板为 1～9999999，数量为正、合计不超过 512。同一平台与模板组合不得重复。允许空数组，但缺报、非完整观察都不能证明无怪；`null` 非法。

网关沿用支援 ACK，只在双方都报告且地形一致时，附上队友原始 `battlefield`、`coordination.terrain_version` 和已上报的 `platform_version:1`。同拍数据须与本地发布一致，队友磁盘领先一拍时新版仍须有合法的同地形观察。战场不符只撤下这部分，保留通过复核的支援事实。各来源分开传递，不拼接数量或刷新期限。

## 同队短期行动意向

已带 `battlefield`、`support.activity=hunt` 且 `coordination` 满足 `eligible=true`、`policy=auto` 的快照，可在 `payload` 与 `battlefield` 同级报告 `intent`。缺报即无意向，不接受 `null`。以下字段全部必填，不允许额外字段，数值均为整数：

| 字段 | 约束 |
| --- | --- |
| `request_id`、`goal_id` | 各为 1～128 个 ASCII 字符 `[A-Za-z0-9_:-]`，与该快照的 `coordination` 同名字段分别相等。 |
| `version`、`platform` | 意向版本 1～2147483647，目标平台 1～256。 |
| `left`、`right` | 目标区间端点各在 -32768～32767，`0 <= right - left <= 400`。 |
| `phase`、`eta_ms` | `travel` 时预计到达还需 1～60000 毫秒；`arrived` 时为 0，且 `battlefield.platform` 必须等于目标平台。 |
| `damage`、`heal` | 分别为 0～15、0～1，合计至少 1。 |

网关只随通过上述复核的队友战场转发意向，且仅此时在 ACK 的队友 `coordination` 中保留 `request_id`、`goal_id`。同拍意向须与本地发布一致；磁盘领先一拍时，最新报告必须仍符合条件且意向除 `eta_ms` 外不变。撤销、换活动或意向不符时撤下意向，不影响独立通过复核的战场和支援。始终使用原样本的估计值、观察时间和截止时间；预计到达不证明已经到达，也不会延长有效期。

## 共享战场的可选建议

当同区、同图、双方启用协同且正在 Hunt 的成员名册一致、地形相容、列表完整并能互见，且两端都没有待执行或生效的分区回执时，`state.update` 的成功 ACK 可附带 `advice:{kind:"shared",forMessage,peerId,observedAt,expiresAt}`。`forMessage` 只对应本次上报；`peerId` 为按现场距离选出的同队角色，`observedAt` 是对方原始采样时间，截止取双方原截止较早者。各自的场景、队伍代次只在来源内比较。心跳、重连和遥测补传不产生新建议。

`bot-link` 重新核对当次现场后将建议单独投影为 `advice.conf`，不能写分区文件、生成回执或消费一次性许可。本端主控核对原请求、Goal、队伍、会话、时间与采样水位，指挥再查本拍名册与对方位置。只在自由选场时对原有可达且同分、同耗时、相同收益证据的候选打破平局。没有建议照常狩猎，不重发任务；停止或失效即不再据此择优，断联至迟在原期限失效。`hunt.advice` 记录本端接收或撤下参考，不是选中、出手或命中证据。

自由行动仍可各自选择同一区域。切入等宽或平台分区必须走原 `hold`、放键、`active` 握手，解除分区也只认原撤约流程。局部建议不改变分配代次、续租或当前移动，不能代替任务许可。

## 自动分工的低频证据

普通 HuntSample 仍使用 `schema=1`。可选 `hp_margin` 是本端发布的可用生命余量，用于估算分区风险。当前客户端填入剩余 HP，历史样本沿用发布值，须为不大于当时 HP 的非负整数。`heat` 是有地形版本时的可选投影，不携带逐帧坐标、怪物号或原始攻击广播。未收到摘要不能视为空地图。偏好 `auto` 由 Web 维护，客户端仍只报告实际执行的 `free`、`fixed` 或 `experience`。

`from_ms`、`to_ms` 和各末次观察均相对**本角色这一轮**的 `elapsed_ms`，最长 300000 ms。`other_players` 区分 `none/seen/incomplete`，`party_relation` 为 `teammate/non_teammate/mixed/unknown`，`exp_sharing` 目前只认 `unknown`。`cells` 最多 32 行，每行顺序见 [HuntHeatCell](../hunt-analysis.ts)：

```text
[平台号, x起点, x终点(不含), 实收覆盖ms, 实收经验, HP覆盖ms, HP下降,
 怪物覆盖ms, 怪数×ms, 末次实收观察ms, 末次HP观察ms, 末次怪物观察ms, 近期怪物覆盖ms, 近期怪数×ms]
```

每项各用自己的分母。覆盖为零时该项累计和时标也为零，表示未知；有覆盖、累计为零才是实测零。摘要有重叠窗口，消费时取匹配当前条件的最新一份，不跨发布版本累加，不用 A 的时标判断 B 的新鲜度。完整图及本地优先级通过 `tools/hunt-maps` 读取。

## 离线复跑

从仓库根目录运行下列命令。两端测试读取同一份[合成夹具](../../test/fixtures/coop/v1.json)，每个原例预期通过，每个变体只改一个值。安装后的验证器不依赖夹具路径。

```sh
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest -v test.test_coop_protocol
node --test web/test/coop-protocol.test.ts
```

[设计 §4](../../../docs/BOT_COOPERATION.md#4-事件与交付语义) 的 `fact.observed` 原文绑定 `dev/a、r7、i7、7、s7`，时钟 `1800000001000`、当前尝试 2 时为 `accept`；只将当前尝试改为 3 为 `stale_attempt`；恢复尝试 2、只换绑定工作台为 `b` 则为 `identity_mismatch`。三个判定均不改变入参或推进游标。
