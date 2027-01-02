# 命令使用

从命令行控制游戏内 Bot 统一用 [pilot](../.agents/skills/beidou-pilot-client/scripts/pilot) 经 Web MCP 委派。首次登录、诊断、自备 Lua 等底层操作仍用 [workbench](../workbenches/workbench)：从仓库根调用 `workbenches/workbench dev/NAME COMMAND` 或另行授权的 `workbenches/workbench live/NAME COMMAND`。`NAME` 是分区内已准备的角色目录名，不传任意宿主路径。容器内命令都叫 `beidou-pilot`。

工作台负责定位所属容器、运行目录和实例，并为客户端命令指定 JSON 输出。子命令的 `--help` 只列业务选项和 `--debug` 等诊断选项；容器入口的通用选项见 `beidou-pilot --help`。参数与配置的取舍见[工作台输入设计](WORKBENCH_INPUTS.md)。

## 只读查询工作台档案

从宿主的主检出或其他 Git worktree 执行。首次在 `web/` 下用 Node 24 和 `corepack pnpm install --frozen-lockfile` 安装锁定的开发依赖；`pilot` 是直接调用 MCPorter 的单个 Node 脚本。它优先使用本检出的 MCPorter，找不到时复用主检出的安装。回到仓库根：

```bash
.agents/skills/beidou-pilot-client/scripts/pilot workbench search --env dev --min-level 70 --skill 4101003
.agents/skills/beidou-pilot-client/scripts/pilot workbench get dev/NAME
```

`search` 必选 `--env dev` 或另行授权的 `--env live`。可组合整数参数 `--job`、`--min-level`、`--max-level`、`--skill`（技能 ID）、`--equipment`（装备 ID），用 `--limit`、`--offset` 分页。`get` 按分区和工作台名精确查询，不按游戏角色名匹配。两者都只调用 Web 的 `searchWorkbenches`，不启动客户端、不认领角色。

- 成功 JSON：`ok=true`、`items`、匹配总数 `total`、条件无法判定的数量 `unknownCount` 和批次时间 `collectedAt`。默认取前 100 条，`limit` 为 1–100。`projection=summary` 只展示命中的技能与装备及武器；核对缺项先用 `get` 看 `detail` 的所有已采集条目，再看 `skillsComplete`、`equipmentComplete`。只有相应列表完整，才能判定那次观察中未学或未穿戴。
- 按 `id` 选工作台，按 `characterId` 和 `characterName` 核对角色。`status` 描述实例，停机不代表账号空闲。`source=client` 表示客户端观察；`freshness`、`skillsFreshness`、`equipmentFreshness` 分别区分近期 `current`、历史 `historical`、未知 `unknown`。`observedAt`、`channelAt`、`skillsAt`、`equipmentAt` 分别给出基础信息、频道、技能和装备的核对时间（Unix 毫秒或 `null`）；历史命中只作线索，未知不按零或空列表推断。
- 默认连接 `http://127.0.0.1:3000/api/mcp`（Streamable HTTP）。`BEIDOU_WEB_PORT` 改本机端口，`BEIDOU_WEB_MCP_URL` 优先指定完整可信地址。沿用 Web 控制台令牌：优先 `BEIDOU_WEB_TOKEN_FILE`，其次 `BEIDOU_WEB_TOKEN`，默认读取主检出的 `private/workbenches/web/token`。不要将令牌写入参数、配置或日志。
- 参数错误退出 2；查询失败退出 1，标准错误给出 `error` 和 `message`。旧版 Web 未上线 MCP、服务不可达或认证失败时无法查询，不视为空结果，也不扫描本地角色目录补数据。

## pilot 游戏图鉴

沿用上述 Web MCP 地址和认证。查原版游戏知识不需要工作台、角色或在线服务器：

```bash
export PATH="$PWD/.agents/skills/beidou-pilot-client/scripts:$PATH"
pilot info monster 蓝蜗牛
pilot info item 2000003
pilot info map 明珠港郊外
```

分别调用 `getMonsterInfo`、`getItemInfo`、`getMapInfo`，名称中有空格时加引号。先核对 `fact.match`、`fact.items` 和 `fact.complete`；多条同名可按返回的编号重查。`match=none` 只表示本次未命中，`game_info_unavailable` 表示资料不可用。不要把模板、图鉴奖励或地图刷点当成本人持有、实际掉落或实时怪物。字段与部署条件见 [Web 游戏图鉴](../web/README.md#游戏图鉴)。

## pilot 现场查询

先用 `pilot client status dev/NAME` 确认本人已入图。以下命令按需选用，和聊天导演共享[同名 MCP 工具](../web/lib/tools/README.md#共享范围与升级)。使用新查询时同步更新 `pilot`、Web 和角色的 GUI 镜像。旧客户端不能识别新领域。

```bash
export PATH="$PWD/.agents/skills/beidou-pilot-client/scripts:$PATH"
pilot client location dev/NAME
pilot client stats dev/NAME
pilot client appearance dev/NAME --query 武器
pilot client skills dev/NAME
pilot client equipment dev/NAME --query 武器
pilot client inventory dev/NAME --query 蓝色药水
pilot client players dev/NAME
pilot client monsters dev/NAME --query 蜗牛
pilot client activity dev/NAME
```

结果用 `role`、`characterId`、`fact.actor` 核对角色。`fact` 下取与命令同名的字段，如 `fact.location.mapId`、`fact.stats.hp`、`fact.inventory.items`。`location` 查地图与频道，精确坐标看 `snapshot`。`appearance` 是可见外观，`equipment` 是实际穿戴。等级和职业看 `status`。

`appearance`、`skills`、`equipment`、`inventory` 可选 `--query`（最长 64），按名称片段、编号或装备部位匹配；文字未命中时，`fallback` 表示返回同类备选，并非精确命中。背包只在完整时提供 `totals`，按物品编号汇总，未知数量仍为 `null`。

`players` 只看本端当前地图上的其他玩家，可按姓名片段 `--query`；`monsters` 看同图活怪的种类和数量，可按名称片段或模板号 `--query`。两者只返回匹配项。`activity` 看主控当前任务及阶段，`phase=fight` 且有 `target` 才能确定在和哪种怪交战，不证明命中或击杀。主控未运行或缺少可信心跳时不推断为待命。

`complete=false`、`omitted>0`、`null` 或 `observation_unavailable` 不代表没有。这些查询不产生作业，不启动客户端，不用历史记录或另一条链路补读。`pilot client party`、`pilot client quests` 仍返回完整工作台视图，保留组队操作所需字段；聊天导演与直连 MCP 的 `getParty`、`getQuests` 返回[简要视图](../web/README.md#现场查询)。

## pilot 操作与作业

沿用上面的依赖、地址和令牌，从仓库根设置当前 shell 的 `PATH`。Bot 操作要求 Web MCP 可达，且本次运行的客户端镜像包含结构化服务。旧镜像须先重建并重新启动；服务不可用时不回退到容器命令。开发验收用 `dev/NAME`；`live/NAME` 须另行授权。下列是命令索引，按需选用，**不要整段执行**。先查作业与状态，确认认领和目标，再提交一次。

```bash
export PATH="$PWD/.agents/skills/beidou-pilot-client/scripts:$PATH"
pilot job list dev/NAME
pilot client status dev/NAME
pilot client snapshot dev/NAME
pilot client party dev/NAME
pilot client quests dev/NAME
pilot client open dev/NAME
pilot client build dev/NAME --ref COMMIT
pilot client rebuild dev/NAME --ref BRANCH
pilot client close dev/NAME
pilot move dev/NAME --map 101000000
pilot action submit dev/NAME --json '{"action":"move","kind":"map","target":"101000000"}'
pilot job get JOB_ID
pilot job cancel JOB_ID
pilot client idle dev/NAME
```

- `status` 核对阶段、角色、频道、运行身份及 `status.bot.ready`、`status.bot.canReceive`、`status.bot.reason`、`status.quick` 和 `status.targets`；`snapshot` 核对地图、位置和现场。`party` 查队伍；`quests` 只查已接任务、候选和完整性，不执行普通任务。四种视图取同名 JSON 字段。
- `open/build/rebuild` 可传 `--ref REF`、`--skip-ci`；`open/rebuild` 另可传 `--reuse-image`。省略 ref 时默认 `main`。`close` 仅关闭指定客户端。底层行为见[启动、观察与关闭](#启动观察与关闭)。
- 两种移动写法等价，选一种即可。`--json` 传单个 [Web 动作对象](../web/lib/contracts.ts)，支持上述生命周期、`bot-start`、`bot`（`kind` 仅限 `follow`、`status`、`kpq`、`lpq`）、`move`、`combat`、`hunt`、`idle`、`supply`、`revive` 和 `party-invite/party-leave/party-disband`。队伍动作带新鲜 `party.sceneGeneration`、`party.partyGeneration` 作为同名字段；邀请另传 `targetId`（同图 `players[].id`）。不传来源、凭据、原始 CLI 或点击指令。
- 提交后保存 `job.id`，检查 `interrupt`，按编号 `get`；`list` 的 `jobs` 可按角色核对 `source=web/agent/director`、动作及进度。`queued/running` 是 Web 作业排队或运行，`deferred` 表示已投递给机器人但未确认执行，`accepted` 表示主控已受理，这些状态都不证明完成。按 `job.requestId` 对照角色现场，不要重发。`succeeded` 仍要核对游戏事实；`partial/failed/cancelled/unknown/superseded` 分别表示部分完成、失败、取消、未知、被替换。退出 0 表示调用成功，不保证作业成功。
- `status.bot.canReceive` 表示已核实收件身份，`status.bot.ready` 表示主控已就绪。交接或短暂无图时可投递前往地图、跟随和停止等不依赖本图的指令。仅有退出的前驱、没有对应唤醒或持锁的交接租约时，报告 `canReceive=false`、`handoff_unconfirmed`，先核对接替者，不重复提交。`bot` 的 `follow`、`status` 默认有效期 300 秒，`ttl=0` 不跨主控；`kpq`、`lpq` 报名要求已入图，`ttl` 省略或填 0 都按 10 秒处理。
- `kpq`、`lpq` 只用于明确让托管队长代报名。关内无需补发指令：队长和队员按当前身份、地图和授权接管，不看谁报名。范围见[废都](../bot/README.md#废弃都市组队任务)和[时空裂缝](../bot/README.md#时空裂缝整局)。
- 时空裂缝代报名：在大厅 `221024500` 核对队伍和分工，只对托管队长执行一次 `pilot action submit dev/NAME --json '{"action":"bot","kind":"lpq"}'`，等价于 MCP `submitWorkbenchAction` 的 `{"role":"dev/NAME","request":{"action":"bot","kind":"lpq"}}`。用 `pilot client activity dev/NAME` 查 `fact.activity.kind=lpq`、`phase=active`，用 `pilot client status dev/NAME` 查 `status.bot.lpq.level`（1～11）。关号缺失不代表通关；结束时逐人核实领奖入包和回大厅。
- 仅当 `canCancel=true` 时，才能按编号停止已有请求号且仍在排队或执行的移动、战斗或狩猎。`cancel` 返回**独立的 idle 作业**，分别查新旧编号。服务核对本次运行和排队或执行中的目标请求号（32 位小写十六进制，区别于作业 ID），并比对停止回执的 `target_request_id`。旧版不支持或目标变化时，不能降级为无条件停止。`client idle` 用于明确要求结束工作台当前目标，保留主控与客户端。
- 参数错误退出 2，调用失败退出 1。写请求不自动重试；超时、中断、无有效回执或状态未知时先查 `pilot job list dev/NAME`、已知编号和现场，不重放、不改走宿主。Web 不可用时保留未知，恢复后再核对。

## 工作目录配置

角色目录在主检出的 `private/workbenches/{live,dev}/NAME/`。`config.yml`（`0600`）、`scripts/` 和运行数据归该角色。常驻角色在 `PLAN.md` 接续养成；开发角色在 `STATE.md` 保留用途、夹具来源及交接备注，不必抄录档案可采集的字段。

共享资源在主检出的 `private/workbenches/config/resources.json`，常驻与开发目标分别在同目录的 `live.server.json` 和 `dev.server.json`。分区决定目标，角色配置不能覆盖；目标缺失或不匹配时不改连另一服。部署步骤、开发服环境文件及公开示例见[工作台指南](../workbenches/README.md)。

从任一工作树调用都使用主检出的角色目录。宿主、Web 与本地工具用 Python 3.10+ 和 PyYAML 6 读取同一份角色配置，仅包含账号、可选职业目标和托管列表。旧工作台先停机，按[工作台指南](../workbenches/README.md)预览并执行迁移；运行时不回读旧配置。入图等待为 90 秒。

需要下载桥工件时，`gh` 使用现有认证；受控服务可设置 `GH_TOKEN_FILE` 指向只读令牌文件，启动器只在实际下载前读取并导出给 `gh`。

开发调试或复现选 `dev/NAME`。用 `server dev status` 核对开发服，需要时显式 `server dev up`。通过 `server dev cli` 使用该服实际提供的命令准备账号、角色和场景条件，再从目标客户端核对。`server dev stop` 保留数据，不重置开发服；常驻服不提供此管理入口，不能用于准备开发样本。

一个目录对应一个账号角色和容器，宿主实例名固定为 `default`；原生 `instance_id/run_id` 核验继续保留。已有容器的 `status/script/close` 依赖目录下的运行登记和实际容器，修改账号不会改变当前运行快照。

## 版本、挂载与输出

客户端镜像按本次 `--ref REF`（默认 `main`）的已提交 SHA 及固定子模块构建或复用；GUI 运行时装配使用当前宿主启动器配套的 Compose。`build`、`open` 与 `rebuild` 不保存版本选择；默认用 `git rev-parse --verify --end-of-options` 解析本地 ref，不自动 fetch，也不写回私密配置。已有实例继续运行启动时的 CLI、内置 Lua 和原生组件，实际版本查 `status` 的 `source_revision/image/run_id`。`build` 可以构建历史提交，但 `open`、`login` 和 `rebuild` 启动实例前要求镜像带有 `beidou.workbench.config=1` 标签，复用镜像也一样。

`open` 和 `rebuild` 可附加 `--reuse-image`，例如 `workbenches/workbench dev/NAME rebuild --ref BRANCH --reuse-image`。工作台用当前容器或上次运行记录的源码提交查找本地标签 `local/beidou-pilot-beidou:<提交>`。找到时直接使用该标签当前指向的镜像，即使重新构建后镜像 ID 已变化，也无需解析所选 ref 或准备桥工件。找不到标签时按原流程使用 ref。`rebuild` 在 `data.source_revision` 报告实际提交；直接复用时 `preparation.client_image.source` 为 `workbench`。

没有目标镜像或有效的目标提交桥缓存时，`build`、创建实例的 `open` 和 `rebuild` 默认查询并限时等待该提交的 Windows 桥 CI。工作台在等待、下载和重试时向标准错误输出进展；CI 终止未成功、查询失败、超过等待上限或无法下载和校验工件时，报告具体错误，镜像准备失败不会关闭运行中的旧实例。

`build`、`open` 和 `rebuild` 可附加 `--skip-ci`，例如 `workbenches/workbench dev/NAME build --ref BRANCH --skip-ci`。本次不查询或下载 CI 工件：优先复用目标镜像，否则在 `tmp/client-images/bridges/` 寻找通过兼容性核验的本地桥缓存。复用桥工件须核对清单、DLL 的 SHA-256 及来源提交与目标提交的原生构建输入；缺少兼容工件时明确失败。此选项不写入工作台配置，也不在 Linux 宿主重新编译 Windows 桥。

`build` 保留 `data.image/source_revision/backend`，并在 `data.preparation` 中报告实际执行的准备阶段：

| 阶段 | 可核对的结果 |
| --- | --- |
| `context` | 源码上下文新建或复用，固定提交、源码树及子模块提交 |
| `bridge`（GUI） | CI 下载、已有工件或镜像内清单的来源；直接附带原有 manifest 中的依赖和工具链 |
| `client_image` | 客户端镜像新建或复用，实际标签和镜像 ID |

每个阶段包含 `outcome` 和 `duration_ms`。耗时是本次阶段的实际用时，镜像构建内部的层缓存仍由 Docker 构建日志说明。准备失败保留既有错误码，并在 `error.stage` 定位失败阶段；外部命令诊断写到 stderr，stdout 返回一个 JSON 结果及已完成阶段。

`data.current_instance` 在暂无所属容器时为 `null`，存在时报告实际容器、镜像、运行身份及 `matches_prepared_image`。`native_inputs_match` 按原生源码输入比较，文档变更导致镜像 ID 不同时也能判断原生输入是否相同；本地缺少来源树时为 `null`。这个比较只覆盖原生输入，CLI、策略与整个镜像的差异另行核对。`build` 只准备产物；`rebuild` 在旧实例继续运行时先完成相同准备，成功后取得生命周期锁并正常关闭、归档、删除旧容器，再以已解析提交创建新实例。准备失败不会关闭旧实例，启动失败则明确保留已准备镜像而不会自动重放或回滚。

整个工作目录以一个读写挂载进入容器 `/work`。宿主保存 `runtime/default/host.json`，本次 `CLIENT_ROOT=/work/runtime/default/RUN_ID`；桥、锁、日志和自动生成的账号/服务器快照按此隔离。Wine 前缀的宿主数据固定为角色目录 `runtime/default/prefix`，并在容器内覆盖到本次 `$CLIENT_ROOT/runtime/prefix`，由同一角色的 `default` 实例跨运行复用，不与其他角色共享。资源 `/client` 和 `/data` 保持各自现有只读格式和来源。用户脚本直接使用 `/work/scripts`。角色目录下的 `cache/`在创建新实例时创建并解析，不可用时启动失败（`cache_dir_unavailable`）；该目录读写挂到容器 `/cache`，客户端进程以 `BEIDOU_CACHE_DIR=/cache` 写入版本化世界地图缓存。

普通结果为 JSON 信封，含 `ok/command/data`；客户端结果还含 `backend/instance`。失败含 `error.code/message/details`，已识别失败退出码2、中断130。`list` 和 `notes` 输出文本，`watch/events watch` 输出 JSONL，`resources-check` 输出原生资源检查 JSON；`server dev` 的输出来自 Compose 或服务端 CLI。

## 启动、观察与关闭

以下列出宿主生命周期和诊断原语，便于核对运行机制。日常委派用上面的 [pilot 操作与作业](#pilot-操作与作业)。

```bash
workbenches/workbench list dev
workbenches/workbench dev/NAME notes
workbenches/workbench dev/NAME status
workbenches/workbench dev/NAME plan
workbenches/workbench dev/NAME build --ref COMMIT
workbenches/workbench dev/NAME open --ref main
workbenches/workbench dev/NAME rebuild --ref BRANCH
workbenches/workbench dev/NAME snapshot
workbenches/workbench dev/NAME logs --tail 200
workbenches/workbench dev/NAME preview > /tmp/beidou-preview.png
workbenches/workbench dev/NAME close
```

`list [live|dev]` 列出角色；追加 `--status-json` 时用一次 Docker 列表和至多一次批量 inspect 返回全部角色的 `running/stopped/error` 摘要。`notes` 读取所选角色的交接资料：常驻角色看养成计划，开发角色看状态记录。`plan` 只核对目标；`build` 准备镜像，`open` 构建或复用后确认入图，`rebuild` 在准备成功后切换实例。`logs` 读取当前容器或最近一次归档日志，`preview` 从活动容器的 Xvfb 根窗口输出一张 960×540 PNG。`remote` 是 Web 控制台专用的无参数 RFB 标准流入口，不直接发布 VNC 端口。`close` 只回收所属客户端，不停止游戏服务器。

`open` 按绑定的 CID 唯一匹配角色。首次入图时没有默认选中角色，或当前选中其他角色时，原生桥先通过原版角色页选中目标。确认选中索引、角色详情窗和“开始游戏”按钮就绪后，才登记开始游戏意图。落盘不代表请求已经发布。频道或开始游戏发布前快照过期、动作明确过期未调用时，在原期限内重新观察并核验；已经派发或结果不明不在原运行重发。超时诊断的 `selection` 保留提交阶段、错误和最近有效页面，最后一次采样超时不代表客户端回到了启动页。

`open` 新建和 `rebuild` 最多自动换一次实例：首次选角已派发，直到超时持续停在原角色页，未观察到请求或切场，工作台再次确认角色、运行、窗口和开始按钮仍一致，才正常关闭并确认退出，再以同一版本启动。每次启动独立计时；恢复时标准错误输出 `character_login_recovery` 和原运行编号，原诊断保留。复用已有客户端、回执丢失、无法确认或第二次失败都保留现场，不循环重启。

入图后 Agent 主控常驻，邮箱和状态目录自动准备。新角色默认不授权任何模块。通过 Web 保存[托管设置](../bot/README.md#按角色设置托管)，只有 `bot.management` 列出的模块才开启；启用 `sp` 或 `advance` 必须指定唯一的[四转目标](../bot/README.md#职业模块) `bot.target_job`。保存不启动客户端。

`open`（含重建后的入图）确认角色就绪后启动或复用镜像中的主控，在 `data.bot` 返回 `script_id`。暂态观察错误只在期限内继续观察，不重发登录输入。若 `handoff=advance`，已交接给快捷服务；和维护、领奖交接一样，续启后按新会话核验。启动未确认时保留已入图客户端，先查 `script status` 和镜像版本；公共入口缺失时不回退到角色副本。确认没有未决启动后可[手动启动主控](#主控移动与狩猎)。查询和轮询不启动脚本。

首次入图后如果缺少新帧，且主控明确还没投递，监督进程会在新帧就绪后接续首次启动。发布后仅回执晚到不重发，也不提前写入移动失败结果。无限期主控异常结束、被取消、取令时因场景失效被明确拒收，或在首拍前超出指令预算时，监督进程核实本次登记、角色与实例，确认所有动作脚本都已终止并放键、没有交接或控制租约，才恢复待命。初始化连续超限时，两次提交至少相隔 5 秒。恢复不重放原命令，不抢占自备脚本，也不重启限时或自备脚本。只停当前目标用 `pilot client idle dev/NAME`；退出客户端用宿主 `close`。

角色 `config.yml` 中 `account.username` 必填，省略 `account.password` 时由宿主在运行快照补入默认值。已有角色的 `open` 还要求真实 `account.character_id`（正 int32）。工作台按世界 0、第 1 频道登录，快照省略 `world/channel`，两项索引默认为 0。

### 首次登录与建角

常驻 v1.12 已实测不存在的短 ASCII 用户名登录后自动注册：登录前只读确认无账号，成功后只读确认账号已创建。15 字符 ASCII 用户名尝试后，服务日志记录 name 列过长且账号仍不存在；10 字符成功。建议用户名不超过 10 个 ASCII 字符；JAR 迁移中的 `VARCHAR(13)` 不足以证明现网完整上限。注册与建角、绑定及入图分别确认。

宿主 `login` 启动客户端的账号会话并等待角色列表；`live` 账号的声明同意和性别选择需用户明确授权，`dev` 测试账号的声明、性别与外观随开发任务授权选择。只在新启动时提供：

```bash
workbenches/workbench dev/NAME login --accept-terms --gender female
workbenches/workbench dev/NAME login
workbenches/workbench dev/NAME character create --name NAME --gender female --job JOB --face FACE --hair HAIR --hair-color COLOR --skin SKIN --top TOP --bottom BOTTOM --shoes SHOES --weapon WEAPON
workbenches/workbench dev/NAME character result REQUEST_ID
```

`REQUEST_ID` 取自原建角回执。客户端核对本次运行保存的建角记录，从中恢复原实例和运行身份。记录不可用时返回 `gui_character_identity_unconfirmed`，请求号不匹配时返回 `login_bridge_invalid_request`；都不会发起新建角或绑定角色。

角色外观等数值须按实际选择填写；`--hair` 是基础发型，`--hair-color` 是独立必填项，不能省略或并入 `--hair`。建角是独立的一次请求，不自动入图。运行中再次 `login` 只观察，不能重新应用启动选项；容器内 `beidou-pilot login [--timeout N]` 不带授权选项时只观察，不接受宿主启动选项。GUI 容器内可显式传 `--gender male|female` 发起首次登录动作，需要同意声明时另加 `--accept-terms`；GUI 动作必须指定性别。GUI 的账号提交、声明接受、性别、世界、频道与建角步骤由原生桥在游戏线程调用原版客户端内部入口完成，Python 只核对实例身份与页面、保持一次性去重并投影结果，不使用桌面键鼠坐标。已有角色账号若服务端仍要求设置性别，安全收紧后不再依据 CID 隐式选择性别；CID 不代表授权选择。`dev` 测试账号由执行会话按验收需要选择性别；`live` 账号须经用户确认。随后关闭所属实例并核对退出，以 `login --gender male|female` 新启动完成选择并核对角色列表，再关闭该实例、核对退出，最后按真实已有 CID `open`。此迁移路径尚未真实游戏实测。`live` 账号若同时需要接受声明，须另有明确授权并添加 `--accept-terms`；`dev` 测试账号直接添加。

`character create` 返回请求与实例身份（GUI 的建角步骤由原生桥调用原版客户端内部动作，结果仍以新鲜角色列表的唯一新增 CID 核验）；`completed` 含真实 CID，`rejected` 为拒绝；`accepted` 或 `unknown` 并非完成，保留身份用 `character result` 查询，不重发。宿主 `character result` 要求原容器仍运行；实例退出或身份变化时未终结结果可能变为 `unknown`，无法保证恢复。容器停止后保留已有结果和身份等证据，人工核验，不保证可通过宿主命令查询。宿主仅在完成且`config.yml` 中的账号与运行快照匹配、权限正确、绑定无冲突时写入 CID；`binding` 失败不代表建角失败，应依据结果及实际角色列表人工核对恢复，勿重发。完成绑定后，账号模式进程不支持同进程选角；先以工作台 `close` 并核对所属容器退出，再 `open` 并核对实际入图。GUI 建角同样经原生动作完成：打开建角页、确认类别、姓名核查、外观性别与逐槽外观轮转、最终确认；当前仅支持世界 0、第 1 至 20 频道、空角色列表、职业 `job=1` 与可打印 ASCII 角色名，外观候选须在当前界面实际核验，无法到达时停止。GUI 登录或建角超时、页面不明或原生动作拒绝时保留现场与身份，先观察或查询，不重放。

启动器把账号与已解析的服务器配置自动保存到 `runtime/default/RUN_ID/account.json`、`server.json`。容器入口读取该快照、生成内部资源映射与 `state/container.json`，再运行原生进程。随后宿主向容器内 `open` 传入这两个快照路径，完成或确认登录；容器 CLI 的 `--server` 核对已有实例的服务器，连接保持原样。日常只维护角色根目录的 `config.yml`，运行快照由启动器管理。

已核验目标公告频道 IPv4 为 `127.0.0.0/8` 时，GUI 容器使用该目标内部IP并保留公告端口；其他地址沿用公告。该映射不修改服务端或原资源。

| 命令 | 行为 |
| --- | --- |
| `build` | 构建或复用所选版本镜像 |
| `plan` | 只读核对授权目标 |
| `resources-check` | 用 GUI 镜像离线解析配置的只读原版 Data/IMG，仅依赖镜像与资源配置 |
| `status` | 报告未运行实例；运行时由容器CLI读取实时阶段与版本 |
| `doctor` | 在已有容器内检查资源和读取能力 |
| `capabilities` | 读取原生能力和静态观察支持范围 |
| `world-map route START GOAL` | 只读查询原生世界门户图的有向跨图路线；不启动、不控制客户端 |
| `open/close` | 新建或接续所属实例；正常停止、确认退出并回收 |
| `snapshot [-i] [--all]` | 当前角色、场景、领域摘要与引用 |
| `inspect KIND [ID]` | 按需领域读数或静态资料 |
| `watch --seconds N --interval N` | 持续只读状态，JSONL输出 |
| `events read/watch` | 当前实例原生事件；由 GUI 同类通知气泡提供 |
| `bridge status/stop` | 只读桥状态，或停止全部脚本会话并释放输入 |
| `stop` | 释放本实例遗留按键，等价于全停会话 |

查看当前角色的实际四维与剩余 AP：

```bash
workbenches/workbench dev/NAME inspect character
```

该命令读取入图后 `status` 所依据的同类原生 `observe` 快照，返回 `character`、`native_values_valid` 及采样元数据；四维为 `strength`、`dexterity`、`intelligence`、`luck`，剩余 AP 为 `ability_points`。角色不可用时保留原生空值和 `unavailable`，不补零；观察失败直接报告原错误。

聊天导演可按需只读当前工作台角色。`--sections` 后至少选一项，用空格分隔，不接受角色 ID 或搜索文本：

```bash
workbenches/workbench dev/NAME inspect chat --sections appearance
workbenches/workbench dev/NAME inspect chat --sections stats skills equipment inventory
```

`data` 包含 `character_id`、`name` 和所选领域。查询前后核对入图角色、原生实例与场景代次；变化时整次失败。各领域按需采样，不是原子快照，不提交动作。未取得的领域或读数为 `null`，不能当作零。列表只有 `complete=true` 且 `items=[]` 才能判断覆盖范围内为空。

- `stats`：等级、职业编号、HP/MP 及上限、经验、四维、剩余 AP/SP 和金币 `mesos`。金币与 `skills` 共用一次原生角色读取。
- `skills.items`：已学技能的 `id/name/level/master_level`，不列零级占位记录，不把动态增量算入记录等级。有当前等级资源时，`resource` 可含消耗、伤害、攻击次数等整数读数。
- `appearance.items`：当前可观察的穿戴外观，只列 `id/name/slot/part`。部位沿用普通槽 -1 至 -11，现金穿戴取代同部位普通装备，套服遮住裤子。原生 `cash_body` 为空对象表示没有覆盖；字段缺失、为 `null` 或读数不可靠时，`appearance` 为 `null`，不以普通穿戴推测外观。
- `equipment.items`：已穿戴负槽（-1 至 -51，不含现金穿戴）的 `id/name/slot/part`。`inventory.items` 只含背包正槽，带 `id/name/slot/inventory_type/quantity`；`capacities` 按栏号 1–5 返回容量。
- 外观、穿戴与背包共用一次读取，物品名称按 ID 查本地名称表。名称未知不影响列表完整性。只有 `equipment` 和 `inventory` 返回装备实例的私有 `attributes`，包括非零加成和可用的强化次数、剩余强化槽、攻击速度，不输出对象引用或调试路径。

`workbenches/workbench dev/NAME inspect scene` 和 `bridge status` 的 JSON 提供 `monsters_complete`、`drops_complete`，未知为 `null`。`true` 只证明相应客户端列表本次完整，空数组加 `true` 才表示本端未观察到该类对象，不代表全图为空；读取失败时对应列表为 `null`、标志为 `false`。入图后的 JSON `snapshot` 保留未取得的列表为 `null`；如果默认视口过滤省略了该类对象，对应标志为 `false`，`snapshot --all` 不做此过滤。完整语义见 [Tick Lua API](LUA_TICK_API.md#独立只读领域)。

`inspect scene`、`bridge status` 与 `snapshot` 的怪物行也透传可选的 `hp_percent/hp_sequence/hp_source`。没有有效百分比样本时这三个键不提供；不能把缺失当作满血或 0%。

`bridge status` 的怪物行可带 `template_error={code,template_id}`，表示现场模板或它引用的模板读取失败；属性缺省不报告文件错误。代码与重试时机见 [Tick Lua API](LUA_TICK_API.md#独立只读领域)。

`inspect item ID`、`inspect map ID` 按编号打开目标 IMG、相关名称表和必要引用，不扫描整个装备、物品或地图目录。跨图反查刷点时才按图读取 `life`。`inspect monster ID` 只取该模板的属性，不解析动画贴图。`inspect npc ID` 优先使用明确的点击范围，仅在需要站立帧时解析图片引用。查不到目标时 `click_rect` 保持 `null`，`unavailable` 说明缺失的文件、节点或失效链接；不能使用占位图尺寸推导点击范围。主文件损坏或格式不支持时 `metadata_unreadable` 的 `details.kind` 区分 `invalid_img` 与 `unsupported_img`，另有 `path` 和 `reason`。

动作、脚本等参数由容器内客户端解释。核对容器归属后可用 `docker exec CONTAINER beidou-pilot --json status` 只读排查。中断脚本 CLI 只结束等待，脚本取消另行显式 `script cancel --session`。

`snapshot` 与 `inspect character` 的 `character.physics` 是本端同一次原生更新的未插值物理末态（`update_id/step_ms/x/y/velocity/on_ground/support_foothold_id`），未知字段为 `null`；`support_foothold_id` 只在同拍接地且原生支撑对象为已核验类型时提供正整数，不输出指针；它与 `character.x/y` 显示位置、`character.velocity` 区间均速语义分开，CLI 只校验并透传，不做运动计算或补齐。字段语义与校准采样见 [Tick Lua API](LUA_TICK_API.md#运动观察与静止参考)。

短脚本返回或取消后容器继续运行。`close` 独立于输入锁，经Docker正常发SIGTERM，确认 `Running=false/Pid=0` 后保存退出日志并回收；活动Lua期间同样可关闭。容器内 `close` 返回 `host_lifecycle_required`。同一目录正在启停为 `lifecycle_busy`，活动脚本期间其他动作是 `input_busy`；失败先读状态和所属日志再决定重开。

## 世界门户图与路线查询

```bash
workbenches/workbench dev/NAME world-map route 100000000 100000100
```

`world-map route START GOAL` 用两个正整数地图号查询原版静态门户模型中的跨图路线。命令只读：不启动客户端、不发送游戏输入，需要该目录已有运行中的客户端提供只读观察通道。缺少子命令、地图号缺失或非正整数、多余参数按 `usage` 拒绝，不会启动客户端。

原生侧从客户端只读 `Data/` 的地图 IMG（`Map002/Map`，缺少 `Map002/` 时用 `Map/Map`）门户记录派生模型：只把指向其他地图的跨图门户当作有向边，排除带 script 的门户和外部目标 `999999999`；同地图内同名同目的地的门户合并为一条边，不推断反向边。路线按有向 BFS 搜索，最多 24 段。模型、路线搜索和版本化缓存都由原生实现（[WorldMap.h](../shared/lua-runtime/WorldMap.h)、[WorldMapImage.h](../shared/lua-runtime/WorldMapImage.h)）负责，Lua 侧不解析模型、不做搜索。

缓存路径为 `/cache/world-map/<logic_version>/<source_fingerprint>.wmap`，当前 `logic_version=2`。首次加载时以地图 IMG 的相对路径、字节数与首尾内容采样哈希计算指纹，不依赖 mtime。版本或指纹变化会使用新路径，运行时不删除旧缓存。客户端资源在运行期间只读，同一游戏线程的后续查询复用已经核实的内存模型（`cache="memory"`），不再为每间商店扫描全部 IMG。更换资源须重启客户端；切换资源根或缓存根会使旧模型失效。缓存不可写时仍可在内存查询；首次载入资料缺失、观察通道或实例身份异常时返回错误，不猜测路线。

`data` 字段：

| 字段 | 含义 |
| --- | --- |
| `source` | 固定 `native_world_map` |
| `status` | `ok`、`no_route`、`map_unknown` 或 `route_too_long`；这些是正常返回的路线结果，不是 CLI 错误 |
| `error` | 状态原因字符串（`no_route`、`source_map_unknown`、`target_map_unknown`、`route_too_long`），`ok` 时为 `null` |
| `start`、`goal` | 本次查询的地图号 |
| `model` | `logic_version`、`source_fingerprint`、`maps`（场景数）、`edges`（合并后有向边数） |
| `cache` | `hit`（命中缓存）、`built`（本次派生并写入）或 `memory`（未写文件，仅内存模型） |
| `legs` | 有序路线段；每段含 `from`、`portal`、`to`、源门户坐标 `portal_at` 和目标入口 `receiver_at`。坐标格式为 `[[x,y],…]`；目标入口不唯一或未知时为 `[]`，不是实测落点。 |

`status=ok` 时 `legs` 为按顺序的腿序列，起点与终点相同时为空数组；起点或终点地图号不在模型内时返回 `map_unknown`（`error` 区分 `source_map_unknown` 与 `target_map_unknown`），有向门户不可达返回 `no_route`，超过 24 段返回 `route_too_long`；`no_route`、`map_unknown` 与 `route_too_long` 的 `legs` 为空，且都按正常 JSON 返回（退出码 0）。该查询复用只读观察请求通道（domain `world-route`，请求额外携带 start 与 goal 两个地图号），但不是普通观察领域：不出现在 `capabilities.observation_domains`，也不能用 `inspect` 或领域观察读取。腿序列如何交给 tick 脚本见 [Tick Lua API](LUA_TICK_API.md#当前静态场景与跨图)；付费交通不在路线模型内。

## 离线检查资源

```bash
workbenches/workbench dev/NAME resources-check
```

该命令使用GUI镜像，读取公共资源配置并只读解析原版 Data/IMG，全程离线；所有工作目录都可使用。

Python `Catalog` 同样直接读取资源配置的 `game_data`，在自身进程内加载独立的 `libbeidou-img.so` 解码原版 IMG；不向游戏客户端、桥 DLL 或服务器请求静态数据。解析库随 GUI 和 Web 镜像各自构建交付，源码离线开发可用 `make -C shared/img build/libbeidou-img.so` 构建，`BEIDOU_IMG_LIBRARY` 可显式选择该本地库。资源只取北斗 `Data/`；缺失条目保持未知，不回退到旧 NX 或导出 XML。内存节点兼容库仍保留上游 `nl::node` / `nl::nx` 名称，它们不是 NX 文件来源。

## 客户端事件

```bash
workbenches/workbench dev/GUI_NAME events read
workbenches/workbench dev/GUI_NAME events watch
workbenches/workbench dev/GUI_NAME events watch \
  --cursor '{"instance_id":"本次原生实例","run_id":"本次运行","seq":12}' --seconds 30
```

`events read` 返回当前保留区的 `events`、`first_seq/last_seq` 和完整 `cursor`；给定游标时只返回其后的事件。游标由 `instance_id/run_id/seq` 三字段组成，身份字段原样保留。事件带 `seq/observed_at_ms/scene_generation/character_id/type/source/expires_at_ms/data`；未知角色或期限为 `null`，`observed_at_ms` 是客户端捕获时间。

`events watch` 在取得首个新鲜基线后输出 `event="events_ready"` 及游标，随后每条 `event="client_event"` 的 `data` 保存完整原生事件，`cursor` 指向该条。无游标时从订阅时刻之后开始；给定游标时先输出就绪，再补发保留区内的后续事件。已有未处理气泡须另读当前 notifications，历史气泡按历史记录处理。默认持续监听，可用 `--seconds` 有界退出；`--interval` 默认为0.025秒，范围为0.01至1秒。中断监听只结束读者，Lua 与客户端保持运行。

绑定身份后的持续监听遇到暂时失效采样引发的 `stale_bridge_state` 时，保留游标等待新鲜采样，旧文件中的事件不投递。同一不可用期间只输出一条 `event="events_unavailable"` 流诊断；恢复后输出 `events_ready` 并从原游标继续。首次基线尚未建立时诊断中的 `cursor=null`。这些流诊断只描述事件流健康；等待仍遵守 `--seconds` 和取消。单次 `events read` 按本次采样结果返回，身份、协议及其他错误使监听退出。

原生保留最近128条事件，每个读者独立持有游标。落后于保留区返回 `events_gap`，须重新观察当前事实；身份变化返回 `events_identity_changed` 并停止，后续实例另行接入。镜像未提供通知气泡事件时返回 `unsupported_capability`；原生报告事件发布失败时返回 `events_unavailable`，旧文件只作历史保留。事件通知描述界面事实：`notification.opened` 提示发现气泡，`notification.closed` 表示该气泡不再待处理，关闭载荷的 pending/available 均为 false；`notification.observation_unavailable` 表示本端观察中断。后续业务结果按相应当前状态另行核对。

## 原生通知气泡

```bash
workbenches/workbench dev/GUI_NAME notifications
workbenches/workbench dev/GUI_NAME notifications respond @notificationCURRENT --button 2000
workbenches/workbench dev/GUI_NAME notifications respond @notificationCURRENT --button 2001
```

`notifications` 统一列出同一原生气泡类的所有种类，包含好友、组队、交易、任务、快递等；未识别种类保留整数 `native_kind`，`kind=null`，同样完整返回。来源槽的原始文字为 `source_text`；已证实的玩家、队伍、交互或任务标识分别保留，未知为 `null`。交易 `interaction_id` 与发送者 ID 是两个字段。完整气泡正文尚未提取，`text=null`、`not_covered` 包含 `rendered_body_text`，需要时用当前截图辅助，正文以实际读取结果为准。

气泡保留 `pending/available`、`expires_at_ms/remaining_ms`、当前 `window` 和真实 `buttons`。原生 duration 为0时两个期限字段为 `null`，表示没有自动到期时间；服务端有效期另行判断。按钮保留实际 `control_id` 和位置，2000标为 `primary`，2001标为 `dismiss`，其他语义未知。某些气泡只有关闭按钮；主按钮可能接受邀请、打开快递或进入后续确认界面，含义按当前气泡正文判断。

响应必须使用本次读取的 `ref` 和实际存在的 `--button`，引用绑定原生实例、运行和场景代次。过期、关闭或不可响应时返回 `stale_notification`，缺少按钮返回 `notification_button_unavailable`，按本次指定的按钮处理。GUI 使用当前控件位置，不重放固定桌面坐标。

返回的 `input_dispatched=true` 仅确认本轮桌面输入已派发；`after` 分别报告气泡是否还在、是否仍待处理及可响应，`effect` 保持 `unknown`。主按钮操作后气泡仍在属于正常结果，再次点击需重新读取后决定。输入派发后采样不可用时，结果保留该事实并返回 `observation_error`，派发按已提交处理。

业务结果另外核对：实际入队需要成员状态，接受交易邀请需要确认交易窗口，最终成交则是不同动作，需要独立明确授权；气泡消失与否作为界面事实单独记录。本接口只响应气泡按钮，物品、金币和成交由对应命令完成。组队成员接口和真实核验仍是缺口，见[客户端能力边界](CLIENT_LIMITATIONS.md)。气泡由 GUI 端提供。

## 动作与 Lua

角色动作写在 UTF-8 tick Lua 文件或含 `main.lua` 的目录脚本包中。示例在 `dev/NAME` 的 `scripts/tick_observe.lua` 保存用户脚本：

```bash
workbenches/workbench dev/NAME script describe tick_observe.lua
workbenches/workbench dev/NAME script run tick_observe.lua --ticks 10 --seconds 20
workbenches/workbench dev/NAME script start tick_observe.lua --seconds 20
workbenches/workbench dev/NAME script status
workbenches/workbench dev/NAME script status --session SCRIPT_ID
workbenches/workbench dev/NAME script cancel --session SCRIPT_ID
```

| 命令 | 支持与结果边界 |
| --- | --- |
| `script describe FILE\|DIR` | 只读本地 tick 策略文件或目录脚本包，输出 `main(context)`、有效 `@tick` 配置、声明参数和动态用法；输出不含 `mode` 字段，不执行入口。 |
| `script run/start FILE [策略参数]` | `run` 等待会话终态；`start` 等原生受理后返回。中断等待不会取消已受理会话。 |
| `script run/start DIR [策略参数]` | tick 目录脚本包：`DIR/main.lua` 为入口，其余 `.lua` 由入口按包内相对路径 `require`；会话状态可查实际装载模块，模块缺失/编译/运行错误带来源模块与行号。 |
| `script status [--session SCRIPT_ID]` | 只读全部会话 `scripts` 与最新 `script`，可按 ID 选择；tick 会话含调度、动作与所属输入释放事实。 |
| `script cancel --session SCRIPT_ID` | 精确取消指定会话并等待所属输入释放，其他会话保持。 |
| `stop`、`bridge stop` | 停止全部会话并释放输入；`stop` 保留为释放遗留按键的轻量入口。 |

`script run/start` 必须指定脚本路径，不能直接执行镜像 `/opt/beidou-pilot/bot` 中的入口或模块。启动主控走 [bot-start](#主控移动与狩猎)。调度、移动和战斗执行体由主控监督。工作台的 `/work/scripts/bot/` 为保留目录，不能运行其中的脚本；自备脚本请另取目录名，不与镜像混用模块根目录。

容器内用 `beidou-pilot --json script status` 查看 `scripts` 列出的主控与托管会话，再用 `beidou-pilot --json script status --session SCRIPT_ID` 核对指定会话。会话编号与 Web 作业编号不同。动态会话失败或被精确取消时，原生运行时只清理它所属的输入。需要释放全部会话时使用 `beidou-pilot --json bridge stop` 或逐个执行 `script cancel`；`pilot client idle dev/NAME` 只停止当前 Bot 目标，不退出主控。危险地图结束验证时也可直接关闭所属客户端。

`script describe/run/start` 的相对路径从所选角色的 `/work/scripts` 解析，例如 `tick_observe.lua`；绝对路径指向容器内指定位置，例如 `/opt/beidou-pilot/shared/scripts/examples/tick-jump-attack.lua`。单文件和目录包规则相同。运行期限用 `--seconds`（默认 30，范围 `0.001..4294967.295` 秒）或显式 `--continuous`；期限与单次调用预算独立。脚本日志由原生端写入所属实例桥目录的 `script-events.jsonl`，游戏效果另行核对。

tick 引擎按每会话频率档位到期调用 `main(context)`，通过 `context.state` 保留跨调用状态，通过 `context.game` 的只读领域观察，通过 `context.game.player` 提交方向与动作意图；调用频率、预算、领域字段和动作槽语义以 [Tick Lua API](LUA_TICK_API.md#tick-环境) 为准。tick 入口可以是单文件，也可以是目录脚本包：目录内固定 `main.lua` 为入口，其余 `.lua` 由入口用原生 `require` 按包内相对路径装载，模块文件保持原位置、不复制进会话目录；GUI 由原生把包根映射到本端文件系统，会话状态可查实际装载模块，模块缺失、编译或运行错误带来源模块与行号。完整示例：

```lua
-- @tick.gear 3            -- 1=10Hz，2=20Hz，3=30Hz默认，4=本端原生更新
-- @tick.budget_ms 100
-- @tick.overrun abort     -- 或 skip
-- @tick.abort_commit true
-- @option[type=int,default=5,min=1] ticks 观察次数
local function main(context)
    context.state.calls = (context.state.calls or 0) + 1
    local world = context.game.world
    if not world.ready then return end
    if context.state.calls >= context.options.ticks then return "done" end
end
```

```bash
workbenches/workbench dev/NAME script run tick_observe.lua --ticks 120 --continuous
```

脚本统一按 tick 引擎执行，无需声明引擎；未知或重复的 `@tick.*`、非法值在发布前拒绝。`@tick.gear` 接受 `1/2/3/4`，分别为 10Hz、20Hz、30Hz 和本端原生更新不节流，默认第 3 档；不接受前导零、符号或任意 tick 倍率。首次稳定回调立即执行，之后按绝对相位跳过过期周期，不突发补跑。固定频率是目标而非严格最大延迟。

默认单次预算 **100ms / abort / abort_commit=true**。用 `-- @tick.budget_instructions 100000` 替换 `-- @tick.budget_ms 100` 可改按 Lua 指令计数，不把停顿算作执行工作量。`--budget-ms N` 显式覆盖为墙钟预算。`abort` 默认提交已写草稿后以 `tick_overrun` 终止该会话并放键，`abort_commit=false` 则丢弃草稿；`skip` 仅中断本次回调。预算 hook 无法抢占阻塞的原生 C 调用，适用受信脚本而非恶意源码沙箱。

### 策略参数与状态

策略选项写在入口附近的 Lua 注释中；类型支持 `int`、`number`、`string`、`boolean`。非布尔参数没有 `opt` 或 `default` 时必填，声明默认值后可省略。布尔参数未声明 `default` 时可省略且默认为 `true`；显式 `default=false` 时省略则为 `false`。`min`/`max` 用于数值范围，`choices=a|b` 限定候选值。默认值、正向 flag 和显式值按 `choices` 校验，`--no-flag` 作为无值负向开关直接传入 `false`，不因 `choices` 未列出 `false` 而拒绝。Lua 参数名中的下划线映射为 CLI 连字符：

```lua
--- 在当前地图观察目标。
-- @option[type=int,min=1] mob_id 目标怪物模板 ID
-- @option[type=int,opt,default=1001005] skill_id 可选技能 ID
-- @option[type=boolean] observe_only 仅观察；省略时默认 true
-- @option[type=boolean,default=false] attack_enabled 默认关闭攻击
local function main(context)
    game.log("map=" .. tostring(context.scene.map_id)
        .. ", mob=" .. tostring(context.options.mob_id)
        .. ", observe_only=" .. tostring(context.options.observe_only))
end
```

`script describe FILE` 显示动态参数帮助及有效默认值。策略的 `context.options` 包含 CLI 值和声明默认值；`context.scene` 带有只读身份锚点 `instance_id`、`character_id`、`map_id`、`scene_generation` 及静态地形，调用方已有的 `context.route` 按原规则保留；普通 `script run/start` 当前不自动查询或注入路线。`context.scene.terrain.status` 是 `available`、`unavailable` 或 `unsupported`；只有 `available` 时才提供有来源的 `footholds` 与 `ropes`。换图与场景代次变化由原生 tick 引擎更新只读 `context.scene`，策略在 `context.state` 中管理自己的缓存。

`script status` 保留最新接纳的 `script`，并列出全部会话 `scripts`；每项含 `mode`、状态、原因、会话级 `control_released`，tick 另含有效 gear、实际调用 index/time/delta、场景代次、预算、超限策略及共享 `player` 动作状态。`player` 只区分当前输入槽和已开始的原生动作，不是角色 HP/buff。指定 `--session` 后 `script` 选择对应会话，`scripts` 仍保留全部会话；`command` 是最近命令，不能代替会话身份。同一客户端可追加多个 tick 会话，共享唯一角色状态机，后写覆盖；精确取消只检查目标会话终态及所属输入释放，需要全部停止时显式 `stop` 或 `bridge stop`。

动作设置返回受理，不代表技能已开始、命中或药效已发生；调用方以实际游戏事实核对结果。需要移动、战斗、用药等动作时写 tick Lua，不要把动作拆回 Python 逐帧控制。

## 技能加点

**手动转移已用技能点**：`skill-reset FROM TO --character-id CID --leave N [--buy]`。只接受本角色同一转的两项冒险家技能。`--leave` 是原技能要保留的等级，已达目标不打开窗口。默认只用现有卷；显式传 `--buy` 才会在缺卷时直接买对应转数的单张卷。自动加点不会调用它。

在安全地图确认角色、控制权、无在途业务和游戏内消费授权。和其他 GUI 操作一样，活动脚本会阻止洗点。只有明确要结束本台全部动作会话时，才可在同一输入锁内使用下例批次，避免常驻主控先恢复。批次停止会让本次主控按故障待命规则补位，不会接回原目标。

```bash
workbenches/workbench dev/NAME batch <<<'[["stop"],["skill-reset",4000001,4001003,"--character-id",CID,"--leave",0,"--buy"]]'
```

将 `CID` 替换为实际正整数。客户端从技能簿核对编号，以原版选点页和最终预览的技能图标、名称及增减方向确认选择。逐点核对原技能减一、目标加一、剩余 SP 不变、扣卷一张。`confirmed`、`purchased`、`spent` 分别为确认点数、买卷数和实际点券扣款。购买或使用后未确认会保留 `bot/skill-reset.pending`：先核对原角色的技能、现金栏、商城保管箱和扣款；只有明确结果后才能停机归档该记录，不要直接重发。原版一转飞侠已实测；其他转数按同一窗口规则识别，不匹配时不确认。

已实测的隔离开发服务端对技能前置不足未作校验；当前客户端负责拦截该情况。维护者已接受这是已知限制，不能由此推断其他服务端的校验行为；不绕过客户端门禁，也不把服务端接受请求视为前置条件已满足。

当前目标是支持冒险家职业群（job `0`、`100`–`522`，含初学者技能 `1000`、`1001`、`1002`）；骑士团、战神、Evan 等其他职业群不在本阶段范围。

```bash
workbenches/workbench dev/NAME skill-up 1001003 --points 1
```

`skill-up SKILL_ID [--points N]` 要求正整数技能 ID 与点数，点数默认 1。先确认角色、技能和加点授权。GUI 逐点请求，每点核对同一角色的技能等级增加 1、剩余 SP 减少 1 后才继续；原生端检查职业、技能和上限等条件。中途失败的 `details.confirmed` 保留已确认的点数；`skill_up_unknown` 表示请求已发布但结果未知，先重新观察，不要重放。以冒险家职业群为目标；冒险家初学者技能使用新手技能组 `0` 的三项计算独立余量：`min(等级−1, 6)` 减去对应三项技能等级之和，不以总 SP 代替。其他职业群不承诺。

GUI 不打开技能窗口，使用原生游戏线程协议逐点调用。普通技能候选覆盖已核验的冒险家职业；原生端仍需两次确认技能属于当前职业祖先组，候选不等于允许加点。初学者技能候选为普通冒险家职业的 `1000`、`1001`、`1002`；原生端核验技能组成员及可见性，范围外返回 `skill_up_unsupported`。初学者点数以角色等级及十二项基础技能等级计算。每点先核对剩余 SP，原生端在调用前核对本批剩余点数、有效等级上限和技能条件；确认同一实例、运行、角色与场景下等级增加 1、SP 减少 1 后才继续。中途失败返回已确认点数；结果未知时停止，不自动重发；请求超时的详情包含 `request_id` 和 UTC Unix 毫秒 `deadline_ms`，应在截止后继续观察，截止也不能证明原生调用未发生。原生端另对整批剩余点数执行阶段累计加点门禁，超出或事实不可用时拒绝；组缺失、结构异常或技能非成员时返回 `skill_up_group_unavailable_or_not_member`。恢复后的 GUI 无窗口加点已在开发服实测战士多点与法师单点等场景；其他职业群不在本阶段范围，超时场景仍待验收。

外部 CLI 通道保留原有并发边界：存在活动 tick Lua 或共享动作意图时返回 `input_busy`。常驻 Lua 只能从自己拥有的动作槽调用 `player.skill_up(skill_id)`；该通道不绕过校验，而是复用同一原生单点事务，并在消费动作后调用。常驻确认以同角色、同职业、目标技能基础等级恰好增加1为准，允许该期间升级导致剩余 SP 同时增加；外部 CLI 的逐点确认仍严格要求对应 SP 减少1。

GUI 每个成功确认的加点结果含 `request_id`、`run_id` 和 `fence_status`；批量结果在 `allocations` 中逐点保留它们。观察到加点生效后，客户端立即通过原生只读核对记录该点并释放门禁：`fence_status=confirmed` 表示门禁确认；`unresolved` 或 `unknown` 表示该点的等级和 SP 变化已观察到，但门禁状态未确认，**不得重发该点**。批量加点在门禁未确认且仍有剩余点时停止，错误详情 `confirmed` 保留已确认的点及请求 ID。单点和批次最后一点仍返回已确认结果及门禁状态，调用方不得将门禁未决当成该点未生效；后续加点前应在同一运行实例核对。结果未知时从错误详情取得原请求 ID；可在同一客户端运行及同一角色下显式核对原请求：

```bash
workbenches/workbench dev/NAME skill-up-reconcile 1000 --request-id 0123456789abcdef0123456789abcdef
```

该命令只核对待确认记录，不发加点事件；`confirmed` 表示已观察到原请求的等级与对应点数变化，`unresolved` 表示仍无法确认且不会解除待确认状态。同一运行及匹配角色、职业下，可用原请求 ID 再次显式核对已确认记录；记录变为 `unresolved` 时，会保守阻止当前运行的后续加点。进程重启或角色变化后不能用它恢复原运行的记录；重启不证明旧请求未生效，不能将未确认当作未加点或自动重发。

**当前范围：**目标是冒险家职业群（`100`–`522` 的普通技能及初学者技能 `1000`、`1001`、`1002`）。骑士团、战神、Evan 等其他职业群不在本阶段范围。GUI 遇到范围外技能返回 `skill_up_unsupported`；旧窗口路径的 12 个初学者技能支持不在当前目标内，出现真实需求再评估。

## 正常复活

`pilot action submit dev/NAME --json '{"action":"revive"}'` 要求开启 `revive`。机器人运行时，请求交给当前主控，按实例、角色和会话核对，同一轮自动复活不另点一次。回执等到同一角色恢复且位置可见才成功。未启动机器人且没有活动输入时才走独立复活路径。死亡时启动 Agent 主控，复活换图会暂停原生采样；发现子会话时只在原期限内重读过期快照，不重发启动请求。

`revive` 提交一次普通复活请求。HP 已知为正时返回 `already_alive` 且不发送请求；角色或 HP 读数不可用时拒绝操作。命令调用共享 tick Lua 的 `player.revive()`，只在唯一已识别复活窗口及其启用的确认按钮可验证时调用原版窗口确认动作。请求派发不表示恢复成功：命令只在同一角色 ID 的 HP 为正、地图与位置有效且复活窗口消失时返回 `revived`。超时或身份变化时停止，不重发。

## AP 自动分配

`workbenches/workbench dev/NAME auto-ap` 无参数，提交一次当前全部剩余 AP 的自动分配请求。GUI 直接调用属性窗口按钮下层的原版自动分配 workflow，并继续用原版确认 modal 完成事务；不会打开属性窗口、发送快捷键、点击坐标或依赖窗口焦点。不支持的版本或职业返回 `unsupported_capability`。服务端负责最终校验，不直接修改数据库。

AP 已为 0 时返回 `status=unchanged`；确认同角色 AP 已归零且属性增量合计等于原 AP 时返回 `status=allocated`。两者都返回 `before`、`after`（含 `strength`、`dexterity`、`intelligence`、`luck`、`ability_points`）、`allocated` 和 `remaining_ap`。`unknown` 表示结果未确认，先观察同一角色的属性和剩余 AP，不重复请求。完整职业覆盖不作保证。

## 原版 GUI

GUI 镜像包含 CLI、Lua、Wine/VirtualGL 和匹配的桥 DLL。资源路径从公共 `private/workbenches/config/resources.json` 读取；原版客户端只读挂到 `/client`，`game_data` 指向的 `Data/` 只读挂到 `/data`，供 Catalog 使用共享原生解析器。工作目录使用相同入口：

```bash
workbenches/workbench dev/GUI_NAME build --ref main
workbenches/workbench dev/GUI_NAME open
workbenches/workbench dev/GUI_NAME rebuild --ref COMMIT
workbenches/workbench dev/GUI_NAME doctor
workbenches/workbench dev/GUI_NAME snapshot
workbenches/workbench dev/GUI_NAME preview > /tmp/beidou-preview.png
workbenches/workbench dev/GUI_NAME close
```

当前启动器配套的 [GUI Compose](../docker/compose.yaml) 装配本次 `--ref REF` 所选镜像。原客户端只读挂到 `/client`，镜像内的桥位于 `/opt/beidou-pilot/native/ijl15.dll`。容器在 `$CLIENT_ROOT/client` 生成可写运行副本，`Data/` 读取原只读目录，`2ijl15.dll` 图片库仍保留；外部原始文件保持只读。CLI、桌面输入和录制直接使用本容器的桥和显示环境。

GUI 容器在自身网络命名空间启用回环游戏端口 NAT，连接已核验目标，服务端公告地址保持原样。Wine prefix 的宿主数据位于角色级 `/work/runtime/default/prefix`，并以独立 bind mount 映射到本次 `$CLIENT_ROOT/runtime/prefix`，因此旧提交镜像也能按原路径使用同一角色的持久前缀；运行日志和桥数据仍位于本次 `$CLIENT_ROOT/runtime/`，均需允许 `1000:1000` 读写。旧版运行布局会在所属客户端正常 `close`、下一次启动或 `workbenches/cleanup-runtime --apply` 时迁移最后一次登记的前缀；角色级稳定前缀是后续保留副本，更早的前缀随历史 `RUN_ID` 目录由清理入口显式回收，活动实例始终保留。硬件路径使用 `/dev/dri/renderD128`、`DISPLAY=:97` 的 `1920x1080x24` Xvfb 和窗口管理器、VirtualGL EGL；Wine 虚拟桌面提供原客户端所需显示模式。GUI 启动诊断日志写入本次运行目录。

构建成功、环境检查和实际入图分别记录；涉及动作时另核对实际游戏结果。Docker 部署的 [Web 控制台](../web/README.md) 用认证 WebSocket 调用同一宿主 `remote` 入口，每条 noVNC 连接动态定位唯一 `beidou.exe` 的最大内容窗口，并通过单次 `x11vnc -inetd -clip` 只转发该游戏矩形的画面、鼠标和键盘流。同一工作台允许多条远程连接，远程会话不取得 `maple-input.lock`，也不因活动 Lua、残留按键或其他控制会话拒绝建立；并发输入按到达顺序作用于 X11。断线时只补发当前连接能够确定的键鼠释放帧并结束对应 x11vnc。RFB 不监听容器 TCP 端口，剪贴板保持关闭。

以下列出 GUI 的窗口操作：

| 命令组 | 用途 |
| --- | --- |
| `talk TARGET`、`dialog` | 游戏线程调用原版 NPC 交互。原版等待关窗期间，只接续同一角色、场景及 NPC 聚焦对话中已核对的选项或按钮点击；结果不明时观察现场，不重发。 |
| `quick center`、`quick click SELECTOR` | 原生打开脚本中心，并通过客户端窗口消息点击当前对话页选项；不移动桌面光标 |
| `quick claim newbie` | 领取新人福利，核对金币与点券的实际变化 |
| `quick claim daily` | 为当前角色签到一次，以成功提示为领取结果，不核对具体物品或数量 |
| `quick claim online --tier MINUTES` | 按账号今日累计在线分钟数领取指定档位，以结果页为成功证据，不核对具体物品或数量 |
| `quick redeem --count N` | 单批兑换 1～100 本北斗卫星指导书；核对三栏空间、扣书、五项实物和余额 |
| `quick expand --capacity N` | 确认消耗栏当前总容量为 N 后，花 6,800 点券购买 8 格并退店 |
| `quick advance --job JOB_ID` | 从脚本中心快速转职一次，以同一角色实际转为指定职业为准 |
| `quick teleport plan --to MAP_ID` | 只读查询超级传送候选落点、参考费用和剩余门户路线 |
| `quick teleport apply --destination MAP_ID` | 选择指定的菜单落点，核对实际到图与扣费 |
| `click REF` | GUI 激活引用或桌面坐标 |
| `ui read`、`ui input-status` | 读取已识别窗口；后者汇总独立 UI、商店、桥状态以排查输入，均不发送输入 |
| `equip ITEM` | 普通唯一槽位走原版背包点击换装 |
| `pet check ITEM --slot SLOT`、`pet summon ITEM --slot SLOT [--pet-instance INSTANCE]` | 单宠出战核验和受控召唤。需先停止脚本。传入实例号时须从原生快照确认同一只。普通现金页可滚回原槽，仅在明确收起且前台槽位复核一致时双击一次，已出战不切换。不购买宠物。 |
| `pet offers` | 核对无宠、空保管箱、前 24 格空位、余额和原版在售单品，浏览后退出商城，不购买。 |
| `dialog dismiss-notice --npc-id 9000066` | 仅限 Agent 主控在原角色放键后交接，核实单一、非脚本、无选项的任务说明页，点一次结束并复读；不会选择任务或确认交易。 |
| `pet wear ITEM --slot SLOT --pet-id PET --pet-instance INSTANCE` | 已穿跳过。背包前 24 格用于定位待穿实物；双击后只按原宠目标装备栏确认，不要求原槽清空。 |
| `pet wear-set --manifest LIST --pet-id PET --pet-instance INSTANCE --origin X Y HP` | 仅供主控交接。按预设顺序列出本批 `物品号:原槽;`，逐件按原宠装备栏确认。`completed` 是本批已穿件数，不代表整套齐全。可借用已开的普通背包，双击前激活。掉血或旧场景失效时交回进度，主控按实物重新安排；坐标变化不影响验收。 |
| `pet fill-set --manifest LIST --pet-id PET --pet-instance INSTANCE [--buy]` | 仅供原主控同角色交接。`pet` 允许取回缺件；`--buy` 另需 `pet_buy` 和 `cash`，会实际消费点券。`withdrawn`、`purchased`、`spent` 分别记录取回旧库存件数、新购件数和实付点券。`filled`、`partial` 说明物品是否齐备，不代表穿戴成功。 |
| `pet feed 2120000 --slot SLOT --pet-id PET --pet-instance INSTANCE --fullness N --before COUNT` | 只在饱满度严格低于 70 时通过 tick `use_item(2120000)` 喂一次。槽位与宠物参数用于核对，不指定游戏目标。同一实例饱满度上升或食品数量减少，任一发生即确认成功。 |
| `pet hp ITEM --slot SLOT --pet-id PET --pet-instance INSTANCE --previous OLD`、`pet mp …` | 原宠目标药栏已达标时返回 `already_bound=true`。改栏前核实对应挂件、药栏和现药，调用原版配置功能，不开窗口，在原图按原宠目标药栏确认。 |
| `hotkeys`、`bind` | 读取当前键位、拖放绑定物品或技能 |
| `shop read/open/buy/sell/close` | 普通商店读取、精确 NPC 开店、指定买卖与关店；开关和交易均由游戏线程调用原版语义函数并以后验观察确认 |
| `shop read --include-recharges` | 仅按背包实际持有的飞镖、子弹和当前商店有价的基础商品核价，返回未满组 `recharges` 和可购组 `groups`，包含精通加成。卖出行 `raw_price` 不是充值费用。 |
| `shop read --no-names` | 省略商品名称查询，主控交接使用此模式。可与 `--include-recharges` 组合，报价和原槽校验不变。 |
| `shop recharge ITEM --expect-npc NPC --slot SLOT --quantity-before N --capacity CAP --cost PRICE` | 按消费栏原槽充满一组，核对原版消费页中的可见行、唯一充值确认窗、原组充满和精确扣款。其他同类槽位不能变化。 |
| `shop buy-group ITEM --expect-npc NPC --capacity CAP --cost PRICE` | 只买一组基础海星镖或子弹，按一个新满槽和整组价格核对，不替换已有组。 |
| `cashshop read` | 只读商城商品页、三种点券余额、页码、商品与确认窗/提示窗候选 |
| `cashshop open`、`cashshop close` | 原生进入现金商城；或点击商城 EXIT（Return to Game）退出并确认角色回到游戏场景 |
| `cashshop expand --type equip\|use\|setup\|etc` | 已校验的点券购买扩容事务；核对点券差额与对应背包栏位 +8 |
| `cashshop buy --sn SN`、`cashshop buy --item ITEM_ID` | 已校验的任意商品点券购买；只核对点券差额与窗口状态 |
| `cashshop ... --dry-run` | 只读预检，不发送任何商城输入 |
| `screenshot [NAME]`、`record NAME` | 当前窗口截图或有界逐帧记录，不发游戏输入 |
| `record-map NAME` | 只读录制旁观角色当前地图的所有已同步场景和远端攻击；见[旁观录制地图](#旁观录制地图) |

`cashshop read` 提供运行时商品页、三种点券余额、当前分类/子分类/页码、本页商品身份候选、确认窗与提示窗候选，以及商城窗口的绘制原点；未识别到商品窗口时不能推断商城一定关闭。`cashshop open` 绑定当前 `instance_id/run_id/native PID/scene_generation/character`，在游戏线程重新核对角色空闲后发送一次进入现金商城请求（`ENTER_CASHSHOP`），只有观察到商品页才返回 `opened`；结果未知返回 `cashshop_not_confirmed`，不自动重放。`cashshop close` 只点击商城底部条上的 EXIT（Return to Game，control 1003）并确认商品页消失、原生桥重新报告角色回到可操作场景；它不等于关闭客户端进程。

`cashshop expand`/`cashshop buy` 先确认商品页在场、无确认窗/提示窗、余额校验通过；再按 SN 前缀确定分类页签与子分类（SN 前十进制位为分类号、随后两位为子分类号），用校准的页签/子分类位置点击切换分类；商品页内用 `Page_Down` 逐页翻页（循环回起始页即停止）定位含目标 SN 的页，购买按钮位置由原生观察到的商品页绘制原点和该槽位按钮矩形算出。点击购买前要求目标槽位的购买按钮处于可用态，不可用时报告 `cashshop_purchase_disabled` 且不点击。

**打开确认窗和提交付款分开处理。** 等待后仍未出现提示或确认窗、同一商品与槽位及三种余额均未变时，工作流最多再尝试打开一次。只在唯一确认窗内的商品地址、SN、ItemId、售价与校验和一致时点击一次“确定”；不一致时点击“取消”并报告 `cashshop_modal_mismatch`。重复购买同一道具时客户端先弹“该道具已存在”确认窗，CLI 点击其“确定”后继续等待标准购买确认窗；单按钮信息提示窗按未成交处理并关闭。确认后以点券余额恰好减少商品售价、另两种余额不变作为成交证据；`expand` 还要核对目标背包栏位恰好 +8。购买后如出现服务器提示窗，用该窗口自己的确认按钮关闭；随后默认点击 EXIT 退出商城回到游戏（`--keep-open` 保留商城）。点券余额变化不符、栏位未增加或确认窗后状态不明时返回对应错误且不重试。

商城 UI 的点击位置来自本客户端构建的校准布局（分类页签中心、子分类行、商品页绘制原点），每次点击后都会用原生观察的状态变化复核；客户端版本、分辨率或商城布局变化会导致页面不变化并 fail-closed，不会盲点继续。购买确认窗默认支付方式在该客户端为点券，CLI 在后验中同时核对信用卡与抵用券余额未变化，不保证其他支付方式。商城购买依赖具体客户端构建的布局校准，尚未在常驻服验收；手工成交不代表 CLI 自动交易已通过验收。

`talk TARGET` 从当前完整快照选择唯一 NPC，并发布绑定 `instance_id/run_id/native PID/scene_generation/character/deadline/NPC object/template/坐标` 的一次性原生请求。游戏更新线程与普通商店串行，重验角色空闲、阻塞窗口、NPC 对象池、引用身份、坐标和距离后调用原版 NPC 交互函数；明确拒绝表示未调用，可以由操作者重新读取现场后重试。调用边界后的异常、结果文件丢失或超时只作为 unknown，CLI 仅观察实际窗口，不发送桌面双击也不自动重放。打开后优先以实际 `npc_id` 或已核验代理关系确认目标。当前自定义顶层窗口白名单仅包含 Duyi `9010009` 的“冒险岛上门服务/寄包裹”：CLI 在调用前保存完整 UI window baseline；只有 native transport 明确 `sent`、实例/run/原生 PID/场景/角色仍与请求一致，且恰有一个 baseline 中不存在的新 `instance_ref` 同时取得 focus 与 keyboard handler，并精确匹配 `290×541`、vtable 序列 `0xafd0c4/0xafd078/0xafd074`、按钮 control ID 至少包含 `2000/2030/2031/2032` 时，才返回 `status=npc_window_opened` 及原始 window descriptor。运行时地址与 `instance_ref` 只用于本次 baseline/focus 关联，不作为稳定白名单。其他 NPC、已有窗口、额外新 modal、未聚焦窗口、无键盘处理者、指纹不符或 transport unknown 均不作成功确认。transport 已 `sent` 后读取 dialog/shop/ui/bridge snapshot 的任一 `ClientError` 统一转为 `talk_not_confirmed`、`talk_result=unknown`，并携带请求、观察错误与已见候选；不会再次调用 NPC 或发送桌面输入。对话页内的 next/select/yes/no/close 继续按当前窗口按钮处理。普通对话关闭后是否恢复输入必须以实际位移核对，`held_keys=[]` 不能单独证明恢复；尚未复现关闭后冻结时不增加猜测性的原生关闭路径。

`shop buy/sell` 不再通过桌面鼠键切换商店页签、滚动商品行、点击买卖按钮或填写数量框。CLI 发布绑定 `instance_id/run_id/scene_generation/character/window/NPC/deadline` 的一次性请求，客户端在游戏更新线程重验 V17 可执行文件与调用点、活动商店、忙碌状态、商品或库存槽位；卖出会在客户端内部按目标库存类型重建报价。自动出售装备时，`shop sell ITEM --slot SLOT --subject-fingerprint FP --dominator-slot NEGATIVE_SLOT --dominator-fingerprint FP` 三项身份门禁必须同时提供，且只允许正装备槽中的单件普通装备；Python 发布前和游戏线程发包前都重新核对待售内容与当前支配者，任一变化明确拒绝。原客户端发送函数只调用一次，随后仍以库存数量和金币按报价同时变化确认成交。明确拒绝表示未发送；请求结果或后验效果未知时返回 `shop_trade_not_confirmed`，调用方必须核对现场且不得自动重放。购买请求绑定观察到的购买页签；页签变化、列表或商品不一致时拒绝发送。筛选页由原生映射表转换为发包索引，并再次核对原始商品和价格；旧桥缺少页签观察时拒绝购买，CLI 和桥需使用同一版本。可选 `shop sell 4000000 --slot 2 --count 4 --max-proceeds 12` 限制本次出售的金币总收入；上限必须为正且不超过 `4294967295`。游戏线程使用现场单价乘数量核对，超限以 `shop_action_rejected`／`shop_sell_proceeds_limit` 拒绝且不发送。该路径直接发送一次请求，不代替服务端结果核对。`shop open --npc-object-id OBJECT --npc-template-id TEMPLATE` 绑定当前场景中的精确 NPC 对象；Python 发布前要求唯一身份和 100 范围，游戏线程重验 scene、character、对象池、状态与 200 范围后调用原版 NPC 交互函数。`shop close` 绑定当前唯一普通商店窗口、token 与 NPC，在游戏线程调用原版关闭按钮处理函数并以后验窗口消失确认。两者与买卖串行，明确拒绝不调用；调用后结果未知时不得自动重放。自动商店生命周期不使用 `talk`、桌面鼠标、窗口焦点、图形坐标或快捷键。

`shop sell` 手动卖出部分堆栈时，`completed=true` 表示该笔数量和金额已核实，`slot_cleared=false` 表示原槽仍有物品。卖完整槽须确认原槽实际消失。主控的职业不适配出售走 [tick 商店事务](LUA_TICK_API.md)，不改变 CLI 的装备双指纹参数。

`quick center` 绑定当前 `instance_id/run_id/native PID/scene_generation/character`，发布一次空 payload 的 `ENTER_MTS`（`0x9C`）请求；只有观察到 `npc_id=9900001` 的对话页才返回 `opened`，结果未知返回 `script_center_not_confirmed`，不自动重放。服务端 `use_mts=false` 时帮助按钮和本命令都会打开脚本中心；`use_mts=true` 时请求会进入真实交易所，本命令只按对话页后验判断，不会继续往交易所发选择包。

`quick click SELECTOR` 读取当前脚本中心对话页，按选项的游戏内矩形中心，先通过 Win32 `SetCursorPos` 定位客户端自身的光标，再向游戏窗口分帧投递 `WM_MOUSEMOVE/WM_LBUTTONDOWN/WM_LBUTTONUP` 消息，由客户端自己完成对话选择状态机。它不使用桌面鼠标注入、不依赖窗口焦点，也不按屏幕坐标点击。页面已关闭、没有可点击选项或选项缺少游戏内矩形时拒绝；点击后以页面正文、类型或选项变化确认为 `clicked`，未变化返回 `script_center_not_confirmed`，不重放。`quick center` 与 `quick click` 都要求角色状态新鲜且原生输入空闲。

直接构造 `NPC_TALK_MORE`（`0x3C`）裸包会让客户端断开重连，已废弃该路径；`quick choose` 保留用于对照复现，不再作为正常入口。

`shop open [ITEM_ID] --npc-template-id TEMPLATE --npc-object-id OBJECT` 中，可选的装备编号只用于查找商品。例：`shop open 1372005 --npc-template-id 1031000 --npc-object-id OBJECT`（替换为现场对象）。推荐页已显示该物品，或已在全部页时不切页；否则按购装和换装授权尝试切到全部页。`opened` 仅指开店，`tab_attempts` 为切页输入次数，切页受阻另记 `quote_error`。实际询价使用切页后本店的货单。此操作不购买、不穿戴。

### 共用快捷服务

```bash
workbenches/workbench dev/NAME quick claim newbie
workbenches/workbench dev/NAME quick claim daily
workbenches/workbench dev/NAME quick claim online --tier 60
workbenches/workbench dev/NAME quick redeem --count 1
workbenches/workbench dev/NAME quick expand --capacity 24
workbenches/workbench dev/NAME quick advance --job 110
workbenches/workbench dev/NAME quick teleport plan --to 101000000
workbenches/workbench dev/NAME quick teleport apply --destination 101000000
```

`plan` 不打开菜单也不移动角色。目录包含 72 个不同落点，其中城镇和练级图共 56 个可中转，其余副本类落点仅可直达。目标本身在目录中时只返回零跳直达候选；也可以在仓库根用 `cli/beidou-pilot quick teleport plan --to 101000000 --json` 离线查询。其他目标按当前实例原生普通门户路线的剩余段数、参考价和地图号排序；没有运行实例或无法核实时返回 `unavailable`。选点不替代跨图路线规划。

领奖、转职和付费传送分别要求开启 `rewards`、`advance` 和 `paid_travel`。兑换要求 `manuals`，扩格要求 `expand` 和 `cash`。上述写操作要求已入图、无活动动作脚本、输入已释放且对话和商店已关闭。一次操作全程持有输入锁，单步 `quick center/choose/click` 使用同一把锁。接收可选 `--request-id`（32 位小写十六进制），同一运行目录内同号不重新执行，返回 `duplicate`。请检查 `data.status`，不能把顶层 `ok` 当作成功。`rejected` 表示未提交最终动作或游戏明确拒绝；`unknown` 表示结果不明，先看实际对话和角色状态，不重发。

**手动 `quick redeem` 和 `quick expand` 会实际扣书或消费点券，不受[主控闲时策略、冷却和每日次数](../bot/README.md#闲时补药与扩格)限制。** 先核对没有未决收据，角色落地并收起背包。下列两项成功均返回 `claimed`：

- `redeem` 按指定份数兑换，不自动缩量。按 1.12 默认堆叠计算，消耗栏能收三种药，其他栏能收召回石，现金栏能收高级快乐百宝券即可。不提前计算扣书腾出的空间。双击原版普通背包内的书，输入份数并逐项核对确认页，份数或奖励不符不兑换。回执 `items` 按物品号给出增减量，`mesos` 和 `credit` 分别为金币和点券增量；经验只核对奖励清单，不作到账判据。
- `expand` 的 `--capacity` 是 `inspect inventory` 返回的 `capacities["2"]`，不是空格数或目标容量。示例为 24 → 32；若当前容量不同或超过 88 则不买。付款前核对授权、商品标价、余额和原容量，退店后复核 `capacity_before`、`capacity_after` 和实付 `price`，不要求地图或场景代次不变。独立的 `cashshop expand --type use` 是另一条手动商城购买命令，不走主控调度。

其他快捷服务：

- `claim newbie` 只处理新人福利。确认页显示的数额必须与领取前后实际金币和点券差额都一致，才返回 `claimed`；已领页返回 `already_claimed`。已有领取结论但未能关窗时另报 `close_error`。
- `claim daily` 点选即签到。开发服先登记再给物品，消耗栏没有空位时拒绝操作；看到成功提示即返回 `claimed`，已签提示返回 `already_claimed`。不核对具体奖励物品或数量。
- `claim online` 必须传 `--tier`，可选 `10/30/60/120/240/360/480` 分钟，其他两类领取不能传。只点击本档“领取”，确认页仍属于本档并提交后，看到无选项结果页即返回 `claimed`；不核对具体奖励物品、数量或已领标记。菜单已领时返回 `already_claimed`，时长不够返回 `rejected/insufficient_time`，背包不足返回 `rejected/inventory_full` 并保留原提示。已识别的菜单返回 `online_minutes`、`claimed_tiers`。领取前的失败若能确认尚未提交发奖，会标记 `reward_submitted=false`。

  组队任务关内地图（废都 `103000800`～`103000805`、`103000890`，时空裂缝 `922010000`～`922011100`）不发起或提交 `claim daily` 或 `claim online`，返回 `rejected/party_quest_map`。已提交领取后才进入这些地图的，看到的结果页仍可确认本次领取；后续不重发。

  签到和在线领取在最终点击前检查游戏日。若已跨日或两秒的点击有效期可能跨过北京时间零点，结束旧页并返回 `rejected/reward_day_changed`。[Agent 主控](../bot/README.md#自动签到与在线奖励) 默认自动签到、领取在线奖励；这些命令供无活动脚本时单独使用，无须在 Bot 运行时另行调用。

  若本次窗口、角色、场景、焦点、正文与选项都不变，仅布局变化，点击前可在 1.5 秒内重读同一页。仍无法定位时只尝试结束已核实的本页，不再点击领取。进入在线列表或选择档位被明确拒绝时，保留 `script_center_rejected`，只按原页观察序号尝试结束，关窗失败另报 `close_error`。原生桥在移动和按下前复核同一菜单及结束按钮；焦点、窗口或控件布局发生变化时不按下。流程结束后，只有下一步操作确实被挡住时，[常驻主控才处理对话](../bot/README.md#遗留对话自动恢复)，不会再次签到或领取。

  脚本中心点击已按下后，即便超时也向原窗口松开。过期、窗口丢失或无法确认松开时，点击结果为未知。回执不明时只观察后继页，不能重发选择；仅在核实对应的列表和本档确认页后继续。宿主续启失败记录 `stage`、`code`、`script_submitted` 及已取得的奖励结果；`script_submitted=false` 仅说明启动请求未发出，不说明奖励是否到账。

  发奖只确认一次。点击回执丢失时仍在本次事务内只读等待结果，`reward_receipt_unconfirmed` 表示未等到结果页。看到无选项奖励结果页后，只在原页面内重试关闭；窗口、焦点或正文变化就停止，不处理后来的页面。`close_attempts` 记录结果页关窗尝试次数；失败另报 `close_error`。`reward_close_unconfirmed` 表示重试后仍未确认关闭，不代表发奖失败。签到和在线奖励以结果页为成功证据，不因换图、换场景或物品未回读而改判；新人福利仍核对金币与点券实际变化。
- `advance` 的 `--job` 是冒险家**下一转**职业，不是最终培养目标。打开首页前先等镜头停稳；视口持续变化或不可读时返回 `rejected/camera_unsettled`，不打开菜单。命令逐页核对转职官引导、选项编号和文字，不替游戏判断等级。成功示例：`{"status":"changed","before":100,"after":110}`。条件不足返回游戏原文；不以技能初始化推断四转成功。若转职后直接出现新手任务传话列表，仅在职业已匹配时结束该列表，不选择任务。自动培养由 Agent 主控调用同一事务。
- `teleport apply` 只执行一个指定落点，不代替调用方跑完余程。核对当前页面的名称、标价和可点击范围，不读钱包。提交前对话页或焦点尚未稳定时，只在尚未派发点击的情况下等待并重读同一页，超时仍按 `dialog_changed` 拒绝；页面内容真正变化不会继续点击。原角色换场到达目标即返回 `arrived` 和 `map_id`；`price` 是菜单标价，不代表实扣，不再返回 `mesos_before`、`mesos_after`。目的地点击已确认、整个等待期仍在原场景时返回 `blocked/teleport_blocked`，不推断是钱不够还是其他原因。点击未确认、加载或观察中断且未确认到达时仍为 `unknown`，不重放。

快速转职和超级传送在翻页后允许旧窗口与后继页之间有一秒空窗，只观察，不重发点击。原窗口、正文、选项编号与文字、按钮编号不变而坐标变化时，工作流重新确认布局稳定才点击。开窗或翻页未确认、但尚未尝试最终选职业或付款时返回 `rejected`，不代表没有残留窗口。最终操作可能已经派发而效果未明仍为 `unknown`，不重放。

`ui input-status` 依次读取 UI、普通商店和桥快照，分别报告可用性；它们不是原子同帧快照。`input_recovered=null` 表示未证明游戏输入已恢复：即便 `held_keys=[]` 或会话 `control_released=true`，仍需观察实际位移。可对照同一 `instance_id/run_id` 的后续快照、窗口链、键盘处理者、`character_updates` 和 tick profile 的变化；profile 是运行时累计值，不能只看一次采样。`shop close` 仅当商店观察与 UI 窗口链均可用且未见已识别商店窗口时返回关闭成功；观察冲突或不可用返回 `shop_close_not_confirmed`，不额外盲点或发送 ESC。该检查也不证明输入恢复；失败时停止依赖移动的脚本，必要时通过工作台关闭并重开客户端。

GUI 的 `inspect skills` 可选返回 `skill_point_books`（原版分册 key 到点数的映射）和 `skill_point_books_complete`。原版相关代码指纹、链表边界与安全字节校验通过时才返回映射；代码指纹不是完整客户端 build 身份认证。失败时为 `null`/`false`，旧桥可能不提供字段。空映射仅代表该次可读取的链为空，缺失 key 不是已确认的零点数。字段没有已核验的职业、技能页对应关系，不能据此直接加点；`complete=true` 只表示链表结构遍历、校验和角色及首指针复核通过；它不是一致快照，不校验节点在采样期间的原地变化，不能用于加点。当前只有静态布局证据，尚无特殊职业实际样本。

GUI 的 `inspect skills` 可选返回 `skill_level_deltas`（技能 ID 到有符号动态增量的映射）及 `skill_level_deltas_complete`。仅原生映射结构完整读取并复核通过时后者为 true，此时空映射表示该次观察无记录；读取失败时映射为 `null`、完整性为 false，旧桥可能不提供这两个字段。完整性只表示结构遍历及表头、桶指针复核通过；单个映射也不是原子快照，节点值可能在读取期间原地变化，跨映射同样不保证一致性，也不证明增量来源。不得将完整性标记作为一致快照或加点预检依据；目前仅有静态布局证据，没有非零增量的真实客户端实测。原版普通技能只在基础等级非零时加同 ID 增量，特殊技能另有分支，不能把该映射直接当作有效等级或加点上限。

`ui read` 的 GUI 技能窗口中，`skills.resource_counts` 与当前窗口的 `skills.ids` 按数组索引一一对应，表示已校验原版 PCOM 绑定的资源等级数量候选，不是角色当前技能等级或可加点上限。固定版本校验失败、读取不完整或值超出保守支持范围 1–255 时，对应项为 `null`；该范围不是游戏等级上限。旧桥可能不提供此字段，窗口之外的技能不在此列表中。

引用来自本次快照，换图、对话翻页、重登或目标变化后重新读取。任务/奖励、消费和交易按一次派发处理；以当前完整正文和实际变化判断。GUI 输入只允许一名明确操作者。

## 旁观录制地图

让独立旁观角色进入要录制的服、频道和地图。旁观端使用包含本功能的 GUI 镜像，地图上的其他玩家照常使用自己的客户端。以当前地图为单位采集全部本端数据，无须指定被录制角色；即使地图暂时没有其他玩家，也可开录。

```bash
workbenches/workbench dev/NAME inspect scene
workbenches/workbench dev/NAME record-map manual-demo --seconds 60
```

默认录制 60 秒、场景采样间隔为 50 毫秒；支持 `--seconds` 0.1～600、`--interval-ms` 25～1000。录制名只接受 1～64 位 ASCII 字母、数字、短横线和下划线。它不发送游戏输入、不接管活动脚本、不自动移动。旁观端换图、同地图重新进场或重开时不接续新场景；提前结束保留数据并返回 `record_map_incomplete` 及摘要。记录写入容器 `CLIENT_ROOT/captures/map-NAME.jsonl`（对应角色目录下 `runtime/default/RUN_ID/captures/`），文件权限 `0600`，同名不覆盖。文件含同图角色数据，保留在所属工作台，不纳入 Git。

JSONL 文件以 `schema=beidou-map-recording/v2` 标识。相较 `v1`，录制不再接收 `--character-id`，也不输出 `target_character_id` 和 `target_present`；场景玩家与攻击者的 `character_id` 保留，可在录制结束后用于筛选。每行的 `kind` 描述数据来源：

| `kind` | 内容 |
| --- | --- |
| `header` | 旁观实例、运行、场景代次、地图、旁观角色 ID、开始时间及原生攻击序号基线。`started_at_ms` 到 `ends_before_ms` 是请求的时间区间，包含起点、不含终点。 |
| `map` | 一次本地静态 IMG 资料读取，含地形、绳梯、门户和原始怪物/NPC 刷点；静态资料不是现场实体。 |
| `frame` | 原生序号 `seq`、Unix 毫秒 `observed_at_ms`、旁观者位置/朝向及本端已同步的全部玩家、怪物、NPC、掉落、投射物列表，不做视窗裁剪。`*_complete` 只描述本端池读取；`null` 表示未知。 |
| `remote_attack` | `data` 为旁观端收到的一条原生广播。记录所有已收到的角色，可按 `data.character_id` 筛选目标；与 `frame` 使用原生 `observed_at_ms` 对齐，两者不是同一拍的原子快照。 |
| `gap` | 帧超时、重复发布、攻击观察延后、攻击环已覆盖的序号范围，或最后一次查询未能确认的攻击尾段。帧 `seq` 正常跳号并不等于丢数据；以调度 `slot` 和 `gap` 为准。`elapsed_ms` 是 CLI 调度/收尾时间；对齐场景和攻击时使用原生 `observed_at_ms`。 |
| `end` | 停止原因、帧数、攻击数、缺口数，以及最后一次确认攻击窗口的 `attack_observed_at_ms`。到期完成不代表没有采样缺口。 |

攻击广播目前按北斗 1.12 验证的 `0xBA` 近战、`0xBB` 远程、`0xBC` 魔法布局解码。`parsed=true` 时提供技能 ID/等级（普攻为 `0`）、动画字段、投射物模板原值、可选蓄力原值、怪物 `object_id` 以及各段 `hits_raw`。常规攻击的伤害展示编码可用 `raw & 0x7fffffff` 取显示值，最高位为该路径的暴击显示标记；不要用于推断金币爆炸等特殊路径或计算实际扣血。`parsed=false` 保留可确认的包类型和角色 ID（若可读）、时间与序号，不猜技能、目标或伤害。攻击环只保留最近 128 条已识别类型的本端消息。

**覆盖边界**：服务器决定实体和攻击广播范围，有些地图配置下会按距离发送；不裁剪视窗不等于服务器全图覆盖。当前不包含未同步实体、其他攻击类型、键盘按键、目标玩家的背包/经验、击杀或掉落归属。攻击显示数字、怪物血量样本及对象消失是独立证据，不能互相代替。

## 当前角色的快捷操作

按 [pilot 操作与作业](#pilot-操作与作业)配置连接和路径。以下写操作均返回作业，保存 `job.id` 后用 `pilot job get JOB_ID` 查结果。无需填写自己的实例和角色 ID。补给、复活和队伍管理从新鲜桥快照确认当前角色，并核对本次启动绑定。普通任务列表按工作台查询。

```bash
workbenches/workbench dev/NAME inspect quests    # 查看原生任务记录
pilot client quests dev/NAME                    # 列出已接和静态条件符合的任务
pilot action submit dev/NAME --json '{"action":"supply"}'
pilot action submit dev/NAME --json '{"action":"revive"}'
```

`pilot client quests dev/NAME` 的 `quests.accepted` 和 `quests.available` 分别列出已接普通任务和静态条件符合的候选。`quests.incomplete=true` 表示记录不完整，此时不推断可接任务。Web 可按名称或编号筛选；聊天发送 `#任务` 查询。查询不改变角色目标；`quest` 托管开关只用于[废弃都市组队任务](../bot/README.md#废弃都市组队任务)。

## 游戏队伍

先查队伍，再按身份和意图选择一条写命令。将示例中的 12、3、456 分别换成当前 `party.sceneGeneration`、`party.partyGeneration` 和邀请对象的 `party.players[].id`。换图、队伍变化或重启后须重新查询。

```bash
pilot client party dev/NAME
pilot action submit dev/NAME --json '{"action":"party-invite","sceneGeneration":12,"partyGeneration":3,"targetId":456}'
pilot action submit dev/NAME --json '{"action":"party-leave","sceneGeneration":12,"partyGeneration":3}'
pilot action submit dev/NAME --json '{"action":"party-disband","sceneGeneration":12,"partyGeneration":3}'
```

- `party.role=none`（无队）或 `leader`（队长）可邀请。队伍满 6 人或 `party.playersComplete=false` 时不能邀请。`players` 只列客户端已同步、同图且能确认 ID 和姓名的其他玩家，排除本队成员。邀请作业成功只表示邀请已发出，是否入队请重新查询 `party.members`；成员的姓名或等级暂时不可见时为 `null`。
- `member`（普通成员）只能用 `party-leave` 退出。队长用 `party-disband` 解散整个队伍。两者都在收到对应的退队或解散通知且确认本角色已无队后才确认作业成功；仅看到本人已离队不能证明整队已解散。`unknown` 表示无法确认队伍，只能查看。
- 队伍操作直接使用原生桥，不依赖主控，狩猎期间也能使用。关闭 `party` 后仍可查列表、在游戏内手动操作；桥不再自动接受邀请，也不执行组队快捷指令。受邀方按自己的设置响应，重新开启不会补答旧邀请。请更新原生桥并重启客户端以使用此开关。操作结果不明时先重新查询，命令不会自动重发。

## 机器人补给

**同时开启 `pet`、`pet_buy` 和 `cash` 后，`live` 和 `dev` 的常驻主控都可能实际消费点券：无宠时首购整套，已有原宠时只买背包和保管箱都没有的缺件。** 原宠先穿背包现物，本轮最多进店一次，先取库存再逐件核价购买，回图后重查穿戴和药栏。首购由 Lua 选预设，主控放键并交接 `pet login-buy-set` 或 `pet buy-set`，同一次进店核价、逐件购买并取出。首购余额不足先退出，允许领奖时最多尝试一次新人福利并重新核对原单。独立 `pet offers` 不会下单。未知交付不自动重试。

`inspect skills --debug` 的 `pet_care` 可核对本角色出战实例、饱满度、当前药栏及装备；`cashshop read --debug` 的 `locker` 只有 `complete=true` 才可判断是否为空，`last_withdrawal` 记录本场最近一次已核实的物品、SN、实例和目的槽。

**主控补给**：Web「开始补给」和 `pilot` 的 `supply` 动作与游戏内 `#补给` 和低库存触发共用同一 Lua 补给模块。同版客户端和服务使用 [Bot 共享商店资料](../tools/BOT_SUPPLY.md#共用店铺索引) 选择目的地，每轮按真实库存、金币和现场报价补足全部适用物资，由唯一活动主控处理，不依赖固定练级图或安全图。`job.supplyStatus=completed` 表示已全部补足或无需购买，`partial` 表示仍有缺口；`supply_not_confirmed` 时先核对库存及收据，不重放。可从角色 `state.json` 的 `maintenance` 和 `agent/supply` 事件核对。普通商店的 `shop buy ITEM --count N --expect-npc TEMPLATE --expect-unit-price PRICE` 在交接后复核报价，两项预期必须同时给出，现场不符不下单。

`pilot move dev/NAME --map 101000000` 把目标地图交给 Agent 导航。该模式不支持 `avoidDamage=true`，有资格时可能用超级传送扣除游戏金币。目录可列出城镇首屏之外的落点和活动项目；主控不把城镇链接 25 起的屏外目标或无明确金币标价的活动当作可用传送。补给选店和返程共用导航。`handoff=agent` 表示主控已交出输入供单次操作使用，不表示任务完成。原生实际支持范围与交接方式见[常驻维护与跨图导航](BOT_EXECUTION_MODEL.md#常驻维护与跨图导航)。

**清包和定向购装**：`supply` 动作同时处理[可出售物品与获准购买的普通装备](../tools/BOT_SUPPLY.md#新版清包与购装)。Agent 主控在同一店内通过 `player.shop_trade` 连续清包和补货，不为每格重启；普通商店的 CLI 单笔命令仍可独立使用。直接调用会发生交易，不是预览。须已打开对应商店且没有脚本占用，示例中的槽位、指纹和现价须换成现场值。

```bash
workbenches/workbench dev/NAME shop sell 4000000 --slot 3 --count 5 --expect-npc 1011000 --max-proceeds 100000
workbenches/workbench dev/NAME shop sell 1302000 --slot 2 --count 1 --expect-npc 1011000 --max-proceeds 100000 \
  --subject-fingerprint "$OLD_FP" --dominator-slot -11 --dominator-fingerprint "$WORN_FP"
workbenches/workbench dev/NAME shop buy 1302007 --count 1 --expect-npc 1011000 --expect-unit-price "$PRICE" \
  --destination-slot -11 --current-fingerprint "$WORN_FP" --mesos-reserve 500000
```

卖出带 `--expect-npc` 时要求正槽整槽和收入上限，装备同时要求两件指纹及身上负槽。`shop read` 的装备商品带 `body_slots`，由原版按当前角色和商品判断兼容的穿戴位置。定向购买的三个附加参数须同时提供，要求商品唯一兼容目标负槽、现穿匹配、保留金额足够且有空槽；回执含唯一新增槽 `slot`、`object_ref` 和 `fingerprint`。直接 `shop buy` 不代替主控的换装与实穿确认。

## 主控、移动与狩猎

入图时主控自动常驻。需要显式恢复或复用时，用 `pilot action submit dev/NAME --json '{"action":"bot-start"}'`，或在 Web「机器人」页点「启动主控」。默认持续运行；限时启动可传数字 `seconds`（0.001～4294967.295 秒），例如 `pilot action submit dev/NAME --json '{"action":"bot-start","seconds":20}'`。按 `job.id` 查作业，再用 `pilot client status dev/NAME` 核对 `status.bot.ready`。需要支持 `bot-start` 的新版客户端镜像；仅更新 Web 不会替换运行中的客户端。

只有启用 `sp` 或 `advance` 时才要求四转目标 `bot.target_job`。维护交接由内部服务持租约续启，限时主控只续用剩余时间，不另发启动请求。加点或转职交接期间执行体可暂缺。底层主控启动回执中的 `agent_sessions` 按 `scheduler`、`movement`、`combat` 标识执行会话。遇到 `bot_orphan_sessions`，先核对仍在运行的执行体；`input_busy` 表示有其他占用。`bot_sessions_unconfirmed` 表示提交后未能确认全部执行体，先查 `script status`，不要重发启动。若已进入 `handoff=agent|advance|reward`，以交接后的当前会话为准。

`pilot client status dev/NAME` 核对当前主控。`status.bot.reason=unknown_script_running` 时，不向未知脚本投递指令或自动取消；先用 `script status` 核对归属，再按授权精确取消。主控异常退出且没有待接替的交接时，`pilot client idle dev/NAME` 的作业仅在本角色 `action_idle=true`、命令空闲或已结束、所有动作会话都已终止并释放控制且 `held_keys=[]` 时确认成功并标记 `job.noActiveManager=true`。旧状态文件不能证明当前待命，条件不全时按错误原因核对现场。

**能收件不代表能执行。** 向主控发令须核实本角色唯一的主控或它的正常交接。镜像包内加载 `lib.agent.manager` 的会话是主控，独立调度、移动和战斗会话不计为主控。投递不抢占输入或交易，过场暂停执行时仍可收件；交接中的指令由本轮接替者处理，普通重启不继承。仅本图有效的目标还要核对地图和场景代次。

等待期间仍可提交新目标。经 MCP 投递的命令行指令、Web 和游戏指令同权，只保留最新有效目标。客户端服务返回 `status=queued` 和 `request_id` 时只表示已投递，对应 `job.status=deferred`，不表示已停止、到达或完成补给。通过 `pilot` 提交时按 `job.id` 查询作业，按 `job.requestId` 核对后续回执、角色状态和实际结果，未确认时不要重复提交。

读现场用 `pilot client status dev/NAME`。另需向主控发指令时，例如跟随角色 Alice，用 `pilot action submit dev/NAME --json '{"action":"bot","kind":"follow","target":"Alice","ttl":10}'`。查询主控反馈、废都报名或时空裂缝报名分别用 `kind=status`、`kind=kpq` 或 `kind=lpq`，省略 `target`。这些指令的 `accepted` 只表示主控受理。狩猎和停止分别用独立的 `hunt`、`idle` 动作。

`pilot action submit dev/NAME --json '{"action":"hunt"}'` 在当前地图持续狩猎，先清附近，再按活怪和可达路线选择下一群。普通狩猎不主动拾取。Web「战斗 → 全图狩猎」与「狩猎」使用同一条命令。提交时自动核对实例、角色、地图和机器人会话。

- `pilot client status dev/NAME` 的 `status.targets.mobTypes` 按模板号列出本图刷点和现场活怪的类型。字段缺失时不能按空列表处理。`count` 只计本端当前观察到的存活实例，刷点不会增加数量。`templateId` 是种类，`status.targets.mobs[].objectId` 是某一只。`status.targets` 下的 `hunt.mobIds` 和 `combat.mobIds` 回显主攻偏好。
- 例如在明珠港郊外执行 `pilot action submit dev/NAME --json '{"action":"hunt","mobIds":"100101","mapId":104000100}'`，主攻蓝蜗牛。`mobIds` 是英文逗号分隔的字符串，如 `"100100,100101"`，填 1～32 个不重复的正整数模板号（最大 2147483647，无前导零）。必须同时传入选怪时的数字 `mapId`，只核对地图，不传送角色。换图后重新选择。不限类型时省略 `mobIds`。狩猎可单独传 `mapId`，交接时用它限定选中的地图，换图后不执行旧选择。
- 类型是主攻偏好，不是禁打名单。按它选择和追击怪群，眼前挡路的怪、群攻能带到的其它怪也可打。`no_matching_monsters` 表示暂未看到主攻目标；全图狩猎保留选择并等待刷新或探查相应刷点，新出现的同类自动参与。
- 不指定技能时，按已学技能自动选单体、群体各至多一项。`skillId` 指定单攻，`areaSkillId` 指定群攻。只填一项就只用该项；例如 `pilot action submit dev/NAME --json '{"action":"hunt","skillId":2001005,"areaSkillId":2111002}'` 可在魔法双击和末日烈焰之间切换。需要支持双栏的新版客户端，查看 `status.targets` 的 `huntLoadoutSupported`、`skills[].kind`、`autoSkillId` 和 `autoAreaSkillId`。`hunt.skillId` 和 `hunt.tactic` 表示当前选择，不表示实际命中。
- 优先接着清眼前的怪，再按怪数、路程与换层折返代价选场。转场默认只用单体沿途防御，交战走位时也可清障，`"avoidDamage":false` 关闭沿途防御。
- 自动识别本端资源确认的飞行怪，按可达攻击站位选区，不要求它们贴地。角色仍须接地，且在出手前核对受击框、朝向和弹道。地面怪跳起不当作飞行怪。该能力需要包含 `can_fly` 观察的新客户端桥。
- 指定的技能无效或尚未学习时，管理器会拒绝请求。狩猎中魔力或弹药不足且没有可替代攻击时，机器人暂停出手和追怪，等条件恢复后再继续。
- 用 `pilot job get JOB_ID` 查到 `job.status=accepted` 后，将 `job.huntRequestId` 与 `pilot client status dev/NAME` 的 `status.targets.hunt.requestId` 对照，再看 `phase`、`reason` 和 `attacks`。受理不代表已经出手或完成。等待回执超时时先核对状态，不要重复提交。
- 现场查询失败或 `status.targets` 缺失时先核对原生采样是否过期，不能用缓存判断任务是否还在运行。采样恢复后，`observing/slow_updates` 表示调度仍在处理本轮但当前动作不明；`paused/progress_stale` 表示正在等新进度，`paused/executor_recheck` 表示移动和战斗正在重新确认，`stopped/executor_missing` 表示执行确认超时、该次狩猎已结束。用 `workbenches/workbench dev/NAME bridge status` 的 [host_profile](LUA_TICK_API.md#性能观测) 对照原版步进与脚本负载。
- `tools/hunt-stats dev/NAME` 只读显示该工作台 Hunt 的[收益、时间分布、平台驻留与移动历史](HUNT_ANALYSIS.md)。无需启动协调器或 Web；按指标单独计算有效时间，不把角色总经验归因于击杀。
- 移动和狩猎会比较普通路线与[同图传送门](MAP_SHORTCUTS.md)，可连续上行，无须指定地图或门名。等待时 `no_monsters` 表示暂未观察到活怪，`no_reachable_field` 表示看到活怪但当前没有可达战场。
- 用 `pilot client idle dev/NAME` 明确停止当前目标。自动补给返图续猎或[复活并回到原图](BOT_EXECUTION_MODEL.md#角色状态管理)后，原狩猎作业与请求号不变，只有 `execution_id` 更新。挂起和恢复后均可按原作业定向取消。有效新指令会替换旧目标；收到 `target_changed` 时先核对当前目标，不自动改用无条件停止。
- `pilot client idle dev/NAME` 在投递前遇到过期的原生桥快照时，最多多等半秒读取新快照。仍须核实本次运行、角色与收件身份，不使用旧值，也不重发停令。持续过期时会报错，不能据此认为狩猎已停止。
- `pilot client idle dev/NAME` 不退出客户端，也不启动新主控。交接中可投递停止请求，等回执确认放键。若主控未运行、没有待接替的交接，并已确认当前角色待命和放键，作业成功并标记 `job.noActiveManager=true`（底层回执 `status=idle, manager_running=false`）。若没有执行会话但观察器未确认待命，客户端返回 `idle_not_confirmed`，`details.reason=no_active_session`。

如果只需前往指定地图或同图参照物，可单独使用快捷移动：

- `pilot move dev/NAME --map MAP_ID`：按地图编号前往目标地图，不支持 `avoidDamage=true`。
- 从 `status.targets.options[]` 取 `kind` 和字符串 `target`，连同 `"action":"move"` 提交：按当前地图的 `npc|platform|player|portal` 前往目标，平台取中心，传送门按名称或序号取站位。途中可借同图门到达目标，不主动触发作为终点的门。默认只赶路。
  - `player` 支持同图玩家姓名或已观察到的十进制角色编号，例如 `pilot action submit dev/NAME --json '{"action":"move","kind":"player","target":"123"}'`；移动到解析时的位置，不持续跟随。换场后没有当前场景的参照物快照时拒绝请求。
- `pilot action submit dev/NAME --json '{"action":"move","kind":"platform","target":"7","avoidDamage":true}'`：在有平台 7 的地图上，尝试沿途少受伤。只在当前行走段顺势攻击前方的同台地面怪、压住下一跳落点的怪或处于射程内的飞行怪，不折返追怪、不等清场。自动选技同快捷战斗；加 `"skillId":2001004` 则只尝试魔法弹。射程不符、没有可用攻击或需要跳跃、攀绳、过门时继续移动，之后再检查。这个偏好不保证无伤，也不自动喝药。开发服测试可在指定技能时另加 `proximityRange`，正常使用不需要。
  - 自动选技时，足够长、没有近处威胁的同台平路也可用一次已验证的位移，可能消耗 13 MP。默认赶路和指定攻击技能时不用。往返耗时只供比较，到达后不会自行折返。
- `pilot client status dev/NAME` 的 `status.targets.escort` 仅表示当前移动请求的沿途战斗状态。`pilot client idle dev/NAME` 会停止二者；没有怪不算到达，移动完成也不表示沿途怪物都已清除。

独立战斗必须传 `mode`、`halfWidth`（16～2000）和 `halfHeight`（16～1000），例如：

```bash
pilot action submit dev/NAME --json '{"action":"combat","mode":"area_continuous","halfWidth":200,"halfHeight":120}'
```

- 两种区域模式均支持上述主攻偏好，不得与指定实例 `objectIds`、`objects` 模式或开发代理 `proximityRange` 混用。`area_continuous` 在本轮选区中重新选同类，清空结束；`area_single` 只锁定一个匹配实例。需要清空后仍等下一批时使用 `hunt`。
- 上例以提交时的位置固定选怪范围（左右各 200、上下各 120 像素），持续选怪。`area_single` 锁定一个对象，`objects` 只选 `objectIds`（英文逗号分隔的字符串）指定的对象。选区不是攻击距离；机器人会自行接近、拉开、换层和转身，实际出手前再核对技能几何和所需的弹道。
- 省略 `skillId` 时，从当前职业已学、装备和射程已核验、MP 与弹药足够的单体技能中，按当前等级的攻击系数择优，同分优先低消耗。没有适合当前武器的单攻技能时，用已核验的武器普攻，不限职业。`"skillId":4001344` 单独指定即只用双飞斩，不会在缺蓝时改用普攻。`skillId` 与 `proximityRange` 同时传入才走开发服测试代理。
- 技能名和当前等级的耗蓝、攻击系数及弹药数来自当前客户端的只读 IMG。等级数据缺失时返回 `skill_resource_unavailable`，请核对资源目录和原生桥版本；仅名称缺失时用技能 ID 显示。无需生成技能表。
- 长时间没有走位或出手进展会停止并说明原因，可随时用 `pilot client idle dev/NAME` 中断。`pilot client status dev/NAME` 可看自动选择、不可用原因和正在执行的战斗阶段；`hp_insufficient` 表示生命值不足以施放耗血技能。请求攻击不等于命中，目标离开可见列表不等于击杀。

## 有限批次

`batch [--file PATH]` 接受非空JSON参数数组，先解析全部CLI参数，再顺序执行。批次绑定当前实例，嵌套 batch 按错误拒绝。进度写stderr，最终仍是单个JSON；批内watch收为最终状态。

某一步抛错时立即停止，错误详情含从0开始的 `index`、此前 `completed` 和原始 `cause`，已发生效果按实际保留。子命令正常返回预算停止或取消状态时批次继续；批次用于编排无需中途决策的有限步骤，持续控制写Lua。批次不接受 `script run/start/describe`（这些入口要先读取本地文件，CLI 在批次内返回 `usage`），`script status` 与 `script cancel` 可用。
