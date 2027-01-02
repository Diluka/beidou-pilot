# 用 MockClient 测试 Bot Lua

要验证“角色遇到这个情况，主控会怎么做”，从这里开始。MockClient 用仓库里的 Lua 和 C++ TickRuntime 运行**当前检出的正式 Bot 包**。你提供角色能看到的事实和原生反馈，再检查 Bot 提交了什么、何时停手、是否重复操作。它不启动游戏，也不连接服务器。

要查哪些组件真实执行、怎样避免模拟错误、下一步准备做什么，见[设计与演进](MOCK_CLIENT_DESIGN.md)。游戏脚本本身的接口见 [Tick Lua API](LUA_TICK_API.md)，下面的测试方法只在测试进程里可用。

## 从一个场景开始

在仓库根目录执行。环境与 [CI](CI.md) 一致：Linux（Ubuntu 24.04）、Bash、Make、GCC/G++（C++20 和 GNU 链接器）、Python 3.14。首次检出先初始化固定子模块。不需要系统 Lua、游戏安装包、账号或 Docker。

```bash
git submodule update --init --recursive

# 主控启动、三个子会话运行、故障后重启、取消和重新接收聊天
bash bot/test/run.sh bot/test/client/start.lua

# 一次选择多个场景（路径相对仓库根）
bash bot/test/run.sh bot/test/client/move.lua bot/test/client/coupons.lua

# 全量：所有客户端场景 + 独立算法、配置、地形和文件协议测试
bash bot/test/run.sh
```

首次运行会编译测试宿主和解释器，后续增量构建。`MockClient: 文件名` 表示开始执行，**以命令退出码 0 为通过依据**。指定路径只运行所选场景，不会顺便运行独立单测。不要把场景文件提交给工作台执行。

## 写一个可运行的测试

把下面内容保存为 `bot/test/client/example.lua`，执行 `bash bot/test/run.sh bot/test/client/example.lua`。写新回归时换成有业务含义的文件名；不要为相同情形再保留一份示例。

```lua
local Client = dofile(BOT_ROOT .. "/test/mock_client.lua")
local c = Client.new()
c.scene.npcs = { { object_id = 7, template_id = 9020000, name = "拉克里斯", x = 95, y = 100 } }
c:allow("move")
c:start()
c:advance(500)

local id = c:command("move", { move_kind = "npc", target = "拉克里斯" })
assert(c:expect("move").keys[1] == "right")
assert(c:read("queue/done/" .. id) == "ok\n")
assert(not c:read("queue/move-results/" .. id), "刚受理，不应报告已到达")

c:command("stop")
assert(#c:expect("move", 2).keys == 0)
c:advance(500)
assert(c:session("lib.movement.executor").control_released)
assert(c:read("queue/move-results/" .. id) == "rejected=cancelled\n")
```

角色开局在 `(10,100)`，NPC 在同一平台右侧。测试没改角色位置，因此不能把“按右”当成“已到达”。[完整移动场景](../bot/test/client/move.lua)还会投递过期指令，验证它不打断移动，再给出到达坐标，检查正常结算。

新场景放在 [client/](../bot/test/client/) 直属目录，文件名以 `.lua` 结尾，自动纳入全量测试。公用准备逻辑放在目录外，参考[废都夹具](../bot/test/kpq_fixture.lua)。每个场景文件由独立进程运行，临时工作台在进程结束后清理。**一个进程同一时刻只有一个客户端**；再次 `Client.new()` 会重置实例和目录。要模拟同一角色重启主控，保留原来的 `c`，等旧会话结束并释放后再 `c:start(...)`。

## 准备现场与推进时间

默认值见 [Client.new](../bot/test/mock_client.lua)。默认角色是 28 级战士，位于废都地图号，脚下用的是[合成地形](../bot/test/fixtures/synthetic.lua)，**不是实际废都地图**。默认不授权任何托管模块。用 `c:manage("hunt", "metrics")` 指定本场景完整授权列表，`c:manage()` 清空。`c:allow(...)` 只声明允许出现的测试输入，不代替托管授权。

| 需要控制的事实 | 写法与含义 |
| --- | --- |
| 角色与背包 | `c.character.hp = 300`、`c.inventory.items = {...}`。列表用从 1 开始的连续数组；技能和容量按字符串键，例如 `c.character.skills["2001005"]`。显示坐标和 `c.character.physics` 的脚点、速度分开给。 |
| 同图对象 | `c.scene.monsters`、`players`、`drops`、`npcs`。预期空列表给 `{}`；读不到时将相应字段设为 `nil`，同时设置对应完整性标志。未知不等于空。 |
| 静态地形 | 在 `start` 或换图前准备 `c.terrain.navigation`、`portals` 和 `monster_spawns`。Runtime 按场景缓存地形；换图前自行准备新图数据，不能只改地图号就期待新几何。 |
| 动作条件 | `c.character.action_idle`、`on_ground`、`drop_gate_open` 互相独立；`c.attack_terrain` 是本拍统一射线结果，`true` 畅通、`false` 受阻、`nil` 未知。 |
| 窗口和消息 | 设置 `c.dialog`、`c.shop`、`c.ui`、`c.chat`。首次聊天轮询之后把消息数组写入 `c.inbox`；`c.sent` 仅提供已发观察。聊天请求入队不表示对方收到。 |
| 主控和维护 | `c:start()` 启动常规测试主控，`c:start(true)` 开启维护；`c:start({ agent_maintenance = true, agent_resume = ... })` 给出宿主交接结果。启动前写入 `agent-condition.tsv` 或 `agent-supply.tsv` 会把对应目录路径交给主控。 |
| 热力观察 | `c:observe()` 装载独立只读观察者；贡献记录使用 `c.combat_rewards`。见[击杀与热力](../bot/test/client/hunt_observations.lua)。 |
| 一帧或一段时间 | `c:tick()` 推进一帧，默认 20 ms。`c:tick(3000)` 表示跨过 3 秒只有一次宿主更新；`c:advance(3000)` 则按至多 20 ms 一帧连续推进。调度和 `os.time()` 一起前进。`mock_native.delay_read(path)` 让下一次匹配的文件读取实际停顿 300 ms，不向 Bot 注入 Lua 工作量。 |
| 换图 | `c:enter(map_id, x, y)` 增加场景代次并执行切图帧，下一稳定帧才恢复决策。同图重入也要换代次。 |

## 观察动作，不替脚本判成功

先写出操作的目标，再分别提供受理回执和结果观察。受理只表示指令已被接受。观察可以早到、迟到、缺失，也可以显示目标早已达成。操作按目标判定结果；未达后是否重试、间隔和次数由调用它的工作流决定。

例如穿装备：背包和装备栏都没有时报缺件；不兼容时给出原因；原本已穿和后来穿上都算成功。双击被受理后可先保留旧观察，再独立给出目标装备栏。成功只看正确角色或原宠的目标装备栏，不要求鼠标不动、点击次数固定、原背包格清空或其他格子不变。关窗也要覆盖没有需求、需求出现和需求撤回，不能由打开窗口直接推导出关窗指令。

- `c:allow("move", "skill")` 声明场景允许出现哪些输入。除动作撤销 `release` 外，未声明的输入使测试失败。**允许不代表必然发生**，正向测试还要用 `expect` 或断言检查结果。
- `c:command(kind, fields)` 向临时角色邮箱投递指令并返回 ID。`queue/done/ID` 是受理，`queue/rejected/ID` 是拒绝；移动、战斗的终态另看 `queue/move-results/ID`。这是邮箱消费测试，不包含外部 CLI 的参数校验。
- `c:expect(kind, index, timeout)` 从本次实例的记录起点数第 `index` 次，默认第 1 次、等待最多 2000 ms。等待**下一次**用 `c:expect(kind, c:count(kind) + 1)`。`c:wait(function() return ... end, timeout)` 适合等文件、放键、状态变化；会推进整个实例，不直接调用业务函数。
- `c.calls[kind]` 按顺序保留输入记录。`move.keys` 是方向集合，空集合表示撤下方向；`skill.skill_id` 是技能编号；`drop_item.ref/count` 是原槽引用和数量；`release.token` 对应撤下的动作。`c.held` 只含方向，不能替代会话的 `control_released`。
- `c:session(id)` 可查已退出会话，`c:session("lib.kpq.run")` 找装载指定模块的运行中会话。`c:cancel(id)` 取消指定会话，省略 ID 取消主控。`stop` 指令只停止目标，仍可继续托管。先推进到释放完成再断言。

### 事务回执的四种不同情况

| 情况 | 如何注入 | 应该检查 |
| --- | --- | --- |
| 原生入口拒绝 | 发起前设 `c.deny.revive = "revive_dialog_unavailable"`，撤销设置用 `nil` | 调用有 `denied`、无动作令牌；不能把它当成点击过。见[复活](../bot/test/client/care_revive.lua)。 |
| 已受理，还在等待 | 取得 `call = c:expect("drop_item")` 后先不提供反馈 | 保持本人持有，等待不等于丢失。若要模拟来源丢失，明确给 `c:feedback(call, { session_id = "" })`。 |
| 明确未派发 | `c:reject(call, "drop_gate_interrupted")` | 看是否允许重试，换槽后核对新引用。永久拒绝不得重试。 |
| 已派发，效果尚未可见 | `c:dispatch(call)`；报价等附加信息用 `c:feedback(call, { dispatched = true, shop_quote = 1 })` | 先保留原观察，确认没有重发或提前成功；再更新原槽、总量、余额等，核对收据、下一动作和终态。 |

具体例子：[退券](../bot/test/client/coupons.lua)比较同会话等待、回执丢失和迟到扣减；[同店交易](../bot/test/client/trade_shop.lua)让物品先到、钱包后变；[队友治疗](../bot/test/client/support.lua)区分生命恢复、未变和上限改变。**测试写进去的值不能再作为脚本成功的证据。**

## 失败时怎么查

1. 用最后打印的文件名单独重跑，查看 `role-N`（该文件第 N 次 `new`）、断言行和 Lua 堆栈。`c.now` 是相对毫秒。临时在断言前打印 `c:read("events.jsonl")`、`c:read("targets.json")` 或 `c:session(id).return_reason`，不要依赖测试退出后仍保留临时目录。
2. `意外输入`：先判断动作是否违反业务预期，不要直接扩大 `allow`。等待超时：查邮箱拒绝原因、场景代次、角色及权限、完整性、输入是否仍被占用。用例有进程超时，并非所有超时都是游戏 bug。
3. 预期业务失败时，等会话终止后用 `c:expect_failure(id, "drop_receipt_lost")` 核实准确原因，再检查放键和无重放。脚本异常、加载失败和超预算不能用这个方法豁免。超预算时检查机器负载和正式入口的耗时，保留失败记录，不放宽正式预算。
4. 修复后跑单场景和全量。对真实操作效果仍按 [CI 与实机验收](CI.md#版本与实例隔离验收)单独验收。把命令、场景条件和未验证范围写进 PR。
