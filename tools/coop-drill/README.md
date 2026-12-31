# 双角色分图与集合演练

[观察器](../../web/test/drill/observe.ts)只按两个角色经真实 `/bots` 网关上报的当前态登记任务、记录地图和判断站位。它不下发动作，不确认遥测入库；机关提交只在[离线测试](../../web/test/coop-drill.test.ts)的模拟执行器里发生。分图、解谜回放和真实副本通关分开验收。

## 离线回放

从仓库根运行 `node --test web/test/coop-drill.test.ts`（Node 24，已安装 Web 依赖）。使用合成双端、可控时钟和临时 SQLite，不访问工作台。检查分图后同名 `map` 事实分属两个视图、集合不复用就绪、换人及过期会撤销就绪。

虚拟机关只允许直接观察的 `red`、`blue` 经显式提升共享。红色冲突时不能领许可；冲突证据过期后，模拟器判 `[3,5]` 错误。重试 `m1/puzzle/2` 时，击退撤销第一次许可，重新到位再提交 `[3,7]`，丢回执后关闭并重开两份库。核对 `unknown`、禁止再次尝试、模拟关卡变化后复核为 `success`、重复回执无效。测试输出正确组合的操作号和调用次数，错误组合是另一次尝试。

## 实机：只用本次独立 dev

1. 使用本次独立检出及专用测试角色，先在启动两个 GUI 的终端设置以下变量；网段、前缀必须换成本次未占用的值。请先核对本地已有 `node:24-alpine`、Web 依赖、Docker、jq。按[工作台手册](../../workbenches/README.md)启动匹配提交的两个原版 V17 GUI，确认已入射手村（100000000）。不要使用默认网络、其他工作台或在用 Web。

   ```bash
   export BEIDOU_REPOSITORY_ROOT="$PWD"  # 本次独立检出的真实根目录，包含本次 private/
   export BEIDOU_COOP_PREFIX=drill-example BEIDOU_COOP_DEV_NET=10.253.230
   ```

   在宿主为本次检出单独启动[开发 Web](../../web/README.md#本地开发)，只监听回环地址，不加入演练网络或启动协调器。预先准备本次专用令牌文件，将 3100 换为未占用的端口。控制终端在同一检出根目录沿用以下环境变量和上面的工作树设置：

   ```bash
   export PATH="$PWD/.agents/skills/beidou-pilot-client/scripts:$PATH"
   export BEIDOU_WEB_TOKEN_FILE="$PWD/private/workbenches/web/token"
   export BEIDOU_WEB_MCP_URL=http://127.0.0.1:3100/api/mcp
   (cd web && corepack pnpm dev --hostname 127.0.0.1 --port 3100)
   ```

   用 `pilot client status dev/A` 和 B 核实角色、运行身份与 `status.bot.ready`，无须开猎。按[游戏队伍](../../docs/CLI.md#游戏队伍)组队，用 `pilot client party dev/A` 和 B 核对只有这两位成员。没有专用 Web MCP 时，观察器仍可接收上报，但不能用它指挥组队、移动或停止；缺少实机操作证据的步骤记待验。

2. 保持两端在线，使用同一组变量，换成实际工作台名。若同一专用网络上已有本次测试 Web，只停占用该网络的测试 Web 容器，保留宿主回环开发服务、网络和两端 GUI。[启动脚本](run.sh)核对独立 internal 网络上恰好是两份登记对应的容器，只读挂载代码与两端核验目录，屏蔽客户端凭据目录，不发布端口。日志保留在本次环境。

   ```bash
   umask 077
   mkdir -p tmp/observer
   bash tools/coop-drill/run.sh --isolated-dev dev/A dev/B | tee tmp/observer/drill.jsonl
   ```

   如已约定两个站位，命令末尾加四个整数 `AX AY BX BY`。两端各自 x、y 均允许偏差 24 px；两个框不可重叠。未指定时，两人 x 或 y 需相距超过 48 px，且各自连续两次新鲜观察的位置不变才冻结，查看 `stations_frozen.stations`。实测换图后首拍可能仍在下落，若位置变化或样本过期就重新取点。冻结后仍须分别获得新的站位报告才就绪。

3. 另开终端，从持有这两个测试实例的检出操作。每次写操作后用 `pilot job get JOB_ID` 查询返回的 `job.id`。分别对 A、B 用 `pilot client snapshot dev/NAME` 核对地图和位置，用 `pilot client party dev/NAME` 核对 `party.sceneGeneration` 和队伍，再对照演练 JSONL 中角色 A、B 的 `sequence`、`observedAt`、地图、分组、场景与任务版本。`session.hello` 只证明网关握手，移动受理或管理指令成功都不能代替现场观察。

   | 操作 | 应看到的回执 |
   | --- | --- |
   | 两人同队、名册互含、射手村完整互见 | 两份 `session.hello` 后出现 `formed`，任务 `m1/search/1` |
   | A 留在射手村；B 用已授权的 `pilot move dev/B --map 101000000` 或其他已核实可达地图 | `split` 后等 `split_confirmed`，同一任务下 A、B 两组，各自新观察到的地图分别记入本端视图。异图无需互见；记录 `playersComplete` 和 `seesPeer` 的实际值 |
   | `pilot move dev/B --map 100000000`，两端重新互见，参照下方平台示例分别就位 | `assembly`，两人同组、新场景、`open=false`；随后 `ready`、`open=true`。`validUntil` 是此条证据的绝对截止时间，不能据历史输出判当前仍就绪 |
   | B 保持原位；A 移到框外的另一平台，再对两端分别执行 `pilot client idle dev/NAME` | `A_left`、`open=false`，同任务、同场景。分别核对停止后的 `held_keys=[]` 和控制释放 |

   从 `pilot client status dev/NAME` 的 `status.targets.options` 选取平台，将 `pilot action submit dev/A --json '{"action":"move","kind":"platform","target":"7"}'` 中的工作台和平台号换为现场值，按平台中心安排站位，实际进出站位框以双端观察为准。跨图移动可能花费游戏金币，仅使用获准的开发角色。离位时在本次检出并行抽查：

   ```bash
   python3 tools/observer/observe_clients.py dev/A dev/B --seconds 20 --interval 0.03 \
     --output tmp/observer/positions.jsonl --summary tmp/observer/summary.json
   ```

4. 失联、观察过期或互见不足时暂停，双端再次满足条件才重新核实；换人、换主控或确认队伍代次变化出现 `identity_changed` 后本次终止。未看到完整回执就记待验，核对启动代次、网段、角色主控及名册，恢复后再从头演练。用 Ctrl+C 结束观察器；内存任务随进程销毁。演练不接管两端移动和停止。核实停止和放键后再关闭宿主开发 Web。

留证时记录版本、时间、各步回执、控制释放及缺口。转为离线夹具时按 A/B 固定替换来源、角色、队号和运行标识，时间移到合成时钟，保留相对间隔、地图、场景代次、互见与离位前后坐标；按测试中的 `sample` 构造输入。原始日志和凭据不入库。普通野图的双向互见只支持此处集合判断，不证明具体频道、副本实例或同号机关相同；此工具不做 NPC 交互、交易、交券或领奖。
