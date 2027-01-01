---
name: beidou-pilot-client
description: "通过 pilot 查怪物、道具与地图图鉴，选角、启停开发客户端、观察现场、委派移动和战斗、查询和取消作业。也用于首次登录、诊断和执行或取消底层 Lua。"
---

# 北斗客户端 CLI

> 项目当前方向是“客户端自动化工具 + 伴游机器人应用层”。旧 Issue/PR 是历史记录，不是路线图；机器人设计、当前缺口和阶段见 [伴游机器人设计与路线](../../../docs/COMPANION_BOT.md) 与 [客户端能力边界](../../../docs/CLIENT_LIMITATIONS.md)。本技能只讲已交付的 CLI/Lua 操作，不把计划写成可用能力。

## 查游戏知识

查[原版图鉴](../../../docs/CLI.md#pilot-游戏图鉴)只需要 Web MCP，无须选角或启动游戏。从仓库根按需使用：

```bash
.agents/skills/beidou-pilot-client/scripts/pilot info monster 蓝蜗牛
.agents/skills/beidou-pilot-client/scripts/pilot info item 2000003
.agents/skills/beidou-pilot-client/scripts/pilot info map 明珠港郊外
```

同名时看 `fact.items` 中的编号区分，`complete=false` 表示不完整。图鉴不能确认当前服的掉落、商店报价、本人持有或实时怪物；这些要另核实现场。

## 从宿主选择工作台

开发、复现和验收按[开发约定](../../../AGENTS.md)复用空闲的 `dev/NAME`，没有合适角色时可自行建号建角。常驻养成只用另行授权的 `live/NAME`。已指定工作台时直接核对该目标；需要选角时，从仓库根目录一次查看对应分区的实例。以下以开发服为例：

```bash
.agents/skills/beidou-pilot-client/scripts/pilot workbench search --env dev --min-level 70 --skill 4101003
.agents/skills/beidou-pilot-client/scripts/pilot workbench get dev/NAME
```

按需去掉或组合筛选项。`search` 只读 Web 档案，`items` 仅列命中的技能、装备和武器；用返回的工作台 `id` 做 `get` 才能看全部已采集条目。`freshness=historical` 仅供参考，`unknown` 或 `null` 表示未知。查询失败不等于没有角色；先核对 [Web MCP 和依赖](../../../docs/CLI.md#只读查询工作台档案)。

`running` 不代表已入图，`stopped` 不代表账号空闲。只对候选工作台用 `workbenches/workbench dev/NAME notes` 查看用途、夹具来源和交接备注，按[操作者核对指引](../../../docs/PLAY_GUIDE.md#先确认目标角色和操作者)确认认领和在线情况。同一角色只由一名操作者控制。

## 用 pilot 委派日常操作

从仓库根运行，以下按需选用。新工作台默认没有托管权限；示例中的跨图移动需要先在[托管设置](../../../bot/README.md#按角色设置托管)授权 `travel` 并确认生效。先查作业和现场；仅在确认可接手且需要启动时提交 `open`。写命令返回后保存 `job.id`，用它替换 `JOB_ID`。每一步都要核对结果再决定下一步。

```bash
export PATH="$PWD/.agents/skills/beidou-pilot-client/scripts:$PATH"
pilot job list dev/NAME
pilot client status dev/NAME
pilot client open dev/NAME
pilot job get JOB_ID
pilot client snapshot dev/NAME
pilot move dev/NAME --map 101000000
```

`ok=true` 只说明调用成功。核对作业状态、当前角色和实际地图位置；`accepted` 不是到达。超时、中断、结果不明先查 `pilot job list dev/NAME`、已知编号和现场，不重发、不改走宿主。按编号只取消 `canCancel=true` 的活动移动、战斗或狩猎：`pilot job cancel JOB_ID` 返回独立停止作业，两份作业分开查。旧客户端不能定向停止时不要改用 `pilot client idle dev/NAME`；后者明确停止**当前**目标，不退出客户端。关闭另用 `pilot client close dev/NAME`。

命令行控制 Bot 只用 `pilot` 经 Web MCP 委派。确认本次运行使用支持客户端服务的新镜像；服务不可用时先核对部署，不改用底层命令。检查 `status.bot.ready` 和 `status.targets`，查队伍用 `pilot client party dev/NAME`，查普通任务用 `pilot client quests dev/NAME`。

按需要提交一个动作，例如 `pilot action submit dev/NAME --json '{"action":"hunt"}'`。用 `pilot job get JOB_ID` 的 `job.huntRequestId` 对照 `status.targets.hunt.requestId`，再看阶段和攻击次数。`action=bot` 只用于 `follow`、`status`、`kpq`、`lpq`。构建、重建和其他结构化动作见 [pilot 操作与作业](../../../docs/CLI.md#pilot-操作与作业)。首次登录、诊断、自备 Lua 等未迁移能力按下文使用底层入口。

时空裂缝整局沿用 `lpq`（报名与跟队）。确认每个托管角色已开启 `lpq`、`party`、`coordination`、`chat`、`travel`、`hunt`、`rewards`。在报名大厅（221024500）核对队伍后，仅向队长提交 `pilot action submit dev/NAME --json '{"action":"bot","kind":"lpq"}'`，不传 `target`，默认有效期 10 秒。用 `pilot client activity dev/NAME` 核对 `kind=lpq`、`phase=active`，再用 `pilot client status dev/NAME` 查看 `status.bot.lpq.level`。作业受理不代表入场或通关。

已入图时按需查[现场读数](../../../docs/CLI.md#pilot-现场查询)。`status` 看等级和职业，`snapshot` 看坐标。下面除位置、属性和当前活动外均可加 `--query`：

```bash
pilot client location dev/NAME
pilot client stats dev/NAME
pilot client appearance dev/NAME --query 武器
pilot client equipment dev/NAME --query 武器
pilot client skills dev/NAME
pilot client inventory dev/NAME --query 蓝色药水
pilot client players dev/NAME
pilot client monsters dev/NAME --query 蜗牛
pilot client activity dev/NAME
```

核对 `role`、`characterId` 和 `fact.actor`，从 `fact` 下取同名字段。`appearance` 不代表实装属性，`inventory.totals` 按同一物品编号汇总。`fallback` 是名称未命中时的备选；`complete=false`、`null` 或 `observation_unavailable` 不能据此判断没有。不要用旧档案补现场。

`players` 包括同图队友，不是组队名册。`monsters` 按同图活怪种类计数，不等于正在攻击。确认战斗目标看 `fact.activity.phase=fight` 和 `fact.activity.target`，不从作业受理推断。

## 底层诊断与实例核对

`beidou-pilot` 在所属 GUI 容器内运行。从宿主查询时，用 `workbenches/workbench dev/NAME status` 等命令将请求转给指定实例。

```bash
beidou-pilot --help
beidou-pilot --json status
beidou-pilot --json instances
beidou-pilot --json script status
beidou-pilot --json snapshot
```

`status` 用于核对当前阶段、角色和版本。`--root/--instance` 用于核对既有身份，连接与其他实例保持原状。请求、结果和取消继续核对原生 `instance_id/run_id`。

每次重新接入先读取 `status`、`script status` 和 `snapshot`，确认现有角色、任务与原生身份。已有正确角色且已入图时，直接接续观察；已有活动任务时沿用它的 `script.id`，不重复 `open/start`、不抢占输入。其他操作者持有控制权时，先完成交接。

## 容器内登录与账号格式

`open` 完成或确认当前实例的登录。从任一工作树调用宿主入口时，角色配置都在主检出的 `private/workbenches/{dev,live}/NAME/config.yml`（`0600`）。下列容器内命令的 `ACCOUNT_PATH` 指本次 `$CLIENT_ROOT/account.json` 运行快照，不传 YAML 路径：

```bash
beidou-pilot --json open --account ACCOUNT_PATH
```

以下字段属于运行快照，文件权限必须为 `0600`：

| 字段 | 要求 |
| --- | --- |
| `username/password` | 非空字符串，不含控制字符；密码不放在命令参数或输出中 |
| `character_id` | 已有角色的真实正 int32 ID |
| `world/channel` | 工作台省略这两项，默认世界 0、第 1 频道 |

GUI 自动登录仅支持世界 0 和第 1 至 20 频道。`open` 要求已有真实 CID；首次登录和建角使用独立命令，经客户端内部路径完成：GUI 由原生桥在游戏线程调用原版客户端内部动作，不使用桌面键鼠坐标。GUI 建角仅支持空角色列表、`job=1` 和可打印 ASCII 角色名，外观候选须在当前界面实际核验。不存在的短 ASCII 用户名登录后会按注册流程创建账号；建议用户名不超过 10 个 ASCII 字符。没有真实 CID、停在首次声明、性别选择或空角色列表时，读[账号输入与首次登录](references/first-login.md)。

可选的 `open --server SERVER_PATH` 读取服务器 JSON，仅核对当前实例的服务器，不更换连接。必填非空字符串 `project/service/expected_image`，可选非空字符串 `network`；提供的字段必须与本实例登记一致。

成功需核对新鲜状态 `ready=true`、目标角色 CID/名称、频道、地图、位置与原生身份。账号认证成功是入图前置，入图以新鲜状态的完整核对为准。失败先读 `status` 和诊断；身份不符、`character_not_unique` 或未知首次阶段时保留现场，按实际结果处理。

## 按问题读取事实

先取 `snapshot`，再读取相关能力或领域：

```bash
beidou-pilot --json capabilities
beidou-pilot --json inspect scene
beidou-pilot --json inspect inventory
beidou-pilot --json bridge status
```

支持范围以本端 `capabilities` 和返回结果为准。未知资料保留未知，未支持能力明确报告；不从另一后端或服务器补造客户端事实。命令参数查 [CLI](../../../docs/CLI.md)，Lua 入口、只读领域、动作槽与错误查 [Tick Lua API](../../../docs/LUA_TICK_API.md)。

跨图路线只使用客户端原生只读查询 `beidou-pilot --json world-map route START_MAP GOAL_MAP`：需要当前实例已在运行，不启动或控制客户端；客户端与技能都不提供其他路线计算入口，结果按正常数据状态返回，不当作观察错误。

## 技能加点

技能前置不足由客户端在发包前拦截；开发服不校验该条件，其他服务端的行为不由此推断，不绕过客户端门禁。

确认角色、技能及明确的加点授权后，可用 `beidou-pilot --json skill-up SKILL_ID --points N`；`--points` 默认 1。逐点核对技能等级和 SP 后继续，失败时查看 `details.confirmed`。已观察成功的点会立即进行原生门禁核对；`fence_status` 为 `unresolved` 或 `unknown` 时该点已确认但门禁尚未确认，不重发该点，先按请求 ID 核对门禁。结果已发布但未知时先观察，不重放；可在同一运行实例用 `beidou-pilot --json skill-up-reconcile SKILL_ID --request-id REQUEST_ID` 只读核对（`confirmed`/`unresolved`），未决记录会阻断当前 run 的后续加点。重启不证明旧请求失败，不得自动重发。

当前目标是冒险家职业群：`100`–`522` 的祖先组技能及初学者技能 `1000`、`1001`、`1002`；其他职业群不在本阶段范围，GUI 会拒绝。完整范围、门禁与已知限制见 [CLI 技能加点](../../../docs/CLI.md#技能加点)。

## AP 自动分配

`workbenches/workbench dev/NAME auto-ap` 无参数，一次提交全部剩余 AP 的自动分配；支持范围以实际结果为准。返回 `unknown` 时先观察同一角色的属性和剩余 AP，不重复发起；不要修改数据库代替客户端操作。详见 [CLI](../../../docs/CLI.md)。

## 执行和取消 Lua

角色动作与持续脚本写在所属角色的 `scripts/`。`LUA_PATH` 可以是 UTF-8 单文件或含 `main.lua` 的目录包；`script describe/run/start` 的相对路径从 `/work/scripts` 解析，容器绝对路径也可显式使用。长期自备任务用 `script start LUA_PATH --continuous`，保留返回的 `script.id` 以便查询或取消。

```bash
beidou-pilot --json script start LUA_PATH --seconds 20
beidou-pilot --json script status
beidou-pilot --json script cancel --session SCRIPT_ID
beidou-pilot --json bridge status
```

- 有界执行使用 `--seconds N`；显式路径长期运行使用 `script start LUA_PATH --continuous`。`run/start` 必须指定路径，不能直接执行镜像 Bot 包。自备脚本请避开保留目录 `scripts/bot/`。
- 入图自动准备邮箱并常驻主控。角色 `config.yml` 的 `bot.management` 只列显式授权项，默认全关；启用 `sp` 或 `advance` 时须指定四转 `bot.target_job`。用 `pilot client status dev/NAME` 确认就绪后再投递。缺少组件时核对镜像，不从工作台找替代入口。
- 手动启动或复用主控用 `pilot action submit dev/NAME --json '{"action":"bot-start"}'`，默认持续运行；限时可传数字 `seconds`（0.001～4294967.295 秒）。按 `job.id` 查结果。维护交接由内部服务持租约续启，不要另发启动请求。
- 升级前先用 `script status` 核对已有会话。已识别的 Agent 主控用 `pilot client idle dev/NAME` 停止当前目标；遇到 `unknown_script_running` 先核实归属，仅按授权精确取消。核对放键、未决操作和交易收据后再切换镜像，保留角色配置和历史凭证。停止目标后主控仍可继续维护。即使人工取消无限期主控，监督进程也会在确认安全后恢复待命主控，不重放原目标。限时和自备脚本本身不自动重启。
- 取消只针对匹配的当前 `script.id`。核对同一 `instance_id/run_id` 的终态与会话级 `control_released`；全局 `held_keys` 可能仍包含其他会话的合法持键。旧会话 ID 只对应历史脚本。活动 Lua 期间普通 GUI 输入遇到 `input_busy` 时先确认控制者。
- `script run` 同步等待结果。`run/start` 等待期间收到 Ctrl+C/SIGINT/SIGTERM 只结束 CLI 等待；已发布任务继续由原生执行。等待超时或陈旧观察错误时，任务是否受理与停止以当前状态为准。先用 `script status` 核对当前任务与身份，不重放 `start`；主动取消使用 `script cancel --session`，再核对终态和放键。
- 脚本入口须声明 `main(context)`；需要调整调度或预算时在前导注释用 `@tick.*`。例如将下例保存为该角色的 `scripts/observe-tick.lua`：

```lua
local function main(context)
    if context.tick.index == 1 then context.game.log("观察开始") end
    if context.tick.index >= 5 then return "done" end
end
```

```bash
beidou-pilot --json script run observe-tick.lua --seconds 5
```

脚本受理、完成、放键和真实游戏效果分别核对，依据实际位置、HP/MP、库存或任务等事实判断。结果不明先观察，尤其不重放消费、奖励、加点和交易。脚本结束或取消会保留客户端。客户端关闭是另一项明确操作：`close` 返回 `host_lifecycle_required`，交由实例生命周期管理方关闭并核对退出。危险区域的有界任务结束后，先核对角色安全状态；需要移动至安全位置或关闭时，分别明确执行。

客户端 Python 只承担参数、脚本装载/取消和结果投影，角色控制策略使用 Lua。汇报分别说明准备、入图和实际动作结果；凭据和运行数据不写进源码、技能或项目记忆。

需要部署或从外部调用时，再读[部署与外部调用](references/docker.md)。
