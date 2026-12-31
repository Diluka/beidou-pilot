# 工作台：连接常驻服，或在开发服准备测试角色

在仓库根执行 `workbenches/workbench`。宿主入口负责选服、镜像和容器；客户端观察与游戏动作仍由容器内 `beidou-pilot` 和 tick Lua 完成。无论从哪个 Git worktree 调用，账号和环境配置都取自主检出。

```text
workbenches/                         # 入库：入口、本说明、无私密模板
  workbench
  examples/
docker/dev-server/                   # 开发服装配；不包含游戏数据、服务端源码或私有配置
private/workbenches/                 # 整体忽略，不进镜像
  config/
    resources.json                   # 只读原版客户端和 Data 路径
    live.server.json                 # 常驻服的项目和游戏服务
    dev.server.json                  # 开发服的项目和游戏服务
    dev-server.env                   # 仅开发服的本机参数与密钥，0600
    chat/chat-shortcuts.conf          # 可选，全局游戏 # 指令附加别名
  live/warrior/                      # 已授权的常驻服账号角色，不是测试夹具
    account.json                     # 0600，凭据及角色绑定
    workbench.json                   # 可选，客户端选项；不能覆盖服务器
    README.md                        # 用途、接手须知
    PLAN.md                          # 养成计划
    HANDOFF.md                       # 有需要时才写
    scripts/                         # 此角色自己的 Lua 文件/目录包
    bot/config.conf                  # 此工作台的托管开关、目标职业和其他 Bot 选项
    runtime/                         # 运行时生成，不手工填写
      default/prefix/                # 此角色 default 实例持久复用的 Wine 前缀
      default/RUN_ID/                # 单次账号/服务器快照、桥状态和日志
    cache/                           # 可重建
  dev/movement-probe/                # 可重建的测试角色；同样使用 account.json 等文件
    README.md                        # 角色用途、配对工作台、常用操作
    STATE.md                         # 夹具来源、未决操作及交接备注
    scripts/
  dev/observer/                      # 双端验收时的第二个独立角色，例如 GUI 观察端
```

按职业、等级、技能或装备选角时，先[只读查询 Web 档案](../docs/CLI.md#只读查询工作台档案)，再用 `notes` 核对用途和交接。保留已有备注，无需手抄客户端可采集的字段。停机不代表空闲，接手前按[操作者指引](../docs/PLAY_GUIDE.md#先确认目标角色和操作者)核对认领和在线情况。

## 重建、删除与恢复

Web 工作台列表每行的「⋯」和维护操作使用同一个角色目录。先关闭客户端并确认没有启停或维护任务；在 Web 控制台选择「维护修复」或「工作台归档」，与 `workbench dev/NAME rebuild` 重启客户端是两件事。

- **重建**保留账号内容、角色绑定、脚本、运行历史和已有托管选择。修正账号文件权限，补齐脚本目录及已启用机器人的地图目录；将能确定含义的旧托管开关补为 `manage_*`，不覆盖已有新开关，也不启用原本未启用的机器人。保留有效的工作台启动选项，损坏的 `workbench.json` 恢复默认；将角色目录中已弃用的 `server.json`、`resources.json` 移入备份，不修改共享部署配置。账号内容损坏时先人工核对。
- **删除**把整个工作台移到 `private/workbenches/.trash/批次/分区/名称`，不会清空磁盘数据。如果仍有关联容器，先用该工作台的 `close` 清理，再重新确认。
- **恢复**：在主检出的 `private/workbenches/` 下按结果中的相对路径定位。确认无运行实例、作业或同名目录后，把归档的完整角色目录放回原分区原名称。要回退重建，在停机后从 `.backups/批次/分区/名称` 按原相对路径恢复所需配置，先保存当前版本，不覆盖新角色。备份和归档可能含凭据，不要提交或分享。

## 首次准备及选服

1. 在主检出的 `private/workbenches/` 下建立 `config/`、`live/` 和 `dev/`。从 [examples](examples/) 复制对应样例，去掉文件名的 `.example`；按本机实际安装填写 `resources.json` 的 `gui_client` 和 `game_data`。相对资源路径以该配置文件所在目录为基准。
2. 每个环境各自填写服务器 Compose 项目和游戏服务。目标文件只写 `project` 和 `service`；网络、容器 ID 和镜像由工作台从运行中的目标解析，不要求 `expected_image`，也不要为连接字段请求授权。开发服客户端加入默认 Compose 网络，用服务名访问；常驻服客户端通过 host-gateway 访问宿主发布端口。开发游戏服务与其数据库由[开发服 Compose](../docker/dev-server/compose.yaml)装配，使用独立容器数据，不发布宿主端口。分区配置缺失时停止，不跨区回退。
3. 一个角色一个实际目录，放在对应分区内。已有角色的 `account.json` 使用 `username` 和 `character_id`，可选 `password`（未设置时工作台在运行快照中使用默认值）；权限 `0600`。新号先不填 CID，走 [首次登录和建角](../.agents/skills/beidou-pilot-client/references/first-login.md)。`workbench.json` 可省略，默认 main；只配置开发版本、超时、桥工件或缓存，见 [CLI](../docs/CLI.md)。不要把密码、连接凭据、DB 文件或验收原始记录提交 Git。

已有角色也可直接在 [Web 创建工作台](../web/README.md#创建工作台与托管设置)，省去手建角色目录和账号文件。创建会初始化机器人邮箱，不启动客户端。**默认允许购宠、兑换指导书和用点券扩充消耗栏。** 首次 `open` 前，先按用途保存[托管设置](../bot/README.md#按角色设置托管)。只想在原图刷怪可选「仅狩猎」，无需填写四转目标。

工作台命令用于生命周期、首次登录、诊断和自备脚本。控制 Bot 请按 [pilot 操作与作业](../docs/CLI.md#pilot-操作与作业)连接 Web MCP，用 `pilot client status dev/NAME` 核对本次运行。结构化动作要求新版客户端服务，更新 Web 后仍需重建旧客户端。

```bash
workbenches/workbench list                  # 或 list live / list dev
workbenches/workbench dev/movement-probe notes
workbenches/workbench dev/movement-probe plan   # 核对目标，不启动客户端
workbenches/workbench dev/movement-probe open --ref main
workbenches/workbench dev/movement-probe snapshot
workbenches/workbench dev/movement-probe script describe observe.lua
workbenches/workbench dev/movement-probe script run observe.lua --seconds 10
workbenches/workbench dev/movement-probe build --ref COMMIT
workbenches/workbench dev/movement-probe rebuild --ref main
workbenches/workbench dev/movement-probe logs --tail 200
workbenches/workbench dev/movement-probe preview > /tmp/beidou-preview.png
workbenches/workbench dev/movement-probe close   # 只关闭所属客户端
workbenches/cleanup-runtime                       # 预览全部分区的已退出运行历史
workbenches/cleanup-runtime --apply dev           # 删除开发角色历史，保留活动实例
```

`cleanup-runtime` 默认只预览，也可限定 `live`、`dev` 或单个 `live/NAME`、`dev/NAME`；只有 `--apply` 才删除。脚本与启动器使用相同生命周期锁，活动客户端目录始终保留。旧布局最后一次运行中的 Wine 前缀会在正常关闭、下一次启动或清理时迁移到角色的 `runtime/default/prefix/`；清理入口随后删除已退出的 `RUN_ID` 目录。角色级稳定前缀或 `host.json` 登记的最后一次运行是保留副本；更早的前缀随历史目录删除。多份旧前缀无法由运行登记确定最新副本时，脚本中止而不删除。

角色目录挂载到 `/work`。`script describe/run/start` 的相对名都从该角色的 `/work/scripts/` 解析，目录包从自身 `main.lua` 加载；不存在就报错，不回退到其他角色或镜像同名示例。`scripts/bot/` 是保留目录，不能运行其中的脚本。镜像里的示例须显式指定容器绝对路径。`Web 控制台的托管设置` 只准备角色的持久 Bot 邮箱和状态目录；已有完整邮箱的角色无需重装。启用后，`open` 确认入图便自动启动镜像中的 Agent 主控 `/opt/beidou-pilot/bot/agent_main.lua`，每次运行最多自动提交一次；只放临时脚本不会启用自动启动。手动启动或复用用 `pilot action submit dev/NAME --json '{"action":"bot-start"}'`。自备脚本须指定路径，不能直接运行镜像 Bot 包。更新公共 Bot 要重建到新提交，已运行或被固定到旧 `ref` 的客户端不会自动换版本。角色的脚本、配置、计划、邮箱和存档原地保留。启动未确认时，`open` 报告原因并保留已入图的客户端，不重发、不回退到角色副本。`build/open --ref REF` 只覆盖本次准备或新建，不写回 `workbench.json`；运行中实例拒绝用 `open --ref` 偷换版本。`rebuild --ref REF` 默认使用 `main`，先按不可变提交准备镜像，准备成功后才正常关闭旧实例并新建；本地 ref 不会自动 fetch。`logs` 读取当前容器或最近一次归档日志，`preview` 从 `DISPLAY=:97` 输出一张缩放后的 PNG，不保存截图文件也不发送输入。Web 控制台专用的 `remote` 以固定参数进入所属容器并输出单次 RFB 标准流；它不接受额外参数，不启动网络监听，由认证网关持有每角色租约。

Docker 部署的浏览器入口见 [Web 工作台控制台](../web/README.md)。它调用本脚本和 Web 内部 Bot 服务，不会把 Docker socket、账号文件或角色路径直接交给浏览器。

## 全局游戏聊天指令别名

在主检出的 `private/workbenches/config/chat/chat-shortcuts.conf` 写入 UTF-8 配置；[示例](examples/chat-shortcuts.conf.example) 中的 `revive=救我` 会让 `#救我` 和默认的 `#复活` 执行同一动作。`live`、`dev` 共用这一份配置，不能在角色目录覆盖。新版客户端由工作台只读挂载该目录，下一条指令读取最新内容，不用重建或重启已使用新挂载的实例。未提供文件时使用默认词表。

每行 `动作ID=别名1,别名2`，别名不带 `#` 且不能含空白。Agent 主控支持 `where`、`status`、`help`、`quest`、`skills`、`supply`、`channel`、`follow`、`hunt`、`stop`、`revive`。`follow` 可省略名字跟随发令者，也可指定角色名。`quest` 只查列表。原生桥不读取别名。Lua 忽略历史配置中的 `summon=` 行；其余未知动作、别名冲突和格式错误会让主控忽略此文件并继续使用默认词表，原因记入客户端日志。别名只能指向已有动作，不能添加脚本、改变动作规则或放宽复活确认。

## 半常驻开发服

先按开发服样例准备 `config/dev-server.env`（`0600`），只使用开发专用凭据。开发服从发行镜像的初始数据和新的独立数据库开始，不复制常驻服数据库、账号或运行目录。开发服和角色工作台的生命周期独立：

```bash
workbenches/workbench server dev up
workbenches/workbench server dev status
workbenches/workbench server dev cli --help
workbenches/workbench server dev cli call GET /server/v1/version
workbenches/workbench server dev stop           # 不删除数据卷、账号或工作台
```

`server dev cli` 调用实际服务端管理 CLI，不是容器 shell 或 SQL。先核对该版本帮助与实际支持的命令，再准备场景；不要把“服务端设置成功”记成客户端已经发生该动作。账号创建的私密输入经标准输入送入 CLI，不要把密码拼到命令行或日志。开发角色说明可从 [STATE 模板](examples/dev-role-state.example.md) 开始；常驻服不接受本入口的管理命令。

**重置与清理**：普通 `stop` 持久保留数据。开发服和 `dev/` 角色可由执行会话按任务需要重建或清库，不必另行询问；先关所属开发客户端并保存当前任务仍需留存的证据。`config/`、`live/` 不在清理范围。开发库重建后重新核对账号和角色绑定，旧 CID 按失效处理。

## 从旧目录迁移

先清点角色目录、实际容器和认领状态。旧实例以工作目录绝对路径标识，运行中不能移动；先用旧入口正常关闭，并确认没有其他使用者。旧工作台按所属环境迁到 `live/NAME` 或 `dev/NAME`；账号、脚本、计划和运行历史随目录保留。将共享资源配置移到 `config/resources.json`，相对路径要随位置重新解析；目标定义只放对应的分区服务器配置。移除或离线保存旧 `workbench.json` 中当前入口不支持的设置，不要改写历史运行快照。最后用 `list` 和 `plan` 复核，确认后才 `open`。
