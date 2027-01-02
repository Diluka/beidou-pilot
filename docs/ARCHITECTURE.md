# 架构与支持范围

> 原生的无头客户端已在 2026-11-27 退役，当前只维护原版 GUI 后端（Wine + Xvfb 无头部署）。旧的双端能力表和差异记录只作历史参考，见[文档索引](README.md)。

## 代码职责

| 位置 | 职责 |
| --- | --- |
| `workbenches/` | 宿主入口、开发服装配与无私密配置示例；定位角色、按提交构建客户端、核验分区目标并管理容器 |
| `cli/beidou-pilot`、`cli/beidou_pilot/` | 容器内客户端服务和底层命令，复用原生观察、输入锁、脚本装载和结果投影 |
| `bot/` | 伴游机器人应用层：Agent 主控、调度与执行体、废都组队任务、时空裂缝整局与单独第八关、只读热力观察与共享原语；随 GUI 镜像构建 |
| `tools/` | 宿主工具：分区协调、狩猎分析、商店索引、格式检查 |
| `shared/scripts/` | 随镜像固定的 tick 示例与有界运动校准探针；不含内置策略或函数库。伴游机器人是用户/应用层，不在客户端内置 |
| `shared/lua-runtime/` | tick Lua 运行环境：调度、预算、只读领域、共享 player 状态机及输入生命周期 |
| `shared/img/` | 原版 `Data/**/*.img` 的只读解析库（`libbeidou-img.so`），Web 图鉴、CLI Catalog 与 GUI 镜像共用 |
| `docker/` | GUI 客户端镜像构建和容器启动；`dev-server/` 单独部署开发服 |
| `web/` | Docker 部署的 Next.js 宿主控制台；管理生命周期、CLI、日志、批量运行状态、认证 noVNC 会话和分区协调。常驻服和开发服的协调线程随 Web 自动启动，与 `tools/botfleet` 共用 [TypeScript 实现](../web/lib/fleet/engine.ts) |
| `beidou-ijl15/` | 北斗客户端 `ijl15.dll` 工程，新增桥直接实现共同契约，保留必要原生逻辑 |
| `third_party/` | 固定上游依赖 |
| `docs/` | 产品文档、接口契约、设计与路线、研究记录和交付流程 |
| `cli/test/` | 客户端离线合同测试 |

Python 在客户端容器内核对角色、会话和操作回执，提供原生观察、静态资料、脚本装载与取消，并处理主控让出输入后的单次事务。持续角色判断仍由客户端更新线程的 Lua 执行。

伴游机器人（跟随、组队、组队任务、BOSS、可选大模型）是建立在本工具之上的应用层，设计见 [COMPANION_BOT.md](COMPANION_BOT.md)。包已随 GUI 镜像构建（`docker/gui/Dockerfile` 复制 `bot/`），用纯 Lua 固定槽位文件邮箱；客户端内部不内置策略，入图后也不会自动进入战斗。

**数据帧决策引擎**根据最新现场判断目标、抢占、避险和恢复。用户脚本仍只有 tick Lua 一种运行时，前导注释 `@tick.*` 配置频率、单次预算和超限策略。Bot 按 Lua 指令数限制失控循环，调度停顿只延迟判断。每个会话有独立上下文，所有会话共享客户端唯一的 player 状态机；原版 GUI 在应用更新返回后推进。运行契约见 [Lua API](LUA_TICK_API.md#tick-环境)和[控制协议](CONTROL.md)。

**[工作流引擎](UI_WORKFLOW.md)** 负责把明确的界面操作落实到可观察的结果。主控交接时先放键，客户端在本次事务内调用可复用节点，按实际结果决定下一步、等待、重试或结束。交还控制权和结果后，由主控逐帧判断是否继续原目标。工作流不是第二个脚本运行时，CLI 不参与逐帧控制。

操作者通过 Web 或 [pilot 与 MCP](CLI.md#pilot-操作与作业) 委派 Bot；首次登录、自备脚本、诊断和紧急放键保留底层入口。游戏服负责游戏状态；仓库仅管理开发服的部署与访问入口，不包含服务端实现、存档或数据库。

## 容器、版本与控制生命周期

客户端交付为 GUI 镜像：Wine/VirtualGL、原版客户端运行副本和桥 DLL；镜像安装 Python CLI、辅助引擎、共享 Runtime、内置 Lua 与按连接使用的 `x11vnc`。运行中直接使用镜像内代码，进程与资源管理由宿主入口负责；x11vnc 不作为常驻服务启动，也不暴露容器网络端口。

宿主入口按 `live/NAME` 或 `dev/NAME` 选择角色，绑定该分区的服务器。每个角色有自己的 `default` 实例，角色根目录的 `config.yml` 只保存账号、可选职业目标与托管列表。新实例解析 `ref`（默认 `main`）并用对应 Git 树和固定子模块构建或复用镜像；GUI Compose 使用当前宿主启动器的版本。运行登记记录实际源码、镜像、目标、角色和 `run_id`；已有实例继续使用启动时的镜像。

常驻服与半常驻开发服的网络和数据独立，客户端只连接本分区已核验的目标。`server dev up|stop|status|cli` 管理开发服；角色 `close` 不会停服，开发服日常停服保留数据。

每个工作目录拥有自己的 `default` 容器、角色级持久 Wine 前缀、运行目录、桥和控制锁。原生 `instance_id/run_id` 保证请求、取消与结果属于本次运行；真实断线或错误会退出并保留事实。

容器入口从本次 `CLIENT_ROOT=/work/runtime/default/RUN_ID` 读取 `account.json`、`server.json`，生成内部资源映射与 `state/container.json`，随后交给 GUI bootstrap。启动时将授权模块与职业目标投影到 `/work/bot/management.state`，不含账号。运行中由客户端服务循环刷新这份投影，排障查本次运行的 `client-service.log`。Lua、快捷操作与原生桥按同一份投影执行，缺项不授权。容器内 CLI 通过登记、进程和原生桥直接观察、执行桌面原语与登录。`open` 完成或确认本容器入图，进程已由宿主启动器创建。

宿主启动器负责 Docker 构建、创建和正常关闭。`close` 经 Docker SIGTERM 让镜像内 GUI bootstrap 取消、放键并退出，核对 `Running=false/Pid=0` 后保留日志并回收所属容器；容器内 `close` 明确返回 `host_lifecycle_required`。生命周期锁独立于 Lua 输入锁，活动脚本期间仍可正常关闭。

中断宿主命令时，启动器按本次执行 token 向对应容器内 CLI 转发信号。`script run` 的结果等待和 `script start` 的受理等待被中断时，仅结束本次等待；等待超时或观察失败时，已发布的原生任务继续运行。脚本会话继续由客户端 Runtime 持有，其执行期限与原生停止规则独立于 CLI 等待。结果未知时先用 `script status` 核对当前任务及 `script.id`，再决定是否重新启动；需要取消时显式 `script cancel --session SCRIPT_ID`，并核对同一原生身份下的终态与放键。客户端关闭另用 `close`。

[GUI Dockerfile](../docker/gui/Dockerfile) 以根上下文构建客户端镜像，[GUI Compose](../docker/compose.yaml) 装配设备、只读资源与角色工作目录。开发服部署与客户端镜像分离，见[工作台指南](../workbenches/README.md)。

GUI DLL 由 Windows/MSVC、SDK 和匹配 Detours 库构建。镜像默认通过 `gh` 获取所选提交成功 CI 的 DLL 与清单，也可用 `--skip-ci` 复用相容的本地桥缓存。启动器核对原生构建输入，匹配后接受。

### 本次运行的客户端服务

每个 GUI 容器在自己的运行目录创建 `state/client.sock`，不开放网络端口。[Web 客户端](../web/lib/client-service.ts) 根据当前绑定和运行登记连接这个 Unix 套接字。[容器服务](../cli/beidou_pilot/client_service.py) 核对分区、容器、镜像、运行号和角色，单个连接只接一份结构化请求。操作菜单由[业务函数](../cli/beidou_pilot/client_actions.py)限定，不接受脚本路径、命令行或调用者指定的角色根目录。

实时状态、主控就绪和目标列表在一次查询中取得。主控与心跳必须匹配才标为就绪；换图、重入或更换主控后不沿用旧目标。正常交接中有原生收件凭证时仍可发令，过场时只能发不依赖当前地图的指令。`deferred` 作业只按原请求号回读邮箱凭证，不重复投递。移动、战斗和狩猎写入邮箱后立即上报客户端请求号，终态另行核对；停止请求可在原操作等待期间受理。派发后断线记为未知，不重发。没有服务时只通过宿主核对实例状态，旧镜像须重建后才能接单。

任务收件和只读路线查询在同一服务进程内独立运行。涉及独占租约、窗口交易和主控交接的监督器保留独立进程，避免其租约环境影响普通操作；它直接调用共享查询函数，服从原有等待期限。需要独立超时的写事务、录制和桌面输入继续使用独立进程。可选协作进程的退出不影响单机运行。

### Web 宿主控制面

导演和 MCP 分为协议接入、[工具定义](../web/lib/tools/README.md)和业务服务三层。角色、队伍、任务、同图场景和当前活动查询由同一注册表生成，导演按本轮收件人合并取样，MCP 按工作台取样。导演在本地执行查询，不连接管理端 MCP，也不具备工作台操作权限。

[游戏图鉴](../web/README.md#游戏图鉴)同样使用共享注册表，但没有角色上下文。Web 在独立的本地 Python 进程中按批读原版 IMG，以标准输入传递结构化查询；不连接工作台、游戏服或外部资料库。查询文字不进入进程参数。Web 镜像编译本平台的解析库，Python 模块取自挂载检出，资料从主检出资源配置指向的只读目录读取。图鉴只返回允许的游戏字段和来源类别，底层 `inspect` 才列出文件路径与哈希。

**同一项能力共用实现，提供工具即授权。** 浏览器和 Agent 分别通过会话 API 与 HTTP MCP 访问角色档案和[统一操作服务](../web/lib/operations.ts)，不另设调用者权限表或逐次审批。浏览器与 MCP 共享动作解析、工作台互斥、作业编号、回执和定向取消；MCP 不提供任意 CLI 或画面点击透传。连接认证、工作台绑定、运行身份和数据时效用于确认调用方与事实归属。导演只接入查询与原对话发言，不开放新动作。

[后台采集](../web/lib/catalog/collector.ts)独立于页面、机器人和协调锁。主检出的分区目录确定工作台，实例列表、运行登记和新鲜桥快照共同确认角色。定向读取技能、装备、频道前后核实归属。每区独立保存最新一批档案，查询只对候选绑定复核文件元数据，不扫描角色目录、不解析交接文档、不唤醒客户端。档案不能用于授权接管或代替现场验收。

[`web/`](../web/README.md) 是单宿主、单进程的 Next.js 管理控制面。浏览器经随机、可撤销的 HttpOnly 会话访问；随机会话 ID、作业安全摘要和控制令牌指纹由单进程原子写入宿主私有状态目录，重启后恢复，未完成作业转为 `unknown`，不恢复执行或重发。运行中的 Bot 操作直接交给客户端服务，不经 Shell 或命令行子进程，Web 不直接写动作邮箱。生命周期和诊断仍以参数数组调用 `workbenches/workbench`。Docker socket、`private/workbenches/`、账号内容和外部资源路径不进入 Agent 响应。作业输出仅由登录控制台按需读取；Agent 只取得安全摘要。启停和维护按工作台互斥。等待控制指令的回执不阻塞新目标；移动、战斗和狩猎的定向取消必须匹配客户端原请求号。

Web 本身也用 Docker Compose 部署在工作台宿主。因为工作台会把绝对路径交给宿主 Docker daemon，主检出、`gui_client` 和 `game_data` 必须以宿主相同绝对路径挂入控制容器；Docker socket 和 render 设备属于明确的高权限部署边界。默认端口不绑定宿主 IP，控制令牌来自 Compose secret 文件，会话存储使用仅宿主运行用户可读写的独立绑定目录；对外暴露时须置于 TLS、可信反向代理或 VPN 之后。该控制面不适合无状态 serverless 平台。

Web 主按钮在工作台未运行时调用 `open`，运行时调用 `rebuild`。`rebuild --ref REF` 默认先解析本地 ref、准备并核验镜像，再取得角色生命周期锁，正常关闭旧实例并启动目标版本。取消「重新构建」时传入 `--reuse-image`，优先用本工作台现用或上次使用的镜像，不比较所选版本；缺少镜像时仍按 ref 准备。重启省略 ref 时使用 `main`；不保存版本选择，也不自动 fetch。`preview` 保留为活动容器 Xvfb 根窗口的单帧 PNG 接口；主界面的实时画面改由认证 noVNC 提供，因此不再周期替换 `<img>`，避免轮询闪烁。

常驻自动转职、自动补给传送在最终提交前中断，或常驻主控无法解除阻塞对话并以 `dialog_blocked` 放键退出时，监督进程用 `state/workflow-restart.request` 通知 Web，内容仅为本次运行号。若放键终态明确交出有效猎令，先将其写入本运行的 `state/workflow-hunt.json`。只有 `rebuild --reuse-image --if-run RUN_ID` 可在启停锁内核对原镜像、绑定及运行，停稳后核对授权版本、停止和新收件，再为直接后继签发一次 `workflow-resume.json`。首次发布前消费，明确未受理才可重试。手动启动、普通重建及换号不读历史续跑。Web 只记录可信自动后继与原猎令编号的对应关系，定向停止仍交给当前客户端核实。自动重启需要配套 Web 和工作台，客户端不自行操作 Docker。

生产自定义服务器在同一 HTTP 端口接受 `/api/workbenches/{live|dev}/NAME/remote` WebSocket。握手必须同时通过 HttpOnly 会话与精确 Origin 校验；同一工作台可以建立多条独立连接。服务器为每条连接以固定参数执行宿主 `remote` 命令；GUI 容器按连接启动 `x11vnc -inetd`，通过 `docker exec -i` 标准流和容器内 Unix `socketpair` 传输 RFB，不监听或发布 VNC/TCP 端口。网关分别跟踪每条 WebSocket 的 RFB 输入字节流，正常断线时按顺序补发该连接仍按下的键鼠释放帧，再用内部长度帧的零长度控制消息让对应 x11vnc 收到 socket EOF；残缺输入流同样结束当前会话，不阻塞其他连接。远程会话不取得 `maple-input.lock`，不检查活动 Lua 或残留按键，也不在退出时全局释放 X11 键鼠；多个远程窗口及 CLI/Lua 输入按实际到达顺序共同作用于显示。剪贴板保持禁用，会话失效或令牌轮换仍会关闭对应控制连接。

## 外部资源与配置

游戏资源不随源码或镜像分发。GUI 运行时静态查询与 Python Catalog 共用原版 `Data/**/*.img`；`libbeidou-img.so` 只读取属性和几何元数据，不保留像素或音频内容。

宿主从主检出目录的 `private/workbenches/config/resources.json` 读取外部路径；开发 worktree 共用该配置，相对路径按配置文件目录解析。配置只保留必要的原版数据目录与 GUI 客户端目录：

```bash
workbenches/workbench dev/NAME resources-check
```

`resources-check` 将配置的原版 `Data/` 以只读方式挂入无网络短时容器，不需要服务器或账号。原件保持只读，`private/` 中的真实配置与数据不纳入 Git。

| 字段 | 用途 |
| --- | --- |
| `game_data` | 原版 `Data/` 目录，只读挂到 `/data`，供运行时节点视图与静态查询共用 |
| `gui_client` | 匹配 V17 的外部原客户端目录，只读挂到 GUI 容器 `/client` |

角色目录整体读写挂载到 `/work`。账号来自该目录 `config.yml` 的 `account`，目标来自主检出 `private/workbenches/config/` 中所属分区的 `live.server.json` 或 `dev.server.json`，不从角色配置选服。本次快照保存在 `/work/runtime/default/RUN_ID/`，`CLIENT_ROOT` 指向该目录；Wine 前缀的宿主数据固定在 `/work/runtime/default/prefix/`，启动器将其覆盖挂载到本次 `$CLIENT_ROOT/runtime/prefix`，只由此角色的 `default` 实例串行复用。容器入口在本次运行根的 `config/resources.json` 生成资源映射，`MAPLE_RESOURCES_CONFIG` 指向该文件；`gui_dll` 固定为 `/opt/beidou-pilot/native/ijl15.dll`，清单登记在该运行根的 `state/agent-bridge-build.json`。配置、角色记录和运行数据均不进入镜像。字段与入口见 [CLI](CLI.md)。

GUI 保留 `/client` 只读挂载用于启动原版客户端；原版 `Data/` 另以 `/data` 只读挂载，Python Catalog 与 GUI 从同一配置读取。客户端运行副本的 `Data/` 仍映射到原件，不写入资源目录。

用户 Lua 随所选角色目录挂载；脚本命令从 `/work/scripts` 解析相对路径，也接受显式容器绝对路径。内置 `shared/scripts/` 只含随镜像固定的 tick 示例与运动校准探针。

名称、物品恢复属性、NPC 范围和地图地形由同一个 `Catalog` 投影，现有 `inspect` 与静态查询共用；tick 脚本通过 `context.scene` 读取本图地形。Catalog 通过镜像内打包的 `libbeidou-img.so` 查询属性、Canvas 尺寸、origin、帧时序和几何，不读取像素或音频。结果列出实际消费的 IMG 路径及 SHA256；`resource_version=null` 表示没有可证明的游戏版本，客户端版本另行核对。Map 类别按资源目录中的 `Map002/`、`Map/` 顺序选择；缺少文件或链接目标时保留未知。

原版 GUI 在本次 `$CLIENT_ROOT/client` 组装运行副本：复制原客户端的运行文件，`Data/` 链接到只读 `/client/Data`，再用镜像内已核验的桥替换运行副本中的 `ijl15.dll`。原客户端目录保持只读，运行副本使用独立运行文件。图片库 `2ijl15.dll` 仍是桥接 DLL 的运行依赖，必须保留。

宿主工作台整体挂为 `/work`，本次实例运行根为 `/work/runtime/default/RUN_ID`。GUI 的 Wine prefix 仍使用 `$CLIENT_ROOT/runtime/prefix`，但该路径由 Compose 单独 bind mount 到稳定的角色目录 `/work/runtime/default/prefix`；日志与桥位于 `$CLIENT_ROOT/runtime/runs` 和 `$CLIENT_ROOT/runtime/bridge`。旧布局最后一次运行的前缀在正常关闭、下一次启动或清理时取得生命周期锁后原子迁移；`workbenches/cleanup-runtime` 默认预览、显式 `--apply` 才删除非活动历史目录。GUI 生成文件允许容器内 `1000:1000` 读写。GUI 使用 `DISPLAY=:97`、Xvfb/窗口管理器、VirtualGL EGL 和 `/dev/dri/renderD128`；原资源只读、硬件初始化及真实游戏效果分别验收。

GUI 准备和统一入口见 [CLI](CLI.md#原版-gui)。

## GUI 能力

| 能力 | 当前支持 |
| --- | --- |
| 已有角色登录、退出、状态与实例管理 | 每工作目录独立容器；账号配置指定已有角色；首次登录和建角由原生桥完成 |
| 阶段、角色、场景、背包、装备、金币与技能记录 | 原生观察 |
| 同图其他玩家观察 | 原生用户池；含场景引用、角色标识、显示名、等级、位置与朝向 |
| 任务观察 | 当前原生任务对象 |
| 方向与动作意图（移动、跳跃、普攻、技能、拾取、用药、窄化换装） | tick Lua `player` 动作槽；换装绑定已观察实例引用和唯一目标负槽 |
| 消费物品 | tick Lua `player.use_item` 持续使用消费栏物品意图；是否实际使用须按库存与具体效果核对，原版客户端和服务端可拒绝 |
| 回城卷轴 | tick Lua `player.return_scroll` 一次性原生事务；只允许来源 `100030000`，通用卷 `2030000` 或旧版射手村卷 `2030004`；按新场景与目标地图 `100000000` 确认，不进入恢复品重复节奏。是否选用卷由导航决定 |
| 超级传送 | 跨图按托管权限规划，脚本中心选择目的地并核对实际落点；不改变普通门户的静态路线查询 |
| 自定义移动、战斗与交互脚本 | 由用户 tick Lua 按场景能力组合动作 |
| 原始按键 | 原版扩展 |
| 按 ID 技能与方向同窗保持 | tick Lua `player.skill` 持续意图；原生规则决定实际施放 |
| 单场景连续狩猎 | 无内置策略；需要时由用户 tick Lua 或伴游机器人实现 |
| 服务端目标HP百分比 | 当前未知 |
| 普通装备穿戴、替换 | 人工 CLI 保留原版 GUI 背包路径；常驻 bot 对实际实例属性、有效期和武器攻速完整、当前可穿且严格更优的唯一槽位装备先持久化防重放 fence，再调用原版原生移动方法，并以目标指纹、引用作用域及源 object_ref 消失共同确认 |
| 正常复活 | CLI 与 tick Lua 以已知 HP=0 为准提交一次请求；原版确认按钮只操作一次，并核对同角色 HP、地图与位置有效，CLI 另确认窗口消失 |
| 通用控件交互 | 原版 GUI 激活当前引用 |
| AP 自动分配 | CLI 或 tick Lua 无参数直接调用原版 Auto Assign workflow；不打开窗口或发送快捷键，不支持的版本明确拒绝 |
| 装备/AP/SP 养成 | Agent 通过同一个[换装模块](../bot/lib/equipment/init.lua)完成登录自检、新装备比较、装备需求和安全穿戴。补给按需求、预算与授权安排行程。职业链负责加点，不提供手动 AP |
| 聊天与队伍 | 独立 [NativeParty](../beidou-ijl15/ezorsia/NativeParty.cpp) 处理自动接受、邀请、退队和解散；Web 和 MCP 共用[队伍操作](CLI.md#游戏队伍)。GUI 的 tick [context.chat](LUA_TICK_API.md#游戏聊天) 收发私聊和队聊；`game.character.party` 只读队号、队长、成员 ID 和本地代次，Lua 没有组队动作 |
| 必要 GUI 窗口 | 原版 GUI 命令内部使用背包等必要窗口；只提供 `ui read` 读取 |
| 内容专属 NPC 命令、快捷键、普通商店 | 专属对话与快捷键走既有 GUI 工作流；普通商店开关和买卖走串行的游戏线程原版语义函数，不依赖桌面或图形输入。[买卖模块](../bot/lib/trade.lua)核对窗口、授权、报价、库存及余额，未知交易不重放 |
| 截图、录制 | 当前游戏窗口采集 |

支持范围以 `capabilities`、领域响应及当前命令实际结果为准。缺能力明确拒绝，未知值保持未知，服务端或其他客户端的事实另行核对。

tick Lua 以只读领域获取上表已有原生观察，覆盖角色、场景、背包、任务以及 GUI 的对话、商店和快捷键读数；观察结果保留本端来源、支持状态与时效。原生观察、CLI 工作流与 tick 动作仍是不同的支持面：普通商店由 CLI 发布游戏线程原生生命周期/交易请求，普通任务只供查询，废都组队任务和时空裂缝由 Agent 通过限定的 NPC 对话和现场观察推进。领域支持差异以 [tick API](LUA_TICK_API.md#独立只读领域) 为准。

时空裂缝由[主控](../bot/lib/agent/lpq.lua)核对报名、原队身份与托管条件，[执行体](../bot/lib/lpq/run.lua)按实际换图推进关卡。整局与第七关进入第八关的单关任务共用九箱策略，只有整局继续首领战和领奖。Web、MCP 和 `pilot` 共用报名作业，不在客户端服务中编排关卡；操作和完成条件见[时空裂缝整局](../bot/README.md#时空裂缝整局)。

会增加操作成本的现有边界和下一步能力建设见[客户端能力边界](CLIENT_LIMITATIONS.md)。那里只描述当前能力与缺口，历史 Issue 只作背景引用；伴游机器人的阶段计划见[COMPANION_BOT.md](COMPANION_BOT.md)。

GUI 通过原版客户端用户池提供 `scene` 的 `players`。tick 脚本可在有界场景内组合基础移动、跳跃与攻击；通用寻路、组队、聊天和完整自主日程属于应用层/后续能力，不在客户端内置。物理与技能效果按原版客户端规则判定。同服多账号容量和长期压力需要单独验证。

## 验证与镜像交付

离线合同、镜像构建和实际游戏结果分别判断。IPC 对端测试覆盖请求与取消；命中、掉落、存档和长期稳定性以真实客户端结果为准。开发服可准备并记录与验收匹配的场景；常驻服按角色自然进度使用。退出后核对所属资源及必要存档。

客户端构建使用 `workbenches/workbench dev/NAME build` 或对应的 `live/NAME`；镜像按所选 Git 提交交付。依赖来源和更新规则见 [DEPENDENCIES](DEPENDENCIES.md)。
