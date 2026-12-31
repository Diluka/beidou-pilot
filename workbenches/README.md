# 工作台：连接常驻服，或在开发服准备测试角色

在仓库根执行 `workbenches/workbench`。宿主入口负责选服、镜像和容器；客户端观察与游戏动作仍由容器内 `beidou-pilot` 和 tick Lua 完成。无论从哪个 Git worktree 调用，账号和环境配置都取自主检出。宿主需 Python 3.10+ 和 PyYAML 6（可在虚拟环境安装 `python3 -m pip install PyYAML==6.0.3`）。已有角色先看[迁移说明](#从旧目录迁移)。

```text
workbenches/                         # 入库：入口、本说明、无私密模板
  workbench
  migrate-config                     # 单次迁移，默认只读预览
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
    config.yml                       # 0600，账号、目标职业和托管授权
    README.md                        # 用途、接手须知
    PLAN.md                          # 养成计划
    HANDOFF.md                       # 有需要时才写
    scripts/                         # 此角色自己的 Lua 文件/目录包
    bot/                             # 主控通信、业务状态和交易凭证，非用户配置
    runtime/                         # 运行时生成，不手工填写
      default/prefix/                # 此角色 default 实例持久复用的 Wine 前缀
      default/RUN_ID/                # 单次账号/服务器快照、桥状态和日志
    cache/                           # 可重建
  dev/movement-probe/                # 可重建的测试角色；同样使用 config.yml
    README.md                        # 角色用途、配对工作台、常用操作
    STATE.md                         # 夹具来源、未决操作及交接备注
    scripts/
  dev/observer/                      # 双端验收时的第二个独立角色，例如 GUI 观察端
```

按职业、等级、技能或装备选角时，先[只读查询 Web 档案](../docs/CLI.md#只读查询工作台档案)，再用 `notes` 核对用途和交接。保留已有备注，无需手抄客户端可采集的字段。停机不代表空闲，接手前按[操作者指引](../docs/PLAY_GUIDE.md#先确认目标角色和操作者)核对认领和在线情况。

## 重建、删除与恢复

Web 工作台列表每行的「⋯」和维护操作使用同一个角色目录。先关闭客户端并确认没有启停或维护任务；在 Web 控制台选择「维护修复」或「工作台归档」，与 `workbench dev/NAME rebuild` 重启客户端是两件事。

- **重建**只修正配置权限、校验内容并补齐脚本、地图和邮箱目录。保留账号、角色绑定、托管选择和历史，不代替迁移，不猜测损坏的设置。
- **删除**把整个工作台移到 `private/workbenches/.trash/批次/分区/名称`，不会清空磁盘数据。如果仍有关联容器，先用该工作台的 `close` 清理，再重新确认。
- **恢复**：在主检出的 `private/workbenches/` 下按结果中的相对路径定位。确认无运行实例、作业或同名目录后，把归档的完整角色目录放回原分区原名称。备份和归档可能含凭据，不要提交或分享。

## 首次准备及选服

1. 在主检出的 `private/workbenches/` 下建立 `config/`、`live/` 和 `dev/`。从 [examples](examples/) 复制对应样例，去掉文件名的 `.example`；按本机实际安装填写 `resources.json` 的 `gui_client` 和 `game_data`。相对资源路径以该配置文件所在目录为基准。
2. 每个环境各自填写服务器 Compose 项目和游戏服务。目标文件只写 `project` 和 `service`；网络、容器 ID 和镜像由工作台从运行中的目标解析，不要求 `expected_image`，也不要为连接字段请求授权。开发服客户端加入默认 Compose 网络，用服务名访问；常驻服客户端通过 host-gateway 访问宿主发布端口。开发游戏服务与其数据库由[开发服 Compose](../docker/dev-server/compose.yaml)装配，使用独立容器数据，不发布宿主端口。分区配置缺失时停止，不跨区回退。
3. 在 [Web 创建工作台](../web/README.md#创建工作台与托管设置)绑定已有角色，或为角色创建实际目录，用 `install -m 600 workbenches/examples/config.example.yml private/workbenches/dev/NAME/config.yml` 初始化**新目录**，不要覆盖已有文件。模板放在角色目录而非共享 `config/`。填写真实账号和角色编号；新号先省略 CID，走[首次登录和建角](../.agents/skills/beidou-pilot-client/references/first-login.md)。

### 每个角色只编辑 config.yml

```yaml
account:
  username: "example"
  character_id: 12345
bot:
  target_job: 112
  management: [hunt, potions, buffs, sp, advance]
```

- `account.username`、可选的 `account.password` 用文本，纯数字等请加引号。密码省略时只在运行快照补默认值。按世界 0、第 1 频道登录；建角成功后核对本次账号并写入 `account.character_id`。切换账号或角色前先停机。不要提交或分享账号、运行快照、备份和原始日志。
- **主控入图常驻，不设总开关。** 新建默认空授权。省略 `bot`、省略 `management` 或写 `management: []` 均保持待命。只授权列表中的[托管模块](../bot/README.md#按角色设置托管)，开启 `sp` 或 `advance` 必须提供对应的四转目标。Web 保存仅替换 `bot`，会重排 YAML，不保留注释。
- 保存后由客户端服务更新 `bot/management.state`，它是无凭据的运行数据，不需要手工维护。以主控心跳确认生效，已提交的交易仍先核对。文件无效或与本次账号不符时撤销本轮授权，修复后重新核对。若客户端服务退出，客户端停止，避免按旧权限继续操作；检查运行目录 `client-service.log`，修复后重新启动。清包和购装规则由程序管理；保留[交易保护记录](../tools/BOT_SUPPLY.md)，不把预算、物品或商店写入配置。
- 启动使用本地 `main`、90 秒超时和本角色 `cache/`；单次选版使用 `--ref`，桥工件按提交获取或显式 `--skip-ci` 复用兼容缓存。详见 [CLI](../docs/CLI.md)。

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

角色目录挂载到 `/work`。`script describe/run/start` 的相对名都从该角色的 `/work/scripts/` 解析，目录包从自身 `main.lua` 加载；不存在就报错，不回退到其他角色或镜像同名示例。`scripts/bot/` 是保留目录，不能运行其中的脚本。镜像里的示例须显式指定容器绝对路径。

`open` 确认入图后自动准备邮箱并启动或复用镜像中的唯一主控。`pilot client idle dev/NAME` 停止目标并放键，不停主控。常驻主控失败或被取消后，监督进程核对原角色、会话、放键和交接状态，安全时恢复待命，不重放旧动作。启动结果不明时保留客户端，用 `script status` 核对，不重复提交。需要显式恢复或复用时通过 `pilot action submit dev/NAME --json '{"action":"bot-start"}'` 委派，不能直接运行镜像 Bot 包。`close` 退出客户端。

`rebuild --ref REF` 准备成功后才正常关闭旧实例并新建；本地 ref 不会自动 fetch。`logs` 读取当前容器或最近一次归档日志，`preview` 从 `DISPLAY=:97` 输出一张缩放后的 PNG，不保存截图文件也不发送输入。Web 控制台专用的 `remote` 以固定参数进入所属容器并输出单次 RFB 标准流；它不接受额外参数，不启动网络监听，由认证网关持有每角色租约。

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

升级前确认角色无人使用，关闭旧客户端，暂停旧版 Web 及其他写入方。**旧文件只由迁移工具读取**，不会在启动或查看时自动转换。新旧宿主、控制台和客户端需配套升级；旧镜像会把缺项当成开启，因此新版启动器不允许用它启动。

```bash
workbenches/migrate-config dev/NAME           # 只读预览实际授权和变化
workbenches/migrate-config --apply dev/NAME   # 确认预览并已停机后执行
workbenches/workbench list dev
workbenches/workbench dev/NAME plan
```

`dev` 可代替单角色预览或处理整个开发区。常驻服仅在另行授权后逐个指定 `live/NAME`。确认旧版缺项产生的实际授权，尤其是买卖和点券。旧邮箱不完整时转为空授权；原非默认频道改为第 1 频道。世界非零、缺少必要职业目标、交易约束无效或存在冲突时，先按提示核实再迁移。旧版固定的客户端版本不再生效，需要时用 `--ref`。

执行时锁定工作台并核对无关联容器，预检通过后先把 `account.json`、`workbench.json`、`bot/config.conf` 和 `bot/supply_host.json` 中存在的文件备份到主检出 `private/workbenches/.backups/migrate-批次/分区/名称/`，再写入新配置、保留必要交易保护并移出旧文件。不要移动脚本、运行历史或交易回执。升级 Web 镜像并核对工作台列表和托管设置后再启动新客户端。

若写入中断或需回退，保持停机，按备份根目录 `RESTORE.txt` 逐个还原旧文件和原先的邮箱状态，再使用旧版入口。新版会自动补齐邮箱，回退时如不恢复原状，旧版可能误启动并默认放行全部模块。
