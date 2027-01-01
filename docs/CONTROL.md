# Lua 与原生控制

## 执行入口

用户脚本通过 `script run FILE --seconds N`、`script run DIR --seconds N` 或 `script start FILE --seconds N` 提交；文件或目录脚本包需要持续运行时显式 `--continuous`。这些方式复用同一装载、身份核对、错误、取消与放键链，可在现有实例中执行，无需重启客户端。客户端只有 tick 引擎：入口按会话频率档位到期调用顶层 `main(context)`，通过 `context.state` 保存跨调用状态，通过只读领域观察，并用 `context.game.player` 提交方向与动作意图。tick 入口可以提交目录脚本包：目录内固定 `main.lua` 为入口，其余文件按包内相对路径由入口用 Lua 原生 `require` 装载，装载器只把包目录交给会话，不复制模块文件。Python 只处理参数、文件读取、显式取消与结果投影，不做逐帧控制。

文件必须包含顶层 `main(context)` 函数，并按 tick 引擎执行，无需声明引擎。前导注释可配置[频率、预算和超限策略](LUA_TICK_API.md#入口配置与装载)。按指令计数时，描述和会话状态的 `tick.budget_ms` 为 `null`，由 `tick.budget_instructions` 给出每次额度。`script describe FILE|DIR` 输出有效 `@tick` 配置和动态参数用法。CLI 注入 `context.options`、初始 `context.scene` 身份锚点，并保留调用方已有的 `route` 等上下文；普通 `script run/start` 当前不自动查询或注入路线。原生 tick 引擎随后维护当前只读 `scene`，换图与场景代次变化不需要 Python 回填。没有顶层 `main(context)` 的文件会在发布前被拒绝；目录脚本包的 `main.lua` 与单文件策略使用同一套声明和参数规则。

```bash
workbenches/workbench dev/NAME script run control.lua --seconds 20
workbenches/workbench dev/NAME script run control-package --seconds 20
workbenches/workbench dev/NAME script start control.lua --continuous
workbenches/workbench dev/NAME script status
workbenches/workbench dev/NAME script cancel --session SCRIPT_ID
```

工作台角色目录挂到容器 `/work`。`script describe/run/start` 的文件或目录参数若为相对路径，从该角色的 `/work/scripts` 读取；也可显式传容器绝对路径（例如镜像内置示例）。

## tick 运行与动作槽

每次会话新建独立 Lua 状态，`context.state` 跨调用保留但不解释、不序列化、不落盘。所有 tick 会话共享客户端唯一 `context.game.player` 状态机，按接纳顺序调用、后写覆盖；不提供优先级治理，也不维护历史后继请求队列。入口返回后统一提交动作草稿，同一宿主帧仅末值投放；取消、总期限、原生输入保持/消费、释放每宿主更新继续推进，不等待下次 Lua 调用。

回城、复活、AP、SP、换装和[丢出物品](LUA_TICK_API.md#丢出物品)等一次性请求共用互斥的 `transaction` 槽，不抢占持续槽。派发前须确认相应的原生放键与准入；使用物品和回城卷共用 100ms 最小派发间隔。

X、Y、跳跃、攻击／技能、物品和拾取分别保持；同槽后写接管，撤下只影响调用会话仍拥有的槽。`player.skill(nil)` 只撤攻击／技能，`player.stop("owned")` 撤下本会话的方向和全部动作意图，`player.stop()` 清除所有会话的当前输入。持续槽经原生消费者处理，不按 Lua 频率重放历史意图。多个槽持有同一个物理键时，最后一个持有者撤下才发送 key-up。

会话完成、取消、期限、角色变化、离开游戏或错误只结束对应会话；清除该会话仍拥有的方向与动作输入，原生确认最新释放后发布会话终态，不清后来者的有效输入。换图暂停回调并清除旧输入，稳定后的新入口须根据当前只读静态场景重新决定。状态字段、支持边界和完整预算语义见 [tick API](LUA_TICK_API.md#tick-环境)。

## 脚本 API 入口

编写脚本查 [Lua API 导航](LUA_API.md) 和 [tick API](LUA_TICK_API.md)。该页维护上下文、只读领域、运动观察、动作槽、返回值、错误和标准库能力；本篇只说明执行与控制协议。公共接口变更时，运行时实现和 tick API 参考在同一改动中更新；策略不通过重复实现基础操作来补出未声明的接口。

## 控制权、期限与取消

`script run` 同步等待结果，`script start` 在原生受理后返回；两者的脚本会话均由客户端 Runtime 持有，CLI 等待不拥有脚本生命周期。同一客户端可追加多个 tick 会话，它们共享唯一角色状态机；任一活动 Lua 会话存在时普通 GUI 输入返回 `input_busy`。动作锁和桥命令锁只保护源码发布及原生受理，不包住整个 `script run` 的终态等待。

`script status` 保留 `script` 为最新接纳会话，并新增 `scripts` 数组列出全部会话；`script status --session SCRIPT_ID` 按 ID 选择会话，不改变最新会话。每项保留基本状态，并含 `mode="tick"` 和会话级 `control_released`；tick 另有调度与共享 `player` 状态。`stop` 与 `bridge stop` 停止全部会话并释放所属输入；只取消一个会话应使用 `script cancel --session`。

`script run` 的同步等待或 `script start` 的受理等待收到 Ctrl+C、SIGINT 或 SIGTERM 时，只结束 CLI 等待，已受理的原生脚本继续运行。等待超时、陈旧观察等 `ClientError` 只结束 CLI 等待，已发布的脚本继续运行。等待中断或失败后，先用 `script status` 观察当前会话及 `script.id`，核对受理和执行事实；结果未确认时先观察再决定后续。

调用方需要取消脚本时，明确执行 `script cancel --session SCRIPT_ID`，在当前原生身份内核对脚本 ID，并等待终态与实际放键。CLI 等待超时与 Lua 执行期限分别判断：原生期限到达、角色身份变化、离开游戏及脚本错误也会结束会话。只读状态、领域查询和事件监听可并行；普通 GUI 操作在活动 Lua 期间返回 `input_busy`，不自动接管。

宿主工作台 `open/close` 使用独立生命周期锁，宿主 `close` 可通过 Docker 结束活动 Lua 及整个所属实例；同实例正在启停时返回 `lifecycle_busy`。容器内 `close` 会提示使用宿主生命周期入口。Lua 期限控制整个脚本会话，容器没有进程自退期限；脚本结束、超时或取消时容器继续运行，真实断线和错误会退出并保留原因。

动作结果按层次解释：意图受理、输入派发、输入释放、原生动作收束、游戏效果分别确认。`input_action` 与当前已开始的 `action` 独立，`character.action_idle` 读取本端原生动作锁；GUI 的单次动作索引与攻击归因分开读取。跳跃输入释放不等于落地，输入清空也不强制打断动画。用药/拾取的输入结束只表示输入停止；消费、拾取和 buff 结果从背包、掉落和角色状态核对。释放后攻击动画、空中运动和受击惯性仍可能继续；采样失效或身份变化时控制只作用于所属实例，释放未确认时返回 `bridge_release_unconfirmed`。

## 观察与传输

CLI 通过原生观察 API 消费 `stage/scene/inventory/character/quests/hotkeys/dialog/ui/shop/notifications`。前五域由 GUI 使用，其余为原版 UI 观察扩展。原版在游戏线程读取 V17 对象，DLL 内部仍依赖版本布局；外部 Python 不读取游戏进程内存。

tick Lua 使用独立只读领域属性：有到期消费者的宿主帧刷新一次共享核心域，其他域按需读取，同一宿主帧内复用；领域不提供阻塞动作或任务控制。领域结果携带本端来源和支持状态，静态地形从 `context.scene` 读取。

只读 `observation-request.txt/observation.json` 与动作/Lua 的 `command.txt/state.json` 使用独立通道。响应核对请求 ID、原生 `instance_id/run_id`、序号和采样年龄；实例名只选择工具会话，进程身份以 `instance_id/run_id` 为准。请求派发不覆盖活动 Lua。

Lua 发布仍使用原有单行 `script` 操作和 UTF-8 源码文件。目录脚本包在同一装载阶段额外发布 `<SCRIPT_ID>.package` 文件记录容器内包根；原生把包根交给该会话做 `require` 搜索，模块文件仍按调用方给出的源路径直接读取，不复制进桥目录。精确取消的单行格式为：

```text
1 INSTANCE_ID SCENE_GENERATION REQUEST_ID cancel_script 0 SCRIPT_ID
```

`cancel_script` 只停止对应 `script.id` 并确认其输入释放，不全局放键；旧桥不提供 `scripts` 能力时直接返回 `bridge_tick_unsupported`，不回退到其他引擎。

`state.json` 保留 `script`（最新接纳会话）及稳定的旧字段，新增 `scripts` 数组，每项沿用 `id/status/reason/error/resumes/budget_yields/last_resume_us/max_resume_us` 并携带 `mode="tick"` 和会话级 `control_released`；tick 会话另有 `events={cursor,poll_calls,over_budget,received,published}`，只投影进程内事件总线游标与计数。tick 额外有 `tick={index,time,delta,scene_generation,overrun,overruns,budget_ms,overrun_policy,abort_commit}` 与客户端共享 `player` 操作快照；`tick_profile` 增加 `events={published,delivered,dropped,expired,dedupe_rejected}` 聚合；跨会话事件总线只在客户端进程内，不写入 `state.json`，契约见 [tick API](LUA_TICK_API.md#同一客户端进程内的事件总线)；目录脚本包会话另有 `module_root`（本端原生包根）和 `modules`（实际装载模块的 `name/file` 列表），单文件会话没有这两个字段。包会话的模块缺失、编译或运行错误带来源模块与行号，错误保留 Lua traceback。`player` 只区分当前输入槽和已开始的原生动作，不暴露 `input_settled/control_released`；Lua 直接返回 done，由 Runtime 确认停止所属持续输入（持键路径包含真实释放），槽空不表示停止已确认。原始 `command` 只反映最近命令，不代表所有会话；CLI 等待按 `scriptId` 定位自己的会话。

完成或取消的释放判断使用该会话的 `control_released`，不要求全局 `held_keys=[]`；全局仍可能包含其他会话的合法持键。`stop`/`bridge stop` 才要求全部会话停止及全局输入释放。

原生异步事件使用独立 `events.json`：共享 `EventTransport` 按本进程单调事件序号保留最近128条，首次发布空流，事件变化后原子替换文件；不混入每帧状态或 Lua 文本日志。事件保留实例与运行身份、捕获时间、场景代次、可知角色、来源、类型与数据；期限已知时填写 `expires_at_ms`。生产者是同类 GUI 原生通知气泡，业务种类和未知种类共用采集、按钮与生命周期。

`events read/watch` 只验证新鲜桥与事件身份，读者各自保存 `instance_id/run_id/seq` 游标，不占动作锁或观察请求通道，不消费其他读者的事件。保留区缺口、无效游标和身份变化明确报错。通知只提供曾发生的事实；操作前须重新读取当前气泡引用和真实按钮；主按钮与气泡关闭属于界面事实，入队或成交另行核对。

持续事件读者遇到 `stale_bridge_state` 时停留在原游标，等待相同实例恢复新鲜采样；不可用与恢复各输出一次流健康诊断，不向消费者投递失效样本。等待可以超时或取消，游戏侧保持原状态；身份及协议错误仍向外报告。单次读取按当前采样结果返回。

原版 checksum 保留真实校验结果；未执行的校验为 `null`，值是否可用由 `native_values_valid` 表达。对话和可见性读取本端当前能力。

## 原版桌面边界

`engines/desktop.py` 只承担登录、鼠标、滚轮、截图和短线性 GUI 操作。GUI 的 NPC 对话、商店打开与关闭、背包换装、复活、快捷键绑定和控件激活由原生桥与桌面消费者提供，原生鼠标和键盘脉冲归同一控制权，取消放开与所属拖拽收尾确认后才交接。普通商店 `buy/sell` 是独立的一次性原生请求：客户端游戏更新线程重验身份、窗口、商品、槽位和报价后调用原客户端发送函数，不发送桌面鼠键，也不进入 Lua 每帧动作槽；库存和金币后验仍由 CLI 核对。`interaction` 页面和控件引用为只读；激活、NPC 对话及商店打开或关闭使用 GUI 会话。

匹配的 `ijl15.dll` 只安装到独立 GUI 运行副本，并登记构建清单；完整客户端素材和 GUI 环境均由外部准备。
