# beidou-pilot

面向脚本和 AI 操作者的北斗游戏客户端工具：通过 Web 或 MCP 指挥机器人，用 tick Lua 编写持续动作，在原版 GUI 客户端里核对结果。

## 它能做什么

| 能力 | 状态 | 入口 |
| --- | --- | --- |
| 原版 GUI 客户端、登录、建角与实例生命周期 | 已交付 | `workbenches/workbench` |
| CLI 观察：角色、场景、背包、任务、同图玩家、通知 | 已交付 | `dev/NAME snapshot`、`inspect` |
| tick Lua：动作槽、预算、会话、取消与放键 | 已交付 | [Tick Lua API](docs/LUA_TICK_API.md) |
| 静态地形/导航数据、世界门户路线只读查询 | 已交付 | [CLI](docs/CLI.md) |
| 聊天导演与 MCP 共享怪物、道具、地图图鉴 | 已交付 | [pilot 游戏图鉴](docs/CLI.md#pilot-游戏图鉴)、[Web 工具](web/README.md#游戏图鉴) |
| 脚本目录包、模块装载、怪物与物理观察 | 已交付 | [CLI](docs/CLI.md) |
| Web 工作台控制台：绑定已有角色、按角色设置托管、组队、生命周期、日志、批量状态、noVNC 远程控制 | 已交付 | [web/README.md](web/README.md) |
| 按职业、等级、技能和穿戴装备选角，离线查历史 | 已交付 | [Web 角色档案](web/README.md#角色档案)、[Agent 查询](docs/CLI.md#只读查询工作台档案) |
| Web 与 Agent 统一委派客户端操作、作业查询和定向取消 | 已交付 | [pilot 操作与作业](docs/CLI.md#pilot-操作与作业)、[Web MCP](web/README.md) |
| tick Lua 私聊与队聊、当前队伍观察、原生组队指令、世界门户路线查询 | 已交付 | [能力边界](docs/CLIENT_LIMITATIONS.md) |
| Lua 内组队动作、玩家交易、运行时路线注入、手动 AP | 缺口 | [能力边界](docs/CLIENT_LIMITATIONS.md) |

能力以当前 `capabilities`、领域响应和真实结果为准。文档没有写到的能力不等于已支持。

伴游机器人使用随镜像发布的 Agent 主控进行跟随、狩猎和角色维护。普通任务只供查询，组队任务支持[废弃都市](bot/README.md#废弃都市组队任务)和[时空裂缝](bot/README.md#时空裂缝整局)；时空裂缝也可只接手[第八关](bot/README.md#时空裂缝第八关)。站位热力由独立只读会话采集。启动和操作见[机器人手册](bot/README.md)，组队任务、BOSS 等方向见[伴游机器人设计与路线](docs/COMPANION_BOT.md)。

## 它不做什么

- 不是游戏服务端：仓库不含服务端实现、数据库和存档。
- 不是外挂：客户端和账号都由自己提供，动作经原版客户端自身的内部入口执行，不向他人进程注入。
- 不是开箱即用的机器人：角色策略和玩法流程由使用者编写。

## 十分钟跑通

宿主需要 Bash、Git、Docker（含 Compose）和 jq；默认获取 CI 桥工件还需要已配置的 `gh`。宿主、本地工具和 Web 开发环境均需 Python 3.10+ 与 PyYAML 6。使用 [pilot](docs/CLI.md#pilot-操作与作业) 还需 Node.js 24、Web 依赖和可用的 Web MCP。

```bash
git submodule update --init --recursive
workbenches/workbench --help
```

再按[工作台指南](workbenches/README.md)准备主检出 `private/workbenches/config/`：`resources.json` 指向只读原版资源，`live.server.json` 和 `dev.server.json` 各指定本区服务器。角色按 `dev/NAME`（隔离开发服）或 `live/NAME`（常驻服）选择，整个角色目录挂载到容器 `/work`，账号绑定、职业目标和托管列表只写在角色根目录的 `config.yml`，权限为 `0600`。

已有账号和角色可在 [Web 创建工作台](web/README.md#创建工作台与托管设置)。**入图后主控常驻，新工作台默认关闭全部托管模块。** 旧角色先按[工作台指南](workbenches/README.md)停机迁移并核对授权，再用支持新配置的镜像启动。只想在当前地图打怪，先保存[仅狩猎](bot/README.md#按角色设置托管)，再启动。

核对工作台、启动客户端并查看现场：

```bash
workbenches/workbench list dev            # 找出可用角色
workbenches/workbench dev/NAME plan       # 核对目标，不启动任何东西
workbenches/workbench dev/NAME open       # 构建或复用镜像并入图
workbenches/workbench dev/NAME snapshot   # 读当前角色与场景
workbenches/workbench dev/NAME close      # 只关闭所属客户端
```

`open` 才需要 Docker 镜像和游戏资源。`rebuild --ref BRANCH` 用指定提交重建镜像，`script run FILE` 提交 tick Lua 脚本，两者都会改变状态；完整参数见 [CLI](docs/CLI.md)，操作与核对要点见 [使用指引](docs/PLAY_GUIDE.md)。

## 能看到什么

`snapshot` 与 `inspect` 提供的只读领域：

| 命令 | 返回 |
| --- | --- |
| `snapshot` | 当前角色、场景、领域摘要与引用 |
| `inspect scene` | 同图怪物与掉落，附完整标志 |
| `inspect inventory` | 背包、装备槽与消耗品 |
| `inspect quests` | 任务与原始进度串 |
| `capabilities` | 当前桥支持的观察与原生动作 |

未取得的字段返回 `null`，缺失的列表保持 `null`，不补齐、不猜测。字段语义见 [CLI](docs/CLI.md) 与 [Tick Lua API](docs/LUA_TICK_API.md)。

## 组件与文档

```text
workbenches/    宿主统一入口、部署说明与公开配置示例
cli/            容器内客户端服务、诊断命令、观察与测试
bot/            伴游机器人应用层 Lua 与宿主辅助
tools/          宿主工具：分区协调、狩猎分析、商店索引、格式检查
web/            Docker 部署的 Next.js 工作台控制台
docker/         GUI 客户端镜像、运行入口与独立开发服
shared/         lua-runtime/、img/、scripts/ 三份共用组件
beidou-ijl15/   原版客户端 DLL 工程与适配器
third_party/    固定上游依赖
docs/           产品文档、接口契约、路线与研究记录
```

Agent 用 `pilot` 经 MCP 查询现场、发起 Bot 作业并核对结果。`workbenches/workbench` 负责生命周期和底层诊断；自备脚本仍可通过它调用容器内的 `beidou-pilot`。

- [文档索引](docs/README.md)：产品文档、契约、路线与研究记录的分层入口
- [架构与支持范围](docs/ARCHITECTURE.md)：组件职责、容器与版本、外部资源
- [CLI](docs/CLI.md)、[控制协议](docs/CONTROL.md)、[Tick Lua API](docs/LUA_TICK_API.md)：命令与公开接口
- [使用指引](docs/PLAY_GUIDE.md)：AI 操作者的最小上手、核对与交接
- [开发约定](AGENTS.md)、[交付流程](docs/DELIVERY.md)：改动怎么做、怎么算完成

## 许可

项目采用 [AGPL-3.0-only](LICENSE)，第三方保留各自授权，详见 [NOTICE](NOTICE)。外部游戏客户端与素材不属于本项目软件许可范围。
