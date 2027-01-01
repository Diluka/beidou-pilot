# 业务地图

这套地图面向客户端操作者（包括 AI）、Lua 策略作者和客户端维护者，按当前实现承担的业务责任组织。它主要描述客户端工具的现有业务边界，不是产品路线图；伴游机器人是建立在这些领域之上的应用层，设计与阶段见[伴游机器人设计与路线](../COMPANION_BOT.md)。机器人不伪装成客户端内建能力，但已实现且会独立改变角色结果的应用策略以单独的应用层流程记录。每个领域的 YAML 定义一个独立领域根，各领域共同组成一张 Semantic Atlas 图；跨领域共享概念只在拥有方定义一次。

地图提供业务导航和调查线索。行为判断仍需回到锚点所指的当前源码、测试及正式文档；这里不记录账号、角色运行数据或实际游戏验收结论。

## 领域与责任

| 领域 | 受益者与可依赖的结果 | 拥有的决定及生命周期 | 地图 |
| --- | --- | --- | --- |
| 客户端会话与实例 | 操作者连接已核验目标的已有角色，并只关闭所属实例 | 目标/profile 核验、实例登记及身份；新建或匹配复用、入图等待、持续运行、关闭与退出归档 | [client-session.yaml](client-session.yaml) |
| 外部资源与静态资料 | 维护者准备客户端输入，消费者查询已知名称、物品和地形 | 外部资源路径、共享 IMG 解析、原件只读、GUI 运行副本与静态资料缺失语义 | [game-resources.yaml](game-resources.yaml) |
| 游戏事实观察 | 操作者和 AI 读取带来源、身份及时效的本端事实 | 原生领域请求、能力声明、快照及短引用；取样、不可用/不支持、过期与上下文变化 | [game-observation.yaml](game-observation.yaml) |
| Lua 脚本执行 | 策略作者运行、观察和取消指定实例中的 tick 脚本 | 会话、档位调度与输入所有权；装载、等待、取消、终态及真实放键 | [script-execution.yaml](script-execution.yaml) |
| 动作意图与效果确认 | 脚本作者通过 tick Lua 提交方向与动作意图并核对结果 | 共享 player、独立输入槽、运动观察、所属输入释放与效果边界；不提供寻路或内置打法 | [field-play.yaml](field-play.yaml) |
| 世界交互与交易 | 操作者处理当前 NPC 正文和普通商店买卖 | 对话选择、当前窗口上下文、报价与交易结果核对；打开、推进、需决策时停下、买卖及关闭 | [world-interaction.yaml](world-interaction.yaml) |
| 角色维护 | 操作者维护装备、复活、快捷键与养成 | 复活确认、装备槽和职业链、AP 与 SP 的结果核验 | [character-care.yaml](character-care.yaml) |
| 主控维护 | 角色照料、换装、指导书兑换、扩格、补给、清包与购装 | 现场需求、交易保护、返程和恢复条件 | [agent-care.yaml](agent-care.yaml) |
| 伴游机器人应用策略 | 自动待机、跟随、导航、狩猎与组队任务 | 目标切换、避险、移动与战斗；废都入场、交证、站位、领奖和离场；时空裂缝报名、跟队分房、交票、九箱验题、首领战与领奖回大厅 | [companion-bot.yaml](companion-bot.yaml) |
| 持续狩猎 | 角色独立选场，或与同图互见的实际游戏队友动态分区 | 选场、动态改道、入区、边界补位与退队或失联后恢复独立狩猎 | [hunt.yaml](hunt.yaml) |
| 队伍协作 | 同一任务的成员分图取证和重新集合 | 尝试隔离、就绪撤回、唯一提交与未知结果复核；不代表真实副本通关 | [cooperation.yaml](cooperation.yaml) |
| Web 工作台控制台 | 浏览器操作者通过认证界面查看和控制单宿主工作台 | 游戏队伍和同图玩家列表、快捷动作与作业；登录会话、工作台 API 和远程控制的认证边界 | [web-console.yaml](web-console.yaml) |

GUI 与常驻原生事务共同构成角色维护支持面。Lua 执行管理通用控制生命周期，动作领域决定意图与效果边界；世界交互处理当前正文与交易，角色维护决定特定角色变更的确认方式。

游戏服务器拥有真实游戏状态和不可逆结果，服务端与数据库业务由游戏服务器承担。Docker、外部原客户端及第三方引擎是协作者；图中只描述本仓库可证实的集成责任。

## 从使用场景检查覆盖

下面从公开入口和状态变更出发检查覆盖，完整性按业务责任核对。

| 场景或生命周期责任 | 归属与关键源码 | 地图表达或范围说明 |
| --- | --- | --- |
| 按分区角色新建、复用或拒绝不匹配的目标 | 客户端会话；[宿主入口](../../workbenches/workbench)、[工作台指南](../../workbenches/README.md) | `live/NAME` 与 `dev/NAME` 各绑定本区目标；不跨区回退，每个角色使用自己的 `default` 实例 |
| 活动 Lua 期间关闭、保存退出原因 | 客户端会话；[宿主入口](../../workbenches/workbench)、[instances.py](../../cli/beidou_pilot/instances.py) | 关闭仅回收所属客户端，不停止服务器；Lua 结束也不关闭容器 |
| 配置、只读核验原版 IMG 与装配 GUI 副本 | 外部资源；[架构资源说明](../ARCHITECTURE.md#外部资源与配置)、[prepare-client.sh](../../docker/gui/prepare-client.sh) | 运行时资源读取和运行副本操作；原件保持只读 |
| 名称、NPC 点击范围、地形和物品恢复类型查询 | 外部资源；[catalog.py](../../cli/beidou_pilot/catalog.py) | 静态查询和资料数据；缺资料保持未知，实时对象以现场观察为准 |
| 查询本端领域、能力、快照及持续观察 | 游戏事实观察；[observations.py](../../cli/beidou_pilot/observations.py)、[snapshot.py](../../cli/beidou_pilot/snapshot.py)、[cli.py](../../cli/beidou_pilot/cli.py) | 观察操作和快照流程；CLI 观察面与 Lua 状态面分别判断 |
| tick 文件或目录脚本包运行、会话状态查询与取消 | Lua 执行；[bridge.py](../../cli/beidou_pilot/bridge.py)、[cli.py](../../cli/beidou_pilot/cli.py)、[TickRuntime.cpp](../../shared/lua-runtime/TickRuntime.cpp) | 执行与取消流程；相对路径从所选角色的 `/work/scripts` 解析，按 script.id 定位会话 |
| tick 目录脚本包按 require 装载模块 | Lua 执行；[cli.py](../../cli/beidou_pilot/cli.py)、[TickRuntime.cpp](../../shared/lua-runtime/TickRuntime.cpp)、[LUA_TICK_API.md](../LUA_TICK_API.md) | 包根由 CLI 发布、模块按源路径直读；会话可查实际装载来源，错误归属模块与行号，单文件行为不变 |
| 取消、期限到达、错误及输入释放 | Lua 执行；[TickRuntime.h](../../shared/lua-runtime/TickRuntime.h)、[TickRuntime.cpp](../../shared/lua-runtime/TickRuntime.cpp) | 所有权和效果边界；会话取消、容器关闭分别拥有生命周期 |
| 方向与动作意图提交及运动观察 | 动作领域；[LUA_TICK_API.md](../LUA_TICK_API.md)、[shared/scripts/examples](../../shared/scripts/examples/) | 共享 player 与独立输入槽；派发、动画与游戏效果分别判断 |
| 打开 NPC、推进对话、当前引用操作和窗口焦点 | 世界交互；[dialogs.py](../../cli/beidou_pilot/dialogs.py)、[ui.py](../../cli/beidou_pilot/ui.py) | 当前上下文与对话流程；任务、奖励与文本输入的选择由操作者确认 |
| 买卖、数量框和关店 | 世界交互；[shop.py](../../cli/beidou_pilot/shop.py) | 普通交易和关闭流程；库存与金币双确认，未确认时先观察 |
| 人工换装、自动装备升级、复活与快捷键绑定 | [角色维护](character-care.yaml)；[装备判断](../../bot/lib/equipment/init.lua)、[人工换装](../../cli/beidou_pilot/items.py)、[快捷键](../../cli/beidou_pilot/hotkeys.py) | 人工 GUI 操作和主控换装分别确认；未来可用或未知装备默认保护 |
| 按现况补给、清包、购装及返程 | [主控维护](agent-care.yaml)；[补给计划](../../bot/lib/supply/plan.lua)、[交易核验](../../tools/BOT_SUPPLY.md) | 每轮核实实际库存、价格与回执；历史未决和保留装备仍受保护 |
| 闲时兑换指导书与扩充消耗栏 | [主控维护](agent-care.yaml)；[闲时决策](../../bot/lib/agent/manuals.lua)、[窗口与到账核验](../../cli/beidou_pilot/quick_manuals.py) | 领书、兑换和扩格授权独立；按三栏空间限量，扩格另核点券与实增格数 |
| 常驻分配 AP 与 SP | [职业模块](../../bot/lib/profession/init.lua)、[AP 核对](../../bot/lib/profession/ap_guard.lua)、[技能分配](../../bot/lib/profession/skill_allocator.lua) | AP 使用原版自动规则，不要求目标；SP 与转职共用四转目标，逐点确认，未知不重放 |
| 野外待机与击飞后重选 | [主控待机](../../bot/lib/agent/idle_refuge.lua) | 持续空闲后找平台或绳内点，随时让出控制；无路线时停止移动 |
| 普通任务查询 | [观察流程](game-observation.yaml)、[列表查询](../../cli/beidou_pilot/quest_supervisor.py) | `inspect quests` 查看原始记录；`pilot client quests dev/NAME`、Web 与 `#任务` 查询列表，静态条件符合不保证现场可接 |
| tick 动作槽中的技能、恢复品与回城卷轴 | 动作领域；[LUA_TICK_API.md](../LUA_TICK_API.md)、[TickRuntime.cpp](../../shared/lua-runtime/TickRuntime.cpp) | 技能和恢复品提交持续意图；已验证回城卷轴走独立一次性事务，消耗、恢复与换图均由现场观察确认 |
| 有限命令批次 | 既有领域入口；[cli.py](../../cli/beidou_pilot/cli.py) | 批次是同实例的有限编排，遇错即停；按键与技能命令已退役，动作写 tick Lua |
| 截图及有界录制 | 观察支持；[desktop.py](../../cli/beidou_pilot/engines/desktop.py)、[record.py](../../cli/beidou_pilot/engines/record.py) | GUI 画面证据 |
| 旁观录制一张地图 | 游戏事实观察；[旁观录制地图](../CLI.md#旁观录制地图)、[map_recording.py](../../cli/beidou_pilot/map_recording.py) | 不裁剪本端场景，保留打怪广播、时间与采集缺口 |
| 创建工作台与确认托管设置 | [Web 工作台](web-console.yaml)、[托管权限](companion-bot.yaml)、[配置读取](../../bot/lib/config.lua) | 绑定已有角色，按分区和工作台独立保存；入图前先设置，运行时以主控回报为准 |
| Web 控制台登录、重启恢复与退出撤销 | Web 工作台控制台；[auth.ts](../../web/lib/auth.ts)、[session route](../../web/app/api/session/route.ts)、[compose.yaml](../../web/compose.yaml) | 随机 HttpOnly 会话持久化到宿主私有状态目录；重启后恢复，页面打开时续期，主动退出或令牌轮换撤销 |
| 镜像构建、CI 和依赖维护 | 工程交付支持；[workbench](../../workbenches/workbench)、[CI.md](../CI.md)、[DEPENDENCIES.md](../DEPENDENCIES.md) | 工程交付支持，游戏结果由各业务领域负责；客户端交付统一经版本化镜像入口 |

## 阅读与查询

查看单个角色这轮 Hunt 的收益、时间和平台分布，见[狩猎分析](../HUNT_ANALYSIS.md)及[持续狩猎流程](hunt.yaml)。

查看协调器是否在线、哪些角色实际参加分区，见[工作台协调状态](web-console.yaml)和[持续狩猎](hunt.yaml)。浏览器只观察，后台协调不依赖页面保持打开。

从仓库根运行已安装的 Semantic Atlas CLI：

```bash
semantic-atlas search "取消脚本并确认释放输入" --repo "$PWD"
semantic-atlas context script-execution --repo "$PWD"
semantic-atlas context world-interaction --repo "$PWD"
semantic-atlas validate --repo "$PWD"
semantic-atlas web --repo "$PWD" --no-open
```

`search` 返回候选概念；按业务含义选择稳定 ID 后用 `context` 查看所属领域、协作者、源码锚点及相关分支流程。Viewer 按领域根切换，并保留跨文件的外域邻居。查看命令输出的本地地址即可打开交互地图。

需要独立 HTML 时，按开发目录约定将产物放入忽略的任务目录：

```bash
mkdir -p tmp/business-map/artifacts
semantic-atlas render --repo "$PWD" \
  --output "$PWD/tmp/business-map/artifacts/business-map.html"
```

## 维护边界

- 依据当前源码、合同测试和正式文档维护，功能状态以已交付实现为准。新增独立责任再增加领域；同一责任下的细化使用能力、场景和操作。
- 关系在 `from` 节点所属文件维护，流程与所属场景同文件；概念 ID 跨文件唯一，业务身份未变时保留 ID。
- 操作优先绑定 `file` 与已核实的函数/方法名；数据和长期规则使用文件或文档锚点。路径和符号是导航线索，修改前以当前实现为准。
- 改动后校验完整图并检查对应 Viewer 领域和流程，同时复核本页的场景覆盖。结构合法性与业务结论准确性分别审查。
- 支持矩阵和未知语义以 [ARCHITECTURE.md](../ARCHITECTURE.md)、[CLI.md](../CLI.md)、[LUA_API.md](../LUA_API.md)、[CONTROL.md](../CONTROL.md) 及当前 `capabilities` 为准；tick 示例遵循 [shared/scripts/AGENTS.md](../../shared/scripts/AGENTS.md)。
- 地图只记录已核实事实；真实游戏与资源转换的结论由对应验收记录提供。纯文档维护按仓库简易流程交付，游戏效果以真实试用为准。
