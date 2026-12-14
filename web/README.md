# 北斗工作台 Web 控制台

该 Next.js 应用把宿主 [`workbenches/workbench`](../workbenches/workbench) 和 [`tools/botctl`](../tools/botctl) 暴露为经过认证的本机管理界面。它用于列出角色工作台及运行状态、启动、重启或退出客户端、发送机器人邮箱快捷指令、执行角色 CLI、读取日志，以及通过 noVNC 实时查看并控制动态绑定的原版游戏内容窗口。登录后默认显示常驻服列表；列表在后台刷新时保留当前选择和既有状态，不切换成全列表加载态。当前选中角色的详情会定时刷新，并通过 `botctl ready ROLE` 显示机器人就绪状态；尚未就绪或无法确认时，快捷邮箱按钮保持禁用并显示原因。命令区按工作台保留作业输出，区分成功、部分完成与失败，并显示退出码。

宽屏下，实例、快捷指令与作业输出在左列，远程画面与运行日志在右列；窄屏时两列依次堆叠。「构建说明」和「原始状态」可按需展开，远程弹窗仍使用独立布局。

「实例与版本」的主按钮随工作台状态切换：停止时为「启动」，运行时为「重启」。默认勾选「重新构建」，按所选本地分支、标签或提交准备镜像，目标镜像已存在则复用。取消勾选时，优先复用本工作台正在使用或上次使用的镜像，不比较版本；该镜像不可用时，才按所选版本准备。重启只在镜像准备成功后关闭旧实例。

缺少目标版本的 Windows 桥时，作业默认限时等待目标提交的 GitHub Actions 构建。等待、下载和重试会显示在作业输出中，取得并校验工件后自动继续；CI 未成功、等待超时或工件获取失败时会说明原因。只有明确勾选「本次不等待 CI」才不查询 GitHub Actions，只用已有镜像或兼容的本地工件。这个勾选提交后自动清除，不影响已经发出的作业。

动作 API 的最小示例：向 `POST /api/workbenches/dev/NAME/actions` 发送 `{"action":"rebuild","ref":"BRANCH","reuseImage":true}`。`open` 和 `rebuild` 支持 `reuseImage`；缺省或为 `false` 时按所选版本准备。单独准备镜像仍可通过 `build` 动作或宿主 CLI 完成。

已入图时，直接向同一动作入口提交 `{"action":"move","kind":"map","target":"101000000"}`、`{"action":"supply"}`、`{"action":"revive"}` 或 `{"action":"quest","questSelector":"2132"}`。也可先用 `GET /api/workbenches/dev/NAME/quests` 查询任务列表，再提交 `{"action":"quest","questId":2132}`。接收 `202` 后按 `job.id` 查询 `GET /api/jobs/ID`；到达或任务结果以作业终态为准。`{"action":"idle"}` 打断正在执行的快捷作业时，请求返回 `200` 和待命作业终态，原作业仍可查询。

工作台路径指定操作对象，查询和动作请求都不传实例或角色身份。页面提交任务、补给、复活或队伍操作前会刷新状态，若已切换工作台、客户端重启、角色变化或无法确认当前身份，则不提交。客户端从现场确认本次操作的身份。已在运行的旧镜像若仍要求身份参数，请重建到与控制台匹配的版本。

## 协调器

Web 容器启动后，协调器自动在常驻服和开发服分别运行，无需额外配置。没有合格队伍时待命。顶栏下的「协调器」面板只展示所选分区，切换分区或关闭浏览器不会影响后台运行。

- **心跳正常**说明协调器正在工作；只有**稳定协同**才说明一组角色都已确认分配并进入主区。可查看实际运行方、队号、地图、候选、主区端点、补位、续租和等待谁确认。
- 「未参与」显示当前和运行中工作台的排除原因。例如同队一名主控不再发布状态，该角色显示「机器人状态缺失或过期」，另一名可能是唯一候选，组仍待命。看到「未执行狩猎」时先查该角色的任务，不要反复重启协调器。
- `GET /api/fleet/dev` 和 `GET /api/fleet/live` 只读、需登录、不缓存。页面约每秒刷新；请求失败、证据过期或切区后撤下旧分配。无心跳时只列候选及未参与原因。

## 狩猎分析

选中工作台后，在「协调器」下方展开「狩猎分析」。默认跟随最新一轮，可切换历史。角色未组队、未启用协同或控制台没有运行时，新版 Hunt 也会独立记录。先更新对应 GUI 镜像，已运行的旧客户端不会因页面更新自动获得采样能力。

登录后只读 `GET /api/workbenches/dev/NAME/hunt-analysis`（常驻服换成 `live`），返回 `{ok:true, analysis}`。仅展开时约每 3 秒刷新，客户端停止后仍可查看历史。`近期有样本` 表示最近 5 秒有观察，不能替代主控就绪检查。查看[收益、阶段、平台热点与缺口的统计口径](../docs/HUNT_ANALYSIS.md)。

## 组队

角色入图后打开「快捷指令 → 队伍」，无需启动机器人。面板自动刷新队长、成员和同图玩家的姓名、角色编号；暂时看不到的队友用角色编号标记。无队或担任队长时，从列表选择玩家，再点「邀请入队」，不能手填姓名。首次邀请由服务器建队。「邀请已发出」不表示对方已加入，请核对成员列表。普通成员只能退出队伍，队长须确认后才能解散。

换角色、换图、队伍变化或目标离开会清除选择。队伍已满或同图玩家列表不完整时不能邀请；无法确认队伍身份或工作台作业进行中时不可操作。若客户端不支持队伍查询，请更新客户端。受邀角色使用本版原生桥且无队伍时会自动接受邀请，无需打开面板。组队操作不会停止已受理的全图狩猎。

用 `GET /api/workbenches/dev/NAME/party` 读取队伍。邀请时向同一工作台的 `POST /actions` 提交 `{"action":"party-invite","sceneGeneration":3,"partyGeneration":4,"targetId":24}`。两个代次取自最近查询的 `party`，`targetId` 取自 `party.players` 中选中玩家的 `id`。退队和解散分别使用 `party-leave` 和 `party-disband`，不传 `targetId`。作业回执仅确认邀请已发出，或退队、解散已完成。

## 开始全图狩猎

角色入图、新框架机器人就绪后，打开「快捷指令 → 战斗」，在「战斗模式」选择「全图（持续狩猎）」，或直接打开「狩猎」页，点击「开始全图狩猎」。两处共用同一请求、实时进度和停止按钮。全图无需设置区域半宽和半高，默认自动选技、转场时只打挡路怪、HP 剩余 30% 时停止。开始前可更改 HP 下限或取消沿途防御。若提示版本不支持，请重建客户端并启动新版机器人；旧行为机器人的入口仍是「机器人 → 打猎」。

全图、区域连续和区域锁定都可选「主攻怪物（可多选）」。不选即不限类型；勾选后仅为这些类型选场、主动追击，挡路、阻碍出手或被群攻覆盖的其他怪物也可能被顺带攻击。列表按当前地图的怪物模板去重，数量是全图当前可见数，暂时没有活怪时显示「待刷新」。同类新刷出的怪也属于主攻目标。全图会等待刷新或探路；区域战斗仍清完本区或完成单次锁定后结束。指定怪物实例不能混选类型。切换角色、实例或地图会重置选择。未提供类型目录的旧客户端仍可发起原来的无限制指令。

Web 发令示例：`{"action":"hunt","mobIds":"100100,100101","mapId":100000000}`。`mobIds` 为 1～32 个不重复的规范十进制模板 ID（1～2147483647，英文逗号分隔），`mapId` 取选择时的当前地图，用于拒绝换图后的旧选择。两个字段需同时提供或同时省略，适用于 `hunt` 或 `combat` 的两种区域模式，不与 `objectIds` 或 `proximityRange` 混用。

支持双栏的客户端可分别指定一个单体技能和一个群攻技能。两栏都留空时由机器人自动为两栏选技，只有一类可用也能开始；手选任一项后，只使用手选的技能，不自动补另一栏。群攻的 HP 消耗预览按默认 30% 下限计算，开始时由机器人按实际设置复核。只支持单栏的客户端仍显示原来的「攻击技能」。独立战斗和移动的沿途防御仍只提供单体技能。

机器人先清附近，再前往怪物集中的区域，途中可能改道。狩猎页持续显示当前阶段、平台、区域怪数、攻击请求和观察到的目标掉血次数，客户端报告战术时也会显示当前战术。没有合适目标时等待或探路，资源不足时暂停并说明原因。换图、死亡或触及 HP 下限会结束本轮。切换标签页不会停止狩猎；要主动结束，请点快捷指令上方的「停止」。

动作 API 使用 `{"action":"hunt"}`，可选 `skillId`（单体）、`areaSkillId`（群攻）、`hpFloor`（0 至 1，默认 0.3）、`avoidDamage`（默认 `true`）。技能 ID 是正整数，不指定的栏位省略对应字段。HTTP `202` 表示 Web 作业已排队；`job.status="accepted"` 只表示机器人已受理，不代表出手或狩猎完成。实时状态见同一工作台的 `GET /status` 响应 `targets.hunt`，用 `requestId` 对照 `job.huntRequestId`，以区分网页发起的请求和其他指令。结果未知时先核对角色状态，不要直接重发。

## 安全边界

- 浏览器不接触 Docker socket、账号文件或角色目录；服务端只通过固定的宿主入口执行参数数组，不使用 shell 拼接。
- 所有 API 和远程控制 WebSocket 都要求 `BEIDOU_WEB_TOKEN` 或 `BEIDOU_WEB_TOKEN_FILE`。登录后使用可撤销的随机服务端会话和 HttpOnly、SameSite=Strict cookie；变更请求和 WebSocket 握手另校验 `Origin`。Docker 部署把会话记录持久化到仅宿主运行用户可读写的状态目录，因此控制台重启或重新部署后仍保持登录；主动退出或控制台令牌轮换会立即使对应会话失效。Web 作业和活动远程连接仍只保存在单个服务进程内。
- Docker 部署默认不绑定宿主 IP，端口发布到所有宿主地址。对外暴露时必须在其前面使用 TLS、可信反向代理或 VPN，不要直接暴露公网端口；代理须保留外部 `Host`、覆盖客户端传入的 `X-Forwarded-Proto`，并允许同一 3000 端口的 WebSocket `Upgrade`。
- 该服务能控制宿主 Docker，属于高权限管理服务。只部署在 beidou-pilot 工作台宿主上。
- 「状态 / 打猎 / 跟随」走 `botctl` 邮箱。旧行为机器人收到「停止」后回到 `idle`；这不会退出客户端或关闭 Bot；已死亡或正受补给保护的角色保留对应保护状态。旧行为机器人的自动生存和避险规则仍在运行。
- 快捷指令按标签页组织：「移动」「战斗」「狩猎」「补给」「复活」「任务」「[队伍](#组队)」「机器人」。「停止」独立放在标签栏外，可打断移动、战斗或狩猎并回到 `idle`。
- 顶栏区分客户端运行状态和机器人就绪状态。`state_stale` 只说明机器人状态过期；入图后仍可请求停止。按钮旁显示本次结果，不沿用上个实例的回执。若明确提示主控未运行，先刷新并用 `script status` 核对已放键且没有进行中的交接，再按需手动 `script start`。停止不会自动重启或退出客户端。
- `stale_bridge_state` 表示原生采样过期。客户端仍在运行时，页头和快捷指令区会提示等待更新，不据此判断狩猎已经停止，也不展示上一拍的目标。未能确认入图身份时不开放快捷操作。采样恢复后，狩猎暂停可能表示正在等最新进度（`progress_stale`）或等移动和战斗重新确认（`executor_recheck`）；收到 `stopped` 才显示停止原因。
- 「移动 → 目的地输入 → 地图」可按地图名、地区或编号筛选，如 `通天塔20`、`废弃都市 地铁`。同名场景按地区和编号区分。点击候选或用 ↑↓ / 回车选择，Esc 收起；选择后点「前往」才提交地图 ID，编辑原文会清除选择。也可直接输入 1～9 位正整数编号。新版常驻机器人支持跨图，路线可能消耗游戏金币，实际到达以作业结果为准。目的地输入还保留同图 NPC 和旧版配置地点；「当前地图参照物」可选 NPC、玩家、平台或传送门。移动不会替玩家与 NPC 对话。
- 登录后首次聚焦地图框时，`GET /api/maps` 从 `BEIDOU_REPOSITORY_ROOT` 挂载的 [世界图](../.agents/skills/beidou-game-guide/references/world-graph.json) 和 [地图号分册索引](../.agents/skills/beidou-game-guide/references/world-map.md) 读取静态编号、名称和分册地区，浏览器本地筛选。地区是检索提示，不是官方边界；不向浏览器发送门户、脚本或路线。列表不表示当前可达，索引不可用仍可手输编号，选中后仍走原 `quick move map ID`。
- 「当前地图参照物」默认只赶路。勾选「尽量不受伤害」后，角色只在行进时处理前方挡路怪，不追怪、不等清场，优先到达目的地，不保证无伤。下拉框预览自动选择的攻击技能，也可指定一项可用技能。自动选择暂时没有可用技能时仍可前往，角色会先赶路。手选技能在出发前失效时，请改为自动选择、另选技能或取消勾选。
- 移动中可查看前方路况、等待原因、攻击请求和观察到的目标掉血次数。掉血不代表击杀。收到主动取消回执后，作业显示「移动已停止」。动作 API 使用 `avoidDamage: true` 开启偏好，省略 `skillId` 即自动选择；开发接口保留与 `skillId` 配套的 `proximityRange` 参数。
- 「机器人」页保留状态、打猎与跟随指令（走旧行为邮箱）。
- 「战斗」面板除[全图狩猎](#开始全图狩猎)外，可按区域连续、区域锁定或指定怪物发起 combat Goal；区域以提交时角色位置为中心，可调整半宽/半高。这三种模式默认自动选择已学且可用的单体技能，均可改选具体技能、设置 HP 下限。数字范围用于选怪，实际走位由技能射程决定。可见列表完整时，表单预览选区内主攻数量；空选区会提示最近主攻怪物的距离。面板显示角色发布的技能、不可用原因和战斗阶段；作业受理不等于出手，战斗终态显示在作业区，收到主动取消回执时显示「战斗已停止」（`cancelled`）。旧客户端缺少自动选技和进度字段时，需要重建客户端才能启用这些能力。
- 角色已入图且没有进行中的工作台作业时，可输入精确任务名称或 ID 再点击「执行指定任务」，无需常驻 Bot 就绪。空目标会提示填写，不会提交。也可以先「读取任务列表」，在「已接」和「符合接取条件（静态核验）」中搜索和选择。静态列表并非服务端完整清单；读取和选择不会改变游戏状态。切换角色或运行实例会清除目的地和任务输入、列表与选择。
- 「补给 → 开始补给」只提交一次绑定当前实例和角色的 `quick supply`，由客户端按实际主控处理。常驻服和开发服的新版主控都会盘点药品、适用弹药、通用回城卷和宠物食品，按缺口补货；已在自动补给时加入本轮。旧版机器人按需安全撤退补货，也可接续同次运行已确认放键的自动撤退。
- 补给作业会等待本轮回执。已补齐或无需购买时分别显示「补给成功」或「无需补货」；只补了一部分时显示黄色「补给部分完成」（`job.status="partial"`），保留客户端对库存情况的说明。结果未知时先核对现场，不要重发。
- 「复活」仅在当前角色已确认死亡时可点，有常驻 Bot 时交给该会话处理，否则在没有活动脚本时走一次性普通复活。结构化快捷操作需要包含相应 `quick` 命令的客户端镜像，不发送游戏聊天。结果未知时先核对现场，不要重发。
- Web 的“启动”只调用工作台 `open`，不额外叠加 `script start` 或 `botctl start`；机器人进图后的自动行为由客户端 `open` 生命周期负责。启动阶段短暂无有效观察时，`open` 在期限内继续等，不重复登录或选角；Bot 启动后若直接完成低补给交接，启动仍成功，可用「补给」继续。
- noVNC 默认内嵌在当前工作台页面，切换工作台会释放该内嵌连接；按“弹出”会额外打开独立窗口，主页面随后可继续选择其他工作台。弹窗中的游戏画面按窗口剩余空间等比缩放，不改变远程桌面分辨率。用浏览器自带的关闭按钮退出弹窗，只结束该窗口自己的远程连接，不影响游戏客户端或其他窗口。
- 同一工作台允许多个 WebSocket、`x11vnc -inetd` 和浏览器窗口同时连接，也不占用 `maple-input.lock`。RFB 只经过 `docker exec` 的标准流，不监听或发布 5900/6080 端口，也不开放剪贴板。
- 每条 WebSocket 独立跟踪其完整 RFB 输入；清洁断线时只补发该连接记录到的键鼠释放帧，再让对应的单次 x11vnc 按 socket EOF 退出。残缺输入流只关闭当前会话，不阻塞其他远程、CLI 或 Lua 输入。并发输入按实际到达 X11 的顺序生效，调用方自行决定是否同时操作。

## Docker 部署

容器中的工作台脚本会把绝对路径传给宿主 Docker daemon。因此主检出、原客户端目录和 Data 目录必须以**与宿主相同的绝对路径**挂载进 Web 容器。以下变量应与主检出 `private/workbenches/config/resources.json` 一致。

先创建至少 6 字符的控制台令牌，并准备只读 GitHub Actions 令牌。控制台可使用便于本地输入的短令牌，但监听非回环地址时应改用高强度随机值。GitHub 令牌用于指定提交没有本地桥工件时调用 `gh run list/download`，至少需要读取本仓库 Actions 工件：

```bash
install -d -m 700 private/workbenches/web/state
openssl rand -base64 32 > private/workbenches/web/token
gh auth token > private/workbenches/web/github-token
chmod 600 private/workbenches/web/token private/workbenches/web/github-token
```

准备环境变量。示例中的资源路径需替换为本机真实绝对路径：

```bash
export BEIDOU_REPOSITORY_ROOT="$(git rev-parse --show-toplevel)"
export BEIDOU_GUI_CLIENT_ROOT=/absolute/path/to/original-client
export BEIDOU_GAME_DATA_ROOT=/absolute/path/to/Data
export BEIDOU_WEB_TOKEN_FILE="$BEIDOU_REPOSITORY_ROOT/private/workbenches/web/token"
export BEIDOU_GITHUB_TOKEN_FILE="$BEIDOU_REPOSITORY_ROOT/private/workbenches/web/github-token"
export BEIDOU_WEB_STATE_DIR="$BEIDOU_REPOSITORY_ROOT/private/workbenches/web/state"
export BEIDOU_UID="$(id -u)"
export BEIDOU_GID="$(id -g)"
export DOCKER_GID="$(stat -c %g /var/run/docker.sock)"
export BEIDOU_WEB_PORT=3000
```

构建任务需要代理时，可在同一 `.env` 或当前环境中按需配置以下变量；全部省略或留空时保持直连：

```bash
BEIDOU_BUILD_HTTP_PROXY=http://192.168.3.145:1080
BEIDOU_BUILD_HTTPS_PROXY=http://192.168.3.145:1080
BEIDOU_BUILD_ALL_PROXY=socks5://192.168.3.145:1080
BEIDOU_BUILD_NO_PROXY=localhost,127.0.0.1
```

Web 作业会把这些值分别映射为标准 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY` 和 `NO_PROXY`，供 `gh run download` 与两阶段 `docker build` 的联网构建步骤使用。代理地址必须能从 Web 容器和 Docker 构建网络访问；容器内的 `127.0.0.1` 不是宿主机，不要在代理 URL 中使用宿主回环地址。代理配置会出现在 Web 容器环境中，不应在 URL 中嵌入账号或密码。基础镜像拉取由 Docker daemon 执行，仍遵循 daemon 自身的代理或镜像源配置。

### 在 Web 服务内运行协调器

只部署原来的 `web` 容器。Node 服务监听成功后，为 `live` 和 `dev` 各启动一个工作线程，按对应工作台目录发现角色。两区的分配、状态和锁相互独立，即使队号和地图号相同也不会混组。已在同队同图执行新版 Hunt、相互可见的角色满足条件后自动分区，不必重发狩猎。要让某个角色始终独立，在该角色的 `bot/config.conf` 设置 `coordination=off` 并重启其主控。

容器用户需要能读写主检出的 `private/botfleet/<分区>/` 和对应工作台 `bot/` 目录。Web 与[命令行](../docs/BOT_COORDINATION_SERVICE.md#31-操作者入口)共用同一套[协调逻辑](lib/fleet/engine.ts)和分区锁。若已有独立服务占锁，页面显示实际运行方为 CLI；独立服务退出后 Web 会自动接管。

构建并启动：

```bash
docker compose --file web/compose.yaml up --build -d
```

打开 `http://127.0.0.1:3000`，输入令牌文件内容。随机会话不会设置服务端时限；浏览器 cookie 按浏览器允许的最长 400 天写入，并在每次重新打开控制台时续期，因此正常使用时会一直保持到主动退出或令牌轮换。浏览器超过 400 天未访问控制台时仍可能按自身策略清除 cookie。查看状态和日志：

```bash
docker compose --file web/compose.yaml ps
docker compose --file web/compose.yaml logs --tail 200 web
```

协调线程遇到锁冲突或运行异常会记录服务日志，10 秒后尝试恢复，不抢占其他协调器。停止控制台会解除其托管的分区，不停止任何角色客户端。仍有效的 Hunt 独立继续，异常退出由角色的本地租约兜底。重启后先清退旧计划，再按当前的队伍与任务重新认领。

```bash
docker compose --file web/compose.yaml down
```

### Docker 部署要求

- 宿主已有 Docker Engine、Compose 插件、Git 工作树和 `/dev/dri/renderD128`。
- `BEIDOU_UID:BEIDOU_GID` 能读写主检出的 `private/workbenches/`、`tmp/` 和权限为 `0700` 的 `BEIDOU_WEB_STATE_DIR`；持久会话文件固定写成 `0600`。
- `DOCKER_GID` 对应 `/var/run/docker.sock` 的宿主组。
- 原客户端和 Data 路径只读挂载；角色工作台和构建缓存仍位于主检出。
- Web 控制台保持单容器、单 Node 进程运行，不使用 cluster 或多个副本；持久会话文件采用单写者原子替换，Web 作业历史仍依赖单进程边界。
- 远程控制要求角色客户端镜像包含 `python3` 与 `x11vnc`。宿主 `remote` 入口会把当前检出的隧道实现注入本次进程，因此仅隧道逻辑更新时不要求重建已有实例；早于 noVNC 支持、尚未安装 x11vnc 的旧镜像仍需重建。
- 指定分支或提交只解析本地 Git ref，不自动 fetch。需要远端新提交时先在宿主安全地获取；没有匹配的本地桥缓存时，控制台使用 GitHub 令牌只读下载该提交的成功 CI 工件。

## 本地开发

```bash
cd web
corepack pnpm install --frozen-lockfile
BEIDOU_REPOSITORY_ROOT="$(git rev-parse --show-toplevel)" \
BEIDOU_WEB_TOKEN='123456' \
corepack pnpm dev
```

开发服务默认监听 `http://localhost:3000`，适合调试 Next.js 页面和 API。只有生产自定义服务器提供认证 RFB WebSocket 并启动两区协调器。本地试用完整服务时，先执行 `pnpm build`，再将 `BEIDOU_REPOSITORY_ROOT` 指向隔离测试目录并配置测试令牌，执行 `pnpm start`。不要把开发模式直接暴露到不可信网络。

## 验证

```bash
cd web
corepack pnpm test
corepack pnpm lint
corepack pnpm typecheck
corepack pnpm build
docker build --file Dockerfile --tag local/beidou-pilot-web:test .
```

Next.js 固定为 16.4.6，Node.js 使用 24，pnpm 固定为 11.29.0。
