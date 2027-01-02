# Tick Lua API（逐次决策引擎）

本页描述 **tick 引擎**（逐次决策）。脚本无需声明引擎，统一按 tick 执行；前导注释按需写 `@tick.*` 运行配置与 `@option` 参数。入口按档位到期执行，以 `context.state` 保存跨调用状态，通过只读领域观察和非阻塞 `player` 状态机提交意图。本引擎不提供阻塞动作、`game.sleep()`、任务控制或按键接口；导航入口见 [Lua API](LUA_API.md)。

本页描述唯一 GUI 后端的公开契约；能力缺口和未知事实按后端如实保留。脚本组织与传输见 [控制协议](CONTROL.md)，维护约定见 [共享脚本约定](../shared/scripts/AGENTS.md)。修改 tick 公共 API 时同步维护本页。

## 启动与基本约定

将下节示例保存到所选角色目录的 `scripts/control-tick.lua`（假设角色标识为 `dev/NAME`）。需要调整调度或预算时在前导注释声明 `@tick.*`，从宿主运行：

```bash
workbenches/workbench dev/NAME script describe control-tick.lua
workbenches/workbench dev/NAME script run control-tick.lua --ticks 10 --seconds 20
```

- 脚本接受 UTF-8 单文件或含 `main.lua` 的目录包，入口声明顶层 `main(context)`。相对路径从该角色的 `/work/scripts` 解析，显式绝对路径按容器内部位置解释。内置 Lua 随客户端镜像固定。源码上限为 1 MiB，不接受预编译字节码。目录包见[目录脚本包与模块装载](#目录脚本包与模块装载)。
- `script run` 同步等结果，`script start` 等原生受理。自定义执行默认30秒，`--seconds` 范围为 `0.001..4294967.295` 秒；显式 `--continuous` 表示无总期限。总期限与单次调用预算分开。
- CLI 中断、等待超时或观察失败只结束等待，已发布脚本继续运行。先用 `script status` 核对当前会话；取消用 `script cancel --session SCRIPT_ID` 并核对终态与放键，客户端关闭另用 `close`。
- 每次装载读取当前入口文件内容；`@option` 由 CLI 解析为策略参数，入口收到 `context.options`。
- 每个会话新建独立Lua状态，不跨会话恢复内存；所有tick会话共享客户端级player。未知字段为 `nil`，与已知 `false`、`0`、空表不同。时间及间隔使用秒，原生更新、释放确认和调度按实际发生时间判断。

## tick 环境

### 入口、配置与装载

```lua
-- @tick.gear 3            -- 1=10Hz，2=20Hz，3=30Hz（默认），4=本端原生更新
-- @tick.budget_ms 100
-- @tick.overrun abort     -- abort | skip
-- @tick.abort_commit true -- abort 时先提交本 tick 草稿
-- @option[type=int,default=10,min=1] ticks 观察次数
local function main(context)
    context.state.calls = (context.state.calls or 0) + 1
    local world = context.game.world
    if not world.ready then return end
    if context.state.calls >= context.options.ticks then return "done" end
end
```

运行元数据只读取首段可执行代码之前的前导单行注释，允许空行、普通注释与尾部 `--` 说明；Lua 长注释内部不解释元数据。脚本统一按 tick 引擎执行，无需声明引擎。未知或重复的 `@tick.*`、格式错误在发布前拒绝。`overrun` 为 `abort/skip`，`abort_commit` 为小写 `true/false`。未配置时为 **第3档（30Hz）/ 100ms / abort / true**，单次预算与调用周期独立。

初始化和每次 `main` 各有一份完整预算。以下两种声明只能选一种：

- `-- @tick.budget_ms 100`（默认）：按墙钟毫秒计，包含线程暂停、文件读取和原生调用。接受正有限十进制数，可带小数，不接受符号、科学计数、NaN 或无穷。
- `-- @tick.budget_instructions 100000`：按入口 Lua 线程的虚拟机指令计，取值 1～2147483647，无前导零。线程被暂停或等待原生调用时不扣指令。`script describe` 和会话状态中 `tick.budget_instructions` 为有效额度，`tick.budget_ms` 为 `null`。CLI 显式 `--budget-ms N` 改为使用墙钟额度。

策略文件仍采用唯一顶层 `main(context)` 和既有 `@option` 参数规则。CLI 注入 `options` 和初始 `scene` 身份锚点；原生 tick 引擎随后维护当前只读 `scene`，调用方已有的 `route` 等额外上下文按原规则保留。编译结果返回 `{main=main, context=__beidou_context}`，不在装载阶段执行 `main`；初始 `scene` 身份由原生 tick 引擎核对。入口、上下文、场景身份和回调结果的 `done` 都要直接写在表中；运行时在受保护调用之外不执行 `__index` 来推算这些字段。

### 游戏聊天

只有普通动作脚本的 `main(context)` 可调用只读的 `context.chat`，观察者和插件没有这个入口。它是消息收发接口，不是历史记录或 `game.chat` 观察快照。最小收件示例（在没有其他收件脚本的角色上运行）：

```lua
function main(context)
    local messages, reason = context.chat.poll()
    if not messages then return "failed", reason end
    for _, message in ipairs(messages) do
        if message.text == "#ping" then
            local ok, err = context.chat.whisper(message.sender, "pong")
            if not ok then return "failed", err end
            return "done"
        end
    end
end
```

- `poll([previous_session])` 首次成功即接管私聊和队聊；同客户端只允许一个接收会话，已被占用返回 `nil, "chat_busy"`。按到达顺序取走全部未读消息，没有时返回空数组。每条含 `id`、`created_ms`（本端接收时的 Unix 毫秒）、`channel`（`whisper` / `party`）、`sender`、`text`（UTF-8）、`bytes`（正文原始 CP936 字节数）。GUI 暂存最近 64 条，溢出丢最早一条并记录。原生桥不解析指令、不自动回复。
- **接力收件**：拥有接收权的包脚本正常返回 `{done=true, chat_handoff=true}` 时，原生继续接收新消息。接替脚本首次调用 `context.chat.poll(context.handoff_from)`，只有同一实例、角色、包和明确交接的前驱会话匹配，才能取走未读来信一次。可跨地图，不继承前驱的发送回执。主控由宿主在验证交接后提供 `handoff_from`。普通 `poll()` 或 `poll(nil)` 从当前开始接收，不读历史；普通退出、取消、出错不保留未读。此前已入队的发送和服务回信不受接收权释放影响。
- GUI 的队聊消息还附收包时的 `party_generation`（本端队伍代次，未知时缺省）。基于原队伍回复前须与当前队伍核对。`party()` 入队后若队伍代次变化，原生队列在实际发送前丢弃旧消息，不向新名册广播。
- `sent()` 仅供已通过 `poll()` 取得接收权的会话调用，否则返回 `nil, "chat_busy"`，不会接管收件。按发送顺序取走接收期间原生队列已交给客户端发送例程的私聊和队聊，空时返回空数组。包括其他脚本发言和异步服务回信，分段逐条记录；不含仅入队、失效、发送失败、找人或换频道的请求，也不代表服务端确认送达。每条含与收件共用编号序列的 `id`、`created_ms`（本端发送时的 Unix 毫秒）、`channel`、`text`（UTF-8），私聊另含 `target`（对端名，UTF-8），队聊另含 `party_generation`（发送时的队伍代次）。独立暂存最近 64 条，溢出丢最早一条，释放接收权时清空。
- `party(text [, meta])` 和 `whisper(target, text [, meta])` 可在末尾附加本端元信息表，例如 `context.chat.party("收到", {source = "director", reply_to = "chat_123"})`。`source`（来源，1～32 字节）和 `reply_to`（所回复的消息编号，1～128 字节）均可省略；提供时必须是仅由 ASCII 字母、数字、`_`、`.`、`-` 组成的字符串。未知字段或格式不符返回 `false, "invalid_options"`，不入队。`sent()` 每条记录的 `source` 默认为 `"script"`（包括未标记的异步服务回信），仅在指定时含 `reply_to`。这两个字段随消息原样保留在本端，不写入正文或网络包，也不能作为授权依据。
- `info()` 返回当前可读的 `map_name`、显示频道 `channel`、升下一级所需经验 `exp_required`；未知字段缺省。读操作失败返回 `nil, reason`。
- `whisper("玩家名", "你好")`、`party("准备好了")`、`change_channel(2)` 不要求接收权。频道是 1～20 的整数。发送目标和正文分别最多 64 和 512 个 UTF-8 字节，不能为空或含 NUL、CR、LF；还须可无损转为 CP936，正文转码后最多 120 字节。成功 `true` **只表示已入原生队列**，不保证送达或切换成功。失败返回 `false, reason`，如 `invalid_target`、`invalid_text`、`chat_encoding`、`chat_too_long`、`invalid_channel`、`chat_queue_full`。不支持的适配器返回 `unsupported`。收发即时生效，不随玩家动作草稿撤销，也不占用动作槽。

### 同一角色的会话间共享事实

`context.state` 始终是本会话私有表。动作与受管观察会话可通过 `context.shared` 交换少量事实，不共享 Lua 对象、不授予任何动作权限。两个函数仅在同一运行实例中、可核验为会话绑定角色的 `main(context)` 调用期间可用。

```lua
-- 发布会话：同一角色的补给观察，2 秒有效。
local ok, reason = context.shared.publish("test.supply", { low = true, count = 8 }, 2000, "role")
assert(ok, reason)
-- 另一个会话按自己的 tick 档位读取。
local fact = context.shared.read("test.supply")
if fact then assert(fact.value.low and fact.value.count == 8 and fact.session_id) end
```

- `publish(topic, value, ttl_ms, scope)` 成功返回 `true`，拒绝返回 `false, reason`。主题名使用 1–64 字节 ASCII 字母、数字、`.`、`_` 或 `-`；有效期用正整数毫秒（`uint32`），按单调时钟从提交请求时算起。`scope` 必须是 `role` 或 `scene`。
- 值限布尔、有限数字、UTF-8 字符串，或只含上述标量的浅层字符串键对象；Lua 整数不会转换成浮点数。每值 JSON 编码不超过 1024 字节，每客户端至多 32 条记录。不抢占其他会话的同名有效事实，也不以新事实挤出已有记录。发布会话可续订自己的主题。
- 只有成功且未丢弃的回调变更才可见；会话结束、取消或失败时由运行时撤掉其事实。`scene` 事实不跨场景，`role` 事实只在角色身份连续可确认时保留。离开所绑定的角色或身份不可确认时不交换旧数据。
- `read(topic)` 返回独立快照 `{value=..., session_id=..., scope=...}` 或 `nil`。修改快照不影响别人；在新事实尚未提交、过期、场景或角色不匹配时不能读到该事实。共享事实不落盘，也不作为动作执行或结果确认。

### 同一客户端进程内的事件总线

`context.events` 是同一客户端进程内、跨 tick 会话共享的事件总线，只用于模块协作，不落盘、不跨进程、不授予动作权限。两个函数都只能在该会话的 `main(context)` 调用期间使用。

```lua
-- 发布会话：草稿只在本次 main 被接受时提交。
local seq, reason = context.events.publish("bot.supply.low", { item = 2000002, count = 0 },
    { level = "urgent", ttl_ms = 2000, dedupe = "supply-low-2000002" })
assert(seq, reason)
-- 其他会话按自己的节奏轮询，每次最多 32 条。
local batch, poll_reason = context.events.poll()
if batch then
    for _, event in ipairs(batch.events) do
        assert(event.seq and event.topic and event.source and event.published_ms ~= nil)
    end
    if #batch.events > 0 then assert(batch.next == batch.events[#batch.events].seq) end
end
```

- `publish(topic, value, options)` 成功返回事件序号（整数），失败返回 `nil, reason`。主题名为 1–128 字节 ASCII 字母、数字、`.`、`_`、`-`、`:`；`value` 取值域与共享事实相同（布尔、有限数字、UTF-8 字符串，或只含上述标量的浅层字符串键对象），编码不超过 1024 字节。`options` 可省略，只接受 `level`（`normal`/`urgent`，默认 `normal`）、`ttl_ms`（整数 100–60000，默认 2000）和 `dedupe`（字符串不超过 128 字节）；未知选项或类型错误返回 `nil, reason`。错误原因包括 `invalid_topic/invalid_level/invalid_ttl/invalid_dedupe/invalid_value/event_value_too_large/dedupe_repeat/event_bus_full/outside_main/invalid_options`。
- 发布先进入本会话草稿；只有本次 `main` 被接受（不是错误、超限丢弃或 `failed`/`done` 等终态）才提交。未提交的草稿事件不会投递，事件序号可能留下空号。`dedupe` 在同一主题和键的有效期内重复发布返回 `nil, "dedupe_repeat"`，不再新增事件。
- `poll()` 成功返回 `{events = {...}, next = seq}`，失败返回 `nil, reason`。每次最多 32 条、按 `seq` 升序，并跳过已过期事件推进游标；每个会话有独立游标，会话从接纳时刻开始，不接收历史事件。每会话每次 `main` 最多 poll 8 次，超出返回 `nil, "poll_budget_exceeded"`。事件项为 `{seq, topic, level, value, source, published_ms}`；`source` 是发布会话 ID，`published_ms` 是客户端运行时钟的毫秒数，只用于排序和调试，不对应游戏时间或墙钟。
- 事件 TTL 在宿主 tick 开头统一清理，总线容量 256 条，满时返回 `event_bus_full`；过期、丢弃与去重计数见 `tick.profile.events`。事件不进入 `state.json`、不写文件，不作为动作受理或游戏效果确认。
- 游标是会话级的：同一会话内应由一个入口调用 `poll()` 后按主题分发给内部模块，不要让多个消费者各自 `poll()`，否则先调用者会推进游标，其他消费者收不到后续事件。跨插件协作应各自使用独立会话（见框架设计）。
- `script status` 的每个会话额外提供 `events={cursor, poll_calls, over_budget, received, published}`；运行时 `tick.profile` 增加 `events={published, delivered, dropped, expired, dedupe_rejected}`。

### 插件会话启动与停止（context.plugins）

`context.plugins` 从主控会话延迟创建或停止独立 tick 会话，供插件协作使用。两个函数都只能在该会话的 `main(context)` 调用期间使用；当前不做权限隔离，约定由主控会话使用，插件会话不递归启动/停止其他插件（后续阶段收紧）。

```lua
-- 主控：排队一个插件会话；在本次宿主 tick 末尾统一创建，下一 tick 开始运行。
local id, reason = context.plugins.start("plugin:hunt:1", source, "Z:\\opt\\beidou-pilot\\bot")
assert(id, reason)
local stopped, stop_reason = context.plugins.stop("plugin:hunt:1", "plugin_stop")
```

- `start(id, source, package_root)`：成功返回排队中的 `id`（字符串），失败返回 `nil, reason`。`id` 为 1–128 字节 ASCII 字母、数字、`.`、`_`、`-`、`:` 且全局唯一（含现有会话和本次排队）；`source` 非空 UTF-8、最多 1 MiB；`package_root` 可选字符串、最多 512 字节，省略或空表示单文件。`package_root` 与 `StartPackage` 同语义，是原生端可解析的包根（GUI 端为映射后的 `Z:\...` 路径），不是容器路径；CLI 注入的 `plugin_package_root` 已按此生成。创建延迟到宿主 `Tick()` 末尾，不在会话迭代中建立；每 tick 最多排队 16 个，超出返回 `nil, "plugin_start_queue_full"`。
- 创建失败（编译错误等）不抛 Lua 错误，而是保留 `status="rejected"` 的会话，可经 `context.tick.session_status(id)` 读取 reason/error；重复 id 返回 `nil, "script_session_exists"` 且不创建。新会话的事件游标从接纳时刻开始，不接收历史事件。
- `stop(id, reason)`：成功排队取消并返回 `true`；`reason` 可选字符串（最多 256 字节），默认 `"plugin_stop"`。目标不存在返回 `nil, "session_not_found"`，停止自身返回 `nil, "cannot_stop_self"`，目标为 observer 返回 `nil, "observer_not_stoppable"`，目标不在运行中返回 `nil, "session_not_running"`；其他参数错误返回 `invalid_id`/`invalid_reason`。取消在宿主 tick 末尾统一生效，终态与所属输入释放按会话状态核对。
- 错误原因：`outside_main`、`invalid_id`、`invalid_source`、`source_too_large`、`invalid_package_root`、`package_root_too_large`、`script_session_exists`、`plugin_start_queue_full`（stop 另有上述目标错误）。
- `context.tick.session_status(id)` 除 32 位十六进制公开脚本 ID 外，也接受含 `:` 的插件命名 ID（如 `plugin:hunt:1`），用于查询已创建、被拒绝或已停止的插件会话；observer 会话仍不能通过该接口查询。

### 目录脚本包与模块装载

tick 入口也可以是一个目录脚本包：`script run/start/describe DIR`，目录内固定以 `main.lua` 为入口，其他 `.lua` 文件按包内相对路径作为模块，由入口用 Lua 原生 `require` 装载。装载器只把包目录交给本会话做模块搜索，不复制或改写模块文件；包内脚本与镜像内置脚本、其他工作台脚本各自独立。

```bash
workbenches/workbench dev/NAME script run travel-policy --seconds 20
```

```lua
-- /work/scripts/travel-policy/main.lua
local terrain = require("lib.terrain")
local guard = require("layers.self_preserve")
local function main(context)
    -- 责任链和模块职责由脚本组织，引擎只负责装载
end
```

- 模块名是包内相对路径去掉 `.lua`、目录用 `.` 分隔：`lib/terrain.lua` → `require("lib.terrain")`；也接受 `lib/terrain/init.lua`。`require` 保持 Lua 原生语义，`package.loaded` 缓存使同一模块只执行一次并返回模块值。
- 模块文件直接按提交的包目录读取，不复制进会话目录：GUI 端由原生桥映射为 Wine 的 `Z:\work\...`。脚本只写包内相对名称、不写绝对路径，错误位置里的路径按本端原生形式显示。
- 会话状态 `scripts[]` 中，包会话额外提供 `module_root`（本端原生包根）和 `modules`（按 `require` 顺序记录的实际装载模块，每项含 `name` 与解析到的源文件 `file`）。单文件 `script run FILE` 不产生这两个字段，装载方式和行为保持不变。
- 模块缺失、模块编译错误、模块装载或调用时的运行错误都带来源模块与行号：包入口 chunk 名固定为 `main.lua`，模块 chunk 名是实际解析到的源文件，错误文本保留 Lua `stack traceback`，可看到 `require` 调用行与模块内部位置。单文件的错误文本保持原样。
- 目录脚本包与单文件入口使用同一 tick 引擎和运行配置规则；模块由入口自己按包内路径装载。
- 包内目录结构、模块依赖清单和组装方式由写策略时决定，引擎不解析依赖声明；模块在入口第一次 `require` 时装载，加载失败按脚本错误结束会话。

宿主每次更新都推进原生生命周期；`main` 按每会话工作频率档位到期调用，首次稳定帧立即调用，返回后统一提交差异供后续帧消费。GUI 使用 `ClientApplication::Update` 主循环渲染帧，不假设渲染与角色物理更新 1:1。

| 档位 | 工作频率 | 用途 |
| --- | --- | --- |
| 1 | 10Hz | 较慢的观察和简单判断，最多约100ms的调度等待 |
| 2 | 20Hz | 中等响应，最多约50ms的调度等待 |
| 3（默认） | 30Hz | 常规即时决策，最多约33ms的调度等待 |
| 4 | 每个本端宿主更新，不节流 | 需要最高采样频率时使用；GUI 宿主更新约60Hz，而本地角色普通运动约33Hz，不是固定保证 |

表中固定频率是目标，实际调用还受宿主更新、工作负载及脚本执行时间影响，不保证严格最大延迟。四档依据本端实际节奏和成本设计：GUI角色物理更新约33Hz，渲染约60Hz会复用样本；本地角色普通运动每30ms提交一次。30Hz默认减少重复决策，同时保留普通跳跃动作窗口的多个观察机会。逐档数据与测量限制见[工作频率实测依据](TICK_FREQUENCY.md)。档位不改变游戏物理速度、原生输入重复节奏或动作动画生命周期。`@tick.gear` 只接受单字符整数 `1/2/3/4`，不接受前导零、符号、小数、指数、任意Hz或裸tick倍率。

每会话使用绝对周期相位；慢帧或长回调错过周期时跳过已过区间，不补跑旧判断。取消、总期限、原生输入保持/消费和释放每宿主更新继续推进，不等待下次Lua调用；降频期间方向和动作意图都不必重复提交。瞬态事实仍需在到期回调重新观察，不承诺所有档都在下一宿主帧停止。返回 `nil` 继续；`"done"` 或 `{done=true}` 停止入口，清除该会话仍拥有的持续输入，原生确认释放后发布完成，不等待或强制中断已经发生的动画。最后一次草稿可能在客户端消费前就被结束清理撤下，不保证“设置动作并立即done”至少执行一次。Lua错误以 `cancelled/script_error` 结束并执行同样清理；每次会话重启新建上下文。

| 上下文 | 语义 |
| --- | --- |
| `context.tick` | 只读；`script_id` 为当前 Runtime 会话 ID；`index` 为实际调用序号而非宿主帧号，`time/delta` 为各次真实调用的单调时间及间隔（秒），`gear` 为本会话有效档位，`scene_generation` 为当前场景代次，`overrun` 表示上次调用超限；`profile_mark(name)` 切换当前 session 性能阶段，仅接受下文固定名称 |
| `context.state` | 脚本自有可写表，跨 tick 保留，不解释、不序列化、不落盘 |
| `context.previous_observation` | 受管观察者重启时，同 Runtime 中同 ID、明确绑定相同实例和角色的上一会话最后一次被接受回调返回值的只读副本；不存在则为 `nil`。结束、失败、超限或日志写入失败的回调不更新。加载失败后重试仍保留原值；不继承 Lua 状态或动作 |
| `context.options` | 策略参数及有效默认值；脚本未声明参数时为空表 |
| `context.events` | 只读；客户端进程内跨会话事件总线，`publish/poll` 契约见下文 |
| `context.chat` | 普通动作会话的只读[游戏聊天接口](#游戏聊天)；收件为单会话独占 |
| `context.plugins` | 只读；主控会话创建/停止独立 tick 插件会话，`start/stop` 契约见下文 |
| `context.scene` | 原生维护的当前只读静态场景；身份和 `terrain` 随地图及场景代次更新，与动态实体领域 `context.game.scene` 分开 |
| `context.route` | 调用方在启动会话前注入的预计算腿序列，可由原生只读路线查询提供；无路线不伪造 |
| `context.game` | 只读领域入口及客户端级 `player` 状态机 |

原生引擎用 Lua 计数钩子中断超限调用。指令额度限制 Lua 循环，不限制原生 C 函数的执行时间。只有入口线程每次调用重置计数；自建协程独立计数，跨拍挂起时会保留自身的剩余额度。两种预算都不能抢占阻塞中的 C 函数。本环境只用于受信本地脚本。

回调超限时，`abort` 默认先提交有效草稿，然后停止入口并清除该会话仍拥有的输入，释放确认后以 `cancelled/tick_overrun` 结束；不保证终止帧的意图已被客户端消费。`abort_commit=false` 丢弃当次草稿，已经发生的动作不会被回滚。`skip` 中断当次入口、保留草稿参与本帧提交且保留会话，下次 `context.tick.overrun=true`；脚本自行分片或降低负载。`state` 修改不事务回滚。

### 定向会话观察

`context.tick.control_release_pending` 表示本帧仍有原生输入正在释放，或有会话在等待释放后结束；为 `false` 不代表其他活动会话没有输入，也不确认事务结果。

`context.tick.session_status(id)` 只接受一个 32 位十六进制公开会话 ID，参数无效时抛出 Lua 错误。当前角色及实例身份确知且与目标会话绑定一致时，返回独立复制的 `{status, control_released, reason, return_reason, accepted_return_reason}`（`reason` 为运行时终止原因，`return_reason` 为脚本返回原因，`accepted_return_reason` 只记录最近一次未超限、通过原生回调接收且未返回终态的原因；结束后仍可按同角色、同实例精确读取，但它不代表游戏效果已确认）；未知 ID、观察者会话或身份不可确认时返回 `nil`。不能枚举、控制目标或读取目标私有状态。换图不改变同角色身份；换角色或实例后旧目标不可观察。状态来自原生会话而非本帧尚未提交的草稿，放键等待原生确认；当前会话内读取不代表本帧动作已提交。

```lua
local result = context.tick.session_status(executor_id)
if result and result.status == "completed" and result.control_released then
  -- 执行者已结束且原生确认放键
end
```

### 性能观测

原生桥顶层 `tick_profile` 及会话状态的 `tick.profile` 是同一份 **runtime 生命周期聚合**，不是 Lua `context.tick` 的字段，也不表示该会话独占成本。`host_tick_calls` 包含全部宿主调用和空闲早退，`active_frames` 为实际处理帧，`reentrant_tick_calls` 为重入早退。`tick/observe/refresh_core/lua` 各含 `samples/total_us/max_us`：分别计完整 Tick、宿主快照复制、核心领域刷新及 `main` 调用，单位微秒。Lua 项含调用过程中绑定与惰性领域读取，不含初始化或回调后的动作提交。子阶段已包含在完整 Tick 中，不能相加。排除 Start 初始化、宿主原有 Capture 及桥状态发布；空闲不会为了计时新增领域采集。降频时 `observe` 仍随活动宿主帧推进，`refresh_core` 只计有到期消费者的稳定帧，`lua` 只计实际入口调用，不能直接拿不同分母的均值相减作为净耗时。`tick.profile.events` 另外给出跨会话事件总线的 `published/delivered/dropped/expired/dedupe_rejected` 计数，与 Lua 时间分开。

比较测量窗口时用累计计数和 `total_us` 的差分计算均值；`max_us` 是生命周期峰值，不能用差分求区间峰值。这些是墙钟时间，不是独占 CPU 时间，也不等同于总帧耗时或动作延迟。

`script status` 的每个会话在 `tick.session_profile.initialization_us` 单列入口顶层执行的墙钟微秒（包括顶层 `require`），不含入口编译、上下文安装或后续 `main` 回调。顶层执行后即使报错或超预算也保留耗时；编译失败等根本没有进入顶层执行时是 `null`。初始化超限直接 `rejected/tick_overrun`，`skip` 只对已开始的回调生效。按指令计数时，墙钟耗时仅用于诊断，不能据此判定超限。检查初始化失败不能只看 `budget_yields` 或 `max_resume_us`，二者都只统计回调。

`bridge status` 的可选 `host_profile` 记录 GUI 最近一次完整更新，`seq` 通常落后外层快照一帧，首帧为 0。`steps/total_steps/max_steps` 为该帧、累计和单帧最多的本地角色更新次数。`interval` 为相邻更新入口间隔；`original` 为原版更新耗时，其中 `local` 是本地角色原版更新，`physics` 是桥在每个角色步末采样的耗时；`bridge` 为原版更新返回后的桥处理（含运行时、状态发布和输入投递）。各项的 `last_us/total_us/max_us` 均为单调墙钟微秒。用本次运行内累计值的差分对照步数和帧数；追赶多步不代表 Lua 补跑。不要用历史峰值判断当前是否就绪。

需要定位单个 Lua 包内部阶段时，入口可在阶段边界调用 `context.tick.profile_mark(name)`。名称固定为 `entry/metrics/world/poll/resident/supply/terrain/idle/hunt/follow/travel/publish`；未知名称或参数数量错误按普通 Lua 错误结束会话，避免用户输入形成无界指标。每次 `main` 从 `entry` 开始，marker 结束前一阶段并启动新阶段；正常返回、提前返回、Lua 错误及预算 overrun 都由 Runtime 使用 `steady_clock` 收尾，阻塞 C 调用结束后也会计入当时阶段。marker 只更新内存计数，不写文件，也不改变预算或动作提交语义。

会话状态的 `tick.session_profile` 是该 session 独有的累计结果，终态后仍可读取：`scope="session"`，`last_overrun_phase` 为最近一次超限时所在阶段或 null，`phases` 固定包含上述名称。每阶段提供 `samples/total_us/max_us` 及非累计 histogram：`0_10ms`、`10_25ms`、`25_50ms`、`50_100ms`、`100_200ms`、`200_500ms`、`500_1000ms`、`gte_1000ms`。相邻 marker 之间的时间完整归前一阶段；同一阶段可在一次回调中出现多段，因此阶段 `samples` 不等于 tick 数。它与 runtime 生命周期 `tick.profile` 是两套不同作用域，不得混合求差或把阶段和完整 `lua` 时间相加。

### 独立只读领域

`context.game`（也作为全局 `game` 提供）不提供阻塞动作、`sleep`、任务控制或按键接口；动作通过 `player` 状态机提交。`game.log(text)` 接受字符串，单条最多4096字节、单次调用日志合计最多65536字节，写入该会话的原生事件日志；时间使用 `context.tick.time/delta`。标准库按 Lua 原样提供，基础语言、`io/os/package/debug/coroutine` 以及 `load`、`require`、`pcall`、`print`、`setmetatable` 等均可用；运行时只负责调度、预算和原生 I/O，不裁剪语言能力。每个领域是独立只读 table，嵌套表也只读；常规写入报 Lua 错误，`rawset` 只在脚本侧影子生效、不改变运行时观察。有到期会话时，核心 `character/world/scene` 在该宿主帧统一刷新一次，所有到期会话共用当帧新鲜结果；没有到期消费者的帧不为Lua刷新核心领域。其余领域每宿主帧按需采集一次，同帧跨会话复用；不会按地图ID复用上次决策的动态scene。领域直接展开原生观察的 `data` 字段并附带 `status/error`，不额外嵌套一层 `data`。不支持或暂时不可读通过领域状态和错误说明，未知字段缺失或为 `nil`，不借另一后端补齐。

| 属性 | 内容与边界 |
| --- | --- |
| `game.character` | 当前玩家实体：共享可移动物体的 `x/y/velocity`，以及 `id/name/level/job/hp/max_hp/mp/max_mp`；`max_hp/max_mp` 是客户端已应用装备与技能后的当前有效上限，不另以这两个字段发布基础上限；有效上限无法认证时角色观察保持未知，不回退成基础值。长字段 `strength/dexterity/intelligence/luck/ability_points/skill_points/experience` 及简写 `str/dex/int/luk/ap/sp/exp`；`movement` 是角色能力参考，`on_ground/on_rope/attacking/action_idle/native_updates` 是本角色原生事实，未知时为 `nil`；与本端可读取的角色领域事实合并。`skills` 以技能 ID 字符串为键，包含已学等级 `level`、可选的 `master_level` 以及下述资源字段。`skills_complete` 只表明已学记录是否完整；缺失或为 `false` 时表示观察不完整，不能当成未学习；`buffs` 是本地角色当前的临时状态（buff）列表，来自 GIVE_BUFF/CANCEL_BUFF 收包跟踪，每项含 `stat`（服务端 BuffStat 名）、`label`（中文名）、`value`、`buff_id`、`duration_ms`、`remaining_ms`，`buffs_status` 为 `ok` 表示数据可用，脚本续 buff 可据此判断 |
| `game.world` | `instance_id/scene_generation/ready/in_game/map_id`；既有角色快照位置仍提供 `x/y` 和 `position={x,y}`，`facing` 沿用 `Left/Right`；`settled/dead/revive_requestable` 未知时不提供。新实体运动字段不挂在此领域，GUI `settled` 保持未知 |
| `game.scene` | `players/monsters/npcs/projectiles/drops` 的实体列表按本端支持范围提供，各行共享可移动物体的位置与向量契约；怪物项可带 `controlled`（本端是否持有该怪物控制权）：GUI 端保持未知；集合或字段不可读保留未知，不把不支持的集合写成空列表；完整性按本端实际能力声明 |
| `game.scene.party_events` | 本端在当前场景收到的组队任务通关特效 `clear`（布尔）、错误特效累计次数 `wrong` 和最近 32 条拾取广播 `pickups`。每条含 `seq`、`object_id`、`character_id`、`pet`；序号从 1 开始，换场景时与特效一起重置。没有收到不代表未发生；未安装接收回调时字段缺失。不能由物品消失推断拾取者、数量或入包成功。 |
| `game.scene.party_events.reactors`、`reactor_departures` | 当前场景收到生成事件的机关（例如木箱）及已经收到移除通知的机关。各行含 `object_id/template_id/x/y/state`。没有可靠样本时字段缺失；重新出现时从移除列表中删去。离开视野也可能收到移除，不能由空表或消失推断已打破、已掉落或已收齐。 |
| `game.remote_attacks` | 本端被动收到的其他角色出手广播，按需读取当前场景最近 128 条。只说明本端观察到出手展示，不能据此确定施放位置、命中、伤害或击杀。 |
| `game.local_attacks` | 本人近战、远程和魔法出手，按需读取当前场景最近 32 条，含实际选中对象和各段显示伤害。不会把按键意图或其他玩家的攻击计入。 |
| `game.inventory.items[]` | 消费栏 200～202 类、其他栏 400～402 类的堆叠行可带 `drop_ref`。它标识当前物品栈，不保证可丢。见[丢出物品](#丢出物品) |
| `game.inventory.cash_body` | 本角色当前现金穿戴槽 -101 至 -111，仅提供部位号字符串 `"1"` 至 `"11"` 对应的物品编号，不含属性或操作引用。空表表示这些槽没有现金穿戴；缺失或 `nil` 表示读数未知。 |
| `game.inventory`、`game.quests` | 本端原生背包/装备和任务领域。普通装备的 `equipment` 含 opaque `object_ref`、`body_slots`、实际实例 RUC/CUC、四维、HP/MP、攻魔、防御、命中/回避/hands/速度/跳跃、静态武器 `attack_speed`、十进制字符串 `expiration`、`instance_fingerprint`，以及 `requirements_known` 和静态 IMG `requirements={level,job,strength,dexterity,intelligence,luck,pop}`；未知要求或武器攻速不补零为已知。任务动态性仍遵循本端来源声明 |
| `game.chat` | GUI 不提供历史快照，`status="unsupported"`；实时收发用 [context.chat](#游戏聊天) |
| `game.dialog/shop/ui/hotkeys/interaction/notifications` | 按需只读观察；支持范围与原生领域一致。没有通用窗口操作或 `player.interact` 入口；交谈、答复和不限地图的 `close` 见[指定 NPC 对话](#指定-npc-对话) |

`game.remote_attacks.status="ok"` 时提供 `map_id/scene_generation/first_seq/last_seq/events`。`events` 按 `seq` 递增，每项只含序号 `seq`、本端收到至采样的毫秒数 `age_ms`、角色 ID `character_id`（未知为 `nil`）和整条广播是否解析成功 `parsed`。解析失败也占序号。领域缺失或状态非 `ok` 表示未知，不能当作空窗口。

`game.local_attacks.status="ok"` 时提供 `map_id/scene_generation/character_id/observed_at_ms/first_seq/last_seq/events`。`observed_at_ms` 和事件 `at_ms` 为 Unix 毫秒。每项还含 `seq`、`parsed`、可读时的 `skill_id`（0 为普攻）以及最近一帧的 `x/y` 站位参考。`parsed=true` 时 `targets` 是本次选中的怪物列表，每项含 `object_id` 和 `hits` 数组：正整数为各段本机显示伤害，0 表示该段显示 MISS，-1 为未知。空目标数组表示已观察到无目标出手；`parsed=false` 的特殊技能或不完整数据没有 `targets`，不能当作打空。只含本人客户端实际提交的普通攻击路径，不包括召唤物、持续掉血或服务端修正，不证明实际扣血或击杀。两个窗口各自独立去重。

空窗口满足 `first_seq=last_seq+1`，初始为 `1/0`。换场景清空事件但序号延续。脚本应按实例、地图和场景代次重建游标；同场景只消费上次 `last_seq` 之后的事件。如果 `first_seq` 大于上次 `last_seq+1`，说明漏读了事件，不能把该时段当作完整样本。首次读取没有此前的覆盖保证。

`game.character.party` 是当前 GUI 登录角色的只读队伍观察。只有 `status="joined"` 时才有正整数 `id`（游戏队号）、`leader_id`（队长角色 ID）和含本人的 `member_ids`（1～6 个角色 ID，数值升序，不表示队长或队伍槽序）。单人建队也可能是 `joined`。`status="none"` 表示登录同步完成且无队伍，或已确认退队、被踢或解散；后者的 `departure` 分别为 `leave/expel/disband`。`unknown` 或字段缺失时身份尚未确认。不能把邀请、接受请求、血量公告或同图玩家当作名册。`generation` 在成员或队伍身份变化时更新，不能跨客户端比较；普通换图或仅换队长不会重排，判断队长要比较本拍 `leader_id`。北斗 1.12 在原队长下线后可能发出未实际完成的转交通知，此时以完整名册为准。名册不表示在线、同图或正在狩猎。组队动作见 [CLI](CLI.md#游戏队伍)，不增加 Lua 指令。

`game.character.buffs` 按属性记录最近收到的状态，不是施放历史。`disease=false` 时，普通技能的 `buff_id` 为技能 ID，物品为负物品 ID；`value` 是有符号 16 位数，`SHARP_EYES` 例外，按无符号 `(x << 8) | y` 读取。多属性效果重发时，某项 `value` 可能来自更强的另一来源，`buff_id` 和剩余毫秒数仍属于该次重发的来源。逐属性比较强度，不用来源 ID 推断施法者或所有属性都由该技能提供。`remaining_ms` 由本地收包时间估算，`duration_ms=0` 时不按时间清除。`ok` 只说明能读收包缓存，不保证入场前的状态或特殊格式包已收全。

`disease=true` 表示疾病，`stat` 为 `SLOW/SEDUCE/ZOMBIFY/CONFUSE/STUN/POISON/SEAL/DARKNESS/WEAKEN/CURSE` 之一。此时 `buff_id` 是 `(怪物技能等级 << 16) | 怪物技能类型`，不能当玩家技能 ID。普通增益和疾病即使复用掩码位也分别撤销。

每条 `game.character.skills["技能ID"]` 还可带 `name`（名称）和 `resource`（当前已学等级的原始整数字段 `mpCon/hpCon/damage/mad/attackCount/mobCount/bulletCount/bulletConsume/range`，只含实际存在的项）。原生桥按需读取本端 `String/Skill.img` 和技能所属职业分组的 IMG；按资源目录、技能 ID 和等级缓存结果，换目录或重启客户端后重新读取。名称与等级资源独立，缺文件、缺等级或字段类型损坏不会抹掉已学等级，不补零。`mobCount` 是技能资源中的目标数，不是已命中的怪数，也不能用攻击段数或投射物数替代。`range` 不是通用命中距离，出手前仍须结合技能分支、被动、装备、怪物判定框和地形核验。

若该等级含一对原生向量，`resource.lt`、`resource.rb` 还分别提供 `{x=整数, y=整数}`；任一缺失或类型不符时两者都省略，其余有效整数字段不受影响。例如已学枪连击 Lv30 时，`game.character.skills["1311001"].resource.rb.x` 是 `-16`。这是左向的原始近边，向右施放时还须镜像；雷电术、冰咆哮的当级矩形则直接平移到普通施法原点。不要把任意技能的原框当作攻击区域；冰冻术、圣箭术和箭扫射没有这种等级框，使用[各自的选怪规则](V17_SKILL_RANGE_RESEARCH.md)。

所有已学技能共用这一查询。`resource.x` 为可选整数参数，如魔力激化的耗蓝百分比，并非通用横距。标量异常导致 `resource` 缺席时，独立的 `range_hints` 仅保留仍可读的 `range` 或成对向量；不能用它恢复消耗、目标数或出手许可。`summon_attacks` 以 `attack1`、`attack2` 等动作名为键，含原资源中存在的整数 `r`、向量 `sp` 或成对 `lt/rb`，与角色等级框分开。

```lua
local entry = game.character.skills[tostring(skill_id)]
if entry then
    local raw = entry.resource or entry.range_hints or {}
    local distance, lt, rb = raw.range, raw.lt, raw.rb
    local summons = entry.summon_attacks
end
```

buff 归 `game.character`，不在 `player.status()`。GUI 桥按 GIVE_BUFF/CANCEL_BUFF 收包跟踪维护该列表，`buffs_status` 为 `ok` 时没有已跟踪的 buff 才是空列表。收包观察未启用时为 `unavailable`，不应据此补放技能或吃增益药。列表只反映本端已收包的事实，不通过服务端查询补齐，也不伪造未收到的记录。

`game.character.pet_care` 只投影本次登录的本角色事件。`character_id` 必须与当前角色一致；`generation` 是登录或进入商城时的快照代次，不是普通换图的 `scene_generation`。`inventory_complete=true` 时才可据 `pets` 判断现金栏中的全部宠物，不能用空现金栏推断商城保管箱为空。每行包含原 `slot`、`item_id`、十进制字符串 `instance`、`active`、最近一次实际 `fullness` 与读数年龄 `age_ms`。`active_count` 只反映已核实的出战槽，不是所有权数量。未知不等于空槽或未出战。

`hp_item`、`mp_item` 是当前客户端宠物自动药栏（0 为空、`nil` 为未知）。`equipment` 是当前已穿的宠物装备，键为 `abs(负槽位) - 100` 的十进制字符串。首购、穿戴和药栏配置只以原角色的实时数据为准。`login_hp_item`、`login_mp_item`、`login_equipment` 保留登录同步值供诊断，不用来确认改栏或穿戴；原版客户端收到药品号 0 时可能沿用本地配置。

`player.use_item(2120000)` 只需物品号。GUI 桥对 212 类采用原版客户端的宠物食品入口，无需打开背包、绑定键位或指定目标。游戏决定哪只出战宠物进食；主控只在能确认唯一最低饱满度且低于 70 时提交。同一宠物实例饱满度上升或食品数量减少，任一发生即可确认成功，不要求地图或场景代次一致。**须使用配套原生桥**：旧版普通用药入口可能只消耗食品而不增加饱满度。

`game.scene.monsters_complete`、`game.scene.drops_complete` 分别表示本次**客户端观察列表**的完整性。`true` 表示原生列表遍历及成员复核通过；`false` 表示读取失败或确认不完整；`nil` 表示没有可判断的样本。`game.scene.status="ok"` 不保证两个列表都完整。仅空列表且对应标志为 `true` 时，才可确认本端没有观察到该类对象；这个结论不覆盖全图，也不保证每条记录的可选字段都已知。

下面是最小只读探针：只在列表完整时返回计数，否则保留未知。

```lua
local function main(context)
    local scene = context.game.scene
    return "done", {
        map_id = scene.map_id,
        monsters_complete = scene.monsters_complete,
        drops_complete = scene.drops_complete,
        monsters_count = scene.monsters_complete == true and #scene.monsters or nil,
        drops_count = scene.drops_complete == true and #scene.drops or nil,
    }
end
```

V17 GUI 的活动怪物可提供 `attack_rect={left,top,right,bottom}`，表示原版普通选怪所用的绝对地图矩形（X 向右、Y 向下，对同一局部框的两个原生位置取并集）；这是本 tick 的选择几何，不是绘制包围盒、脚点或命中证明。字段缺失时不能用脚点冒充。普通法术原点另见角色的 `magic_origin_is_caster`。

场景首次遇到怪物模板时，原生桥按 `template_id` 打开本端 `Mob` IMG，读取动作帧是否存在和模板属性，不请求贴图尺寸。释放 IMG 后按资源根和模板复用结果。桥状态同步提供已知值，独立 `inspect scene` 不承诺这些字段。

- `game.scene.monsters[i].can_fly` 表示飞行能力，不表示本拍正在飞或角色可以打到。沿 `info.link` 指向的本地数字模板解析。存在有效 `fly` 动作帧时为 `true`；没有 `fly` 且有 `move` 或 `jump` 动作帧时为 `false`；资源缺失、链接断开或循环、没有可判断动作时为 `nil`。不以 `flySpeed` 正负、速度向量、坐标或离地距离推断。
- `game.scene.monsters[i].undead` 表示亡灵属性。仅无 `info.link` 且 `info.undead` 为整数 `1` 或 `0` 时分别为 `true` 或 `false`；有链接、缺失、不可读或其他值均为 `nil`。群体治愈的伤害候选只计入 `mob.undead == true` 的怪物。
- `game.scene.monsters[i].template_error` 仅在模板读取或模板链接失败时提供。`code` 为 `missing_file`、`io_error`、`invalid_img`、`unsupported_img`、`invalid_link` 或 `link_cycle`；`template_id` 指向出错的那一级，可能不同于场景怪物的模板号。前四类文件错误在 5 秒后仍有需求时才重试，成功后清除错误。非法链接和循环在当前只读资源根下复用诊断。属性未声明不是文件错误，不能据此把未知当成 `false`。

怪物项可提供 `hp_percent`（`1..100` 的整数）、`hp_sequence`（该实例从 1 开始的变化序号）和 `hp_source="server_mob_hp"`。这三个字段来自原版客户端收到的对象级百分比消息；同一百分比重复收到不增加序号，两个 tick 之间可能收到多次变化。没有取得有效样本时三项均为 `nil`，包括只出现初始化显示、只收到含义不明确的 `0`、以及仅通过其他路径显示血条的情况。收到含义不明确的 `0` 会使原样本失效，但不会发布 0% 或死亡；再次收到正值则恢复观察，序号会跳过失效点。仅血条隐去而未收到更新时，仍只报告最后一条有效样本。仅在同一 `scene_generation` 和 `object_id` 的连续观察内比较；场景变化或实例离开后旧样本不复用。这不是实时 HP、命中计数、击杀确认或伤害归属。

最小读取示例（返回当前已观察到的第一条，不控制角色）：

```lua
local function main(context)
    for _, mob in ipairs(context.game.scene.monsters or {}) do
        if mob.hp_sequence ~= nil then
            return "done", {
                object_id = mob.object_id, hp_percent = mob.hp_percent,
                hp_sequence = mob.hp_sequence, hp_source = mob.hp_source,
            }
        end
    end
    return "done", "no_hp_sample"
end
```

### 当前静态场景与跨图

`context.scene` 由本端原生 tick 引擎维护，策略文件可直接读取：

- `instance_id/character_id/map_id/scene_generation` 表示这份静态场景的身份；每次稳定回调中，地图和代次与 `game.world`、`context.tick.scene_generation` 一致。初始调用方的身份锚点仍先核验，随后不以调用方旧地形作为回退。
- `terrain.status="available"` 时提供 `source`、`footholds`、`ropes`、`monster_spawns`、原始 `portals` 与静态导航数据 `navigation`。平台段含整数 `id/x1/x2/y1/y2/prev/next`，绳梯含整数 `index/x/y1/y2`，本端已知的整数 `l/uf` 可选保留。坐标沿用地图原始像素方向，各列表可为空。
- `monster_spawns[]` 来自本图 IMG `life` 中 `type="m"` 的静态记录，含 `x/y` 和可选 `foothold`、`template_id`、`name`。`life.id` 为整数或纯十进制数字字符串（可有前导零），值在 1～2147483647 时才发布数字 `template_id`；名称取自同端 `String/Mob.img` 中对应模板的非空 `name`。编号缺失或损坏时保留原刷点；名称不可用时仍保留有效编号。同一模板的多个刷点不合并。刷点不代表当前活怪，不能用模板编号替代 `game.scene.monsters[]` 的实例 `object_id`。
- `portals[]` 按 IMG 原始顺序保留记录，字段为可选的 `index/name/x/y/type/target_map_id/target_name/script`；重复名称不归并，缺失或类型不符的字段保持缺失，不补零、不选择第一个同名目标。已知字段或记录索引存在但类型不符时，记录另带 `malformed=true`，使策略能区分真实缺失和坏类型而默认拒绝该候选。
- `terrain.navigation` 是本端共享 C++ 在稳定场景读取时从原始地形一次派生的静态导航数据，不占用 Lua 计算时间，并按客户端场景快照跨会话共享；内容只含环境几何和公开的客户端导航模型常量，不含角色属性、边代价或脚本策略：
  - `model`：派生使用的客户端导航模型常量 `stand_height/wall_margin/min_platform_width/jump_rise/drop_min/drop_max/rope_grab`。脚本重建或复核关系时可读取同一组值。
  - `terrain_left/terrain_right`：本图地形左右边界。
  - `platforms[]`：被竖直墙切分后的可站立平台，`index` 从 1 开始；`left/right` 为水平范围，`open_left/open_right` 表示能否从该物理边缘走出，`segments` 是扁平数组，每 4 个数为 `left,right,y1,y2`，平台高度按段线性插值。
  - `walls`：合并后的竖直墙扁平数组，每 3 个数为 `x,top,bottom`。
  - `ropes[]`：`index/x/y1/y2` 与 `platforms` 相交层。`platforms` 为扁平数组，每 2 个数为平台 `index` 与该平台在绳 x 处的高度；单层也会列出，是否可攀爬由策略按模型常量决定。
  - `candidates`：`walk/step/jumpup/drop` 为每 5 个数 `from,to,x,destination,rise` 的扁平数组，`rope` 为每 6 个数追加 `rope_index`；五个键始终存在，候选数组可以为空。`from/to` 是 `platforms` 的 1 基索引；`x` 为源平台对齐点，`destination` 为目标平台落点。`walk/step` 的 `rise` 为相邻平台边缘高度的源减目标，虽然 `x/destination` 会向平台内部偏移；`jumpup` 取候选 `x/destination` 的高度差（源减目标）；`drop` 为目标落点高度减源开放边缘高度（向下为正）；`rope` 为目标减源高度，负值表示沿绳向上。平台只折叠在端点坐标、高度和原始链接上相互接合的地面链。若原始 `prev/next` 只允许单向走过精确相接的端点，跨平台关系可作为有向 `walk` 候选；横向重叠或高度接近不证明可反向走回。候选只是静态几何与原始拓扑关系，边成本、禁边、适用筛选与执行由策略维护。
- `navigation` 只包含几何派生关系，原生层不会把 `portals` 自动变成路径边。新版伴游机器人在 Lua 建图时把普通无脚本同图入口和唯一的本图目标匹配到平台，不按地图编号放行。静态候选不能证明通行；实际按上前要排除入口歧义，单次触发后放键并确认同一场景中的目标平台和落点，失败不盲重试。详见 [地图内捷径](MAP_SHORTCUTS.md)。
- 缺图、坏字段、无法读取等返回 `unavailable`，空自身地形且存在 `info.link` 返回 `unsupported`；`error` 及可用的 `message/details/source` 说明原因。不可用时不带 `footholds/ropes/monster_spawns/portals`，不把缺失坐标补零，也不跟链接地图或另一后端拼出地形。有本图完整自身几何时可直接使用，不因额外 `info.link` 拒绝。
- 同一会话可以继续跨图，`context.state` 和已有 `options/route` 不重建。换图沿现有规则暂停回调并清除旧输入；转场立即使当前静态场景不可用，首次稳定到期帧再读取本图。稳定但资料不可用时仍调用 `main`，由策略决定等待或退出；资料结果在当前场景有效期内共享，不逐 tick 重读；`navigation` 与原始几何由客户端场景快照跨会话共享。相同地图ID的新场景代次也重新读取。
- `scene` 槽及嵌套数据只读，不能由策略替换。旧表引用仍是带旧身份的历史只读快照，不能当成当前图；需要缓存路径等进度时放入 `context.state`，发现代次变化后自行重规划。

跨图路线不由场景几何生成：需要路线时，调用方先用原生只读查询 `world-map route START GOAL` 获得腿序列（每段 `from/portal/to` 与门户坐标 `portal_at`），再由**显式注入的调用方**把它放入 `context.route`。当前普通 `script run/start` 不自动查询、也不自动注入路线，运行时也没有 Lua 路线查询入口；没有注入时 `context.route` 为 `nil`。tick 引擎不生成、不更新路线，Lua 只消费注入的腿序列；门户模型、有向 BFS 与版本化文件缓存都在原生/CLI 侧，不放进 `context`，Lua 不解析模型也不搜索。查询按有向门户、最多 24 段返回，script 门户与外部目标不参与；付费交通不在路线模型内。

GUI 原生桥按显式配置的同端只读 `game_data` 目录读取单张 IMG，不按工作目录猜资源根，不经 Python 换图回填。`game.scene` 仍只负责动态实体观察，不增加公开的 `game.terrain` 查询。

```lua
local scene = context.scene
if scene.terrain.status ~= "available" then return end
if context.state.scene_generation ~= scene.scene_generation then
    context.state.scene_generation = scene.scene_generation
    context.state.maps_seen = (context.state.maps_seen or 0) + 1
    -- 在此丢弃依赖上一场景的平台图、门户阶段等缓存，再规划本图。
    local navigation = scene.terrain.navigation
    game.log(("map=%d generation=%d platforms=%d walls=%d"):format(
        scene.map_id, scene.scene_generation,
        #navigation.platforms, #navigation.walls // 3))
end
```

### 运动观察与静止参考

移动状态属于实体，不属于世界。共享观察模型的 `MovableObject` 是自己、其他玩家、怪物、NPC、投射物和会移动的掉落物的共同基类，各自拥有 `x/y/velocity`；角色自己的位置和运动向量从 `game.character` 读取，其余从对应 `game.scene` 列表中的实体读取。该统一发生在观察模型，不重写原生继承树。`position_source` 标记位置来源；原生位置投影可能为整数，与内部未舍入的运动采样不混用。GUI掉落物现有 `x/y` 是原生目标落点锚点，标为 `native_drop_destination`，不是悬浮或拾取飞行的当前显示位置，其向量保持未知；不为填满共同字段而伪造当前位置或零速度。

`entity.velocity={x,y,source}` 单位为**地图像素/秒**，右、下为正，上升时 `y<0`。`source="native"` 表示本端当前速度字段的已校验读取；`source="native_update_delta"` 表示同一实体完整原生更新前后未舍入坐标的位移除以该逻辑步长，并附 `interval_ms`，是这段更新的平均运动向量。`interval_ms` 随样本给出。坐标和速度不使用重复渲染的整数像素作差。初次样本或原生显式重定位无法形成连续区间时保持未知。`nil` 与实际已测得的 `{x=0,y=0}` 不同，不借用自己或另一实体的向量，也不按物体类型硬填零。

向量描述本客户端的运动，不承诺服务器权威速度或下一步轨迹。远端玩家位置可能出现追赶跳步；相应区间向量可呈脉冲，不能解释成服务端连续跑速。投射物条目不自动表示碰撞或伤害，也不伪造跨帧稳定ID。已支持的原生飞行集合不代表全部怪物投射物、召唤物或地图危险物，需查看覆盖范围与 `projectiles_complete`；不支持的集合保持未知。掉落物即使 `landed=true` 仍可能悬浮移动，不能据此推断向量为零。

`character.magic_origin_is_caster` 是 V17 角色普通法术的原点事实：`true` 表示当前没有原生重定向引用，原点是角色；`false` 表示存在重定向，不能用角色坐标代替；未知时为 `nil`。它不验证施放准入，也不用于召唤或放置效果。

V17 的 `character.attack_profile` 按实装编号读取本端武器的 `info.attack` 和 `info.afterImage`，与现场动作组、形象核对后才提供 `weapon_id`、`action_set`、`family`、`move_action`。例如棍棒 `1322005` 是 `1/mace`，短枪 `1492000` 是 `9/gun`。`move_action` 去掉朝向位，原版 GUI 对照中 `2` 为普通行走，`4` 为普通站姿。武器或现场不匹配时没有该档案。背包及实装武器的 `equipment.action_set`、`equipment.after_image` 只说明模板属性，不代表已经穿上。消耗栏采样不完整时不能凭空列表判定缺弹，须核对 `inventory.checksums_valid` 和 `inventory.capacities["2"]`。

`actions` 按动作名保存原始左向矩形列表，例如 `profile.actions.swingO1[1]` 是 `{left, top, right, bottom}`。同一动作的不同变体保留为独立候选，不合成大框；候选不全时省略该动作。形象文件暂时打不开时报告 `actions_pending=true`，等原生重读，不沿用上拍的框。动作资料不代表施放许可或命中。读取例：`local p = context.game.character.attack_profile; local boxes = p and p.actions and p.actions.swingO1`。

`character.on_ground` 来自本端地面事实，`character.on_rope` 来自 V17 已校验的绳梯关联，二者未知时都不能靠重复坐标或互相取反推断；`character.attacking` 的攻击动画在当前 GUI 保持未知，不把任意单次动画伪装成攻击。`character.action_idle` 是独立的原生动作锁事实：GUI 读取已校验 Avatar 单次动作索引及其原生结束清理；负值代表无该单次动作。行走、腾空、输入保持或按键释放不单独决定此值。它不承诺MP、武器、目标、冷却、攀爬或UI等其他准入条件满足；未知时为nil。`character.native_updates` 只随真实角色更新增加，不是输入消费或服务器效果成功的凭据。

`character.physics` 是本角色**同一次原生更新**的整份物理末态，与显示位置、区间均速向量和静止参考分开：

| 字段 | 含义 |
| --- | --- |
| `update_id` | 该样本对应的真实角色更新号，与 `character.native_updates` 复用同一更新源，不新增计数器；GUI 为原生角色更新计数。不能在混合模式里用更新号差乘固定30ms换算全部时间 |
| `step_ms` | 本样本实际模拟积分时间，不是宿主发布间隔；GUI 为 V17 固定30ms角色逻辑步 |
| `x`、`y` | 当前未插值、未圆整的物理脚点，地图像素坐标。不是 `character.x/y` 的显示/插值缓存，两者不能混用参考点 |
| `velocity` | 同一步末态的世界瞬时速度 `{x,y}`（px/s，右/下为正）。本端不能如实给出时为 `nil`，不用完整步位移均值或另一后端补齐 |
| `on_ground` | 同一步末态的原生接地事实；不能靠重复坐标、显示位置或另一后端推断 |
| `support_foothold_id` | 可选的正整数原生支撑 Foothold ID；仅在同拍接地且 `VecCtrl+0x110` 指向经核验最终 vtable `0x00B40378` 时读取 `CStaticFoothold+0x48`。未知、空中、错误类型或读失败均为 `nil`；不发布原生指针，不代表已验证与地图导航平台ID的映射，也不能直接用于导航控制 |

整个记录未知时 `character.physics=nil`；记录存在但单个字段未知时为 `nil`，不填0。旧 `character.x/y`、`game.world.position/x/y` 与 `character.velocity` 语义保持不变：`character.velocity` 仍是本端原生速度或完整原生更新位移均值（`source="native_update_delta"` 且带 `interval_ms`），不能当作 `physics.velocity` 的替代。

GUI 在真实原生角色更新之后缓存整份记录，重复宿主帧和 CLI 读取复用同一样本，不重新拼装不同参考点。校准前先按[运动校准脚本与离线比较器](#运动校准脚本与离线比较器)采样。

攀爬观察有已确认的适用性缺口：GUI原版攀爬直接更新y，普通世界速度字段不适用（实测每30ms移动3px而`physics.velocity.y=0`）。GUI桥读取绳梯关联（`0x9CC0F5`）并在附着时把速度保持未知，不再把不适用零值发布为已知0。攀爬对账需分别记录位置变化、附着与实际步长，具体规则和后续观察调整见[其余运动规则第2节](V17_EXTENDED_MOTION_RULES.md#2-攀爬绳索与跳梯251)。攀爬跳梯解绑的首个30ms样本是原版分支写入态：速度已知、位置尚未积分（下一步才移动），按普通 update 对齐即可，不把它当作位置异常或零速度。

`game.character.movement` 与当前速度分开，是**静止平地、正常行走/普通跳跃、无额外外力和障碍**的模型参考。已知时提供：

| 字段 | 含义 |
| --- | --- |
| `kind="model"`、`model`、`conditions` | 推算性质、本端模型名、`stationary_flat_ground_normal` 适用条件 |
| `effective_speed/effective_jump` | 当前本端物理实际使用的有效 SPEED/JUMP 百分比属性，不是配置上限或默认100 |
| `max_speed` | 正常平地完整方向输入的参考最大移速，地图像素/秒；不是所有状态下的硬速度截断 |
| `max_jump_height` | 从静止起跳可上升的参考高度，地图像素；不是当前位置相对目标平台的可达保证 |

使用 `v17_normal_continuous_v1`：以本端已加载 `Data/Map/Physics.img` 系数、有效 SPEED/JUMP 属性和构造缺省倍率，在正常场地系数为1、平地坡度为0条件下推算连续参考（`max_speed=walkSpeed×SPEED/100`，`max_jump_height=起跳速度²/(2×重力加速度)`）；实际30ms离散更新及整数位置可造成高度差异。参考不替换真实物理，也不作为所有状态下的硬截断。有效属性变化后随采样更新；来源或校验不可用时为 `nil`，不用静态模板或属性cap补齐。

行走渐近趋于稳态，不能用速度严格等于参考值作为起跳条件；示例按目标方向达到参考移速的99%判断，不用固定时长、距离或仅凭速度不再变化。斜坡、墙、绳梯、水下、技能、推力、平台运动、天花板等不符合参考条件，需另行判断。

### 运动校准脚本与离线比较器

`shared/scripts/calibration/tick-motion-calibration.lua` 是随镜像固定的有界运动采样探针，用于建立 GUI 物理pose基线；它不修改运动规则、导航控制阈值或任何观察语义。脚本固定 `@tick.gear 4`，只通过 `player.move/jump` 施加一次行走、制动、反向、静止跳、方向跳、空中松向或空中反向输入，不攻击、不用药、不换图。开始前要求：世界就绪、本图怪物列表可读且为空、`character.physics` 的 x/y 与 `character.movement` 可用、`character.on_ground=true`；会话用 `--seconds` 限时，脚本另按 `timeout_ms` 主动放键结束。只在安全平地、无怪且仅本脚本控制角色时使用。

每个 tick 通过 `game.log` 输出一行稳定前缀 `BEIDOU_MOTION_CAL v1 ` 的 JSON，字段包括：场景身份、tick 时间/档位、`character.physics`、旧 `character.x/y` 与 `character.velocity`、`movement` 有效属性、当前输入与意图边沿，以及本帧样本相对上一样本的 `first/new/repeat/gap/missing/regressed` 标记。脚本不插值、不补造掉样，样本缺失或更新号跳变由比较器判证据不足并重采。

```bash
# 在两个 GUI 实例或两个版本上各选一个安全平地场景，按同一 scenario 和 direction 分别运行一次。
workbenches/workbench dev/GUI_NAME script run \
  /opt/beidou-pilot/shared/scripts/calibration/tick-motion-calibration.lua \
  --scenario walk --direction right --seconds 10
workbenches/workbench dev/NAME script run \
  /opt/beidou-pilot/shared/scripts/calibration/tick-motion-calibration.lua \
  --scenario walk --direction right --seconds 10
# 记录写入所属实例桥目录的 script-events.jsonl（容器内 `$CLIENT_ROOT/runtime/bridge/script-events.jsonl`），复制两份后离线比较。
python3 tools/motion_compare.py --left gui-events.jsonl --right other-events.jsonl
```

比较器按物理 `update_id` 去重（同一更新号的多条宿主帧记录只取一份并校验位姿一致），以意图变化后的第一份物理样本作为输入消费边沿、用 `update_id - edge_update_id` 对齐相同物理步，不按 Lua tick 或墙钟对齐。逐物理步比较相对轨迹、速度和离地/落地事件；默认候选门槛为对应物理步相对轨迹≤1px、速度≤1px/s、接触事件≤1步，真机物理pose基线确认前这些仍是候选值，确认后才冻结。`step_ms` 不同、更新号缺口、物理样本/接地事实缺失或记录跨越地图/场景代次时输出 `evidence_insufficient`（退出码3）要求重采，不通过平移整段轨迹或放宽容差掩盖。GUI 本地角色普通运动的 `step_ms` 为30ms，可逐步比较；步长不同或事实缺失的样本按证据不足拒绝，不混算。

### 角色状态机与动作槽

**从单槽版本升级时需要迁移脚本。** 新版客户端的 `player.status()` 提供 `moving_x`、`moving_y` 和 `slots`。旧脚本若用 `skill(nil)` 停跳、停药或停止拾取，请改为 `jump(false)`、`use_item(nil)` 或 `pickup(false)`；跨轴改向时显式撤旧轴。脚本和 GUI 镜像应一起更新，不使用单槽脚本与多槽镜像混搭。

同一客户端的全部 tick 会话共享 `context.game.player`。X、Y、跳跃、攻击／技能、物品各自保持；拾取有独立槽，保留移动拾取用法。同一槽后写替换并取得该槽，另一槽不受影响。普通撤下只清调用会话仍拥有的槽；只停止本会话输入用 `stop("owned")`；需要显式清除所有会话当前输入时用 `stop()`。两者均不结束 Lua 会话。**槽保存持续意图，原生已开始的动作单独观察。** 不维护历史输入队列。

| API | 语义 |
| --- | --- |
| `player.move("left"/"right"/"up"/"down")` | `left/right` 设置 X，`up/down` 设置 Y；只替换同一轴，重复设置幂等。需要切换到单一方向时，先撤旧轴；`up` 可用于门户 |
| `player.move(direction, "protected")` | 对 `direction` 所在轴提交短时保护，方向取值同普通 `move`；另一轴和物品槽仍可用 |
| `player.move(nil[, "x" 或 "y"])` | 清除调用会话拥有的两轴或指定轴 |
| `player.jump()`、`player.attack()`、`player.pickup()` | 分别保持跳跃、普攻、拾取；普攻和技能互斥 |
| `player.skill(skill_id)`、`player.use_item(item_id)` | 正 int32 ID，分别保持技能、使用物品意图。物品须在已知消费栏中有正槽和已知正数量。普通药品可能反复消耗，单次用药应尽早用 `player.use_item(nil)` 撤下。宠物食品须有已确认出战宠物，同一意图最多派发一次，收到派发反馈后撤下并核实效果；结果未决不重放 |
| `player.use_item(item_id, "protected")` | 提交受保护的物品槽意图，物品准入与普通用药相同；不表示已消费。 |
| `player.return_scroll(item_id)` | 正 int32 物品 ID；一次性回城卷轴事务。同一 tick Lua 会话内重复调用返回 `true,"already_requested"` 且不重发。仅允许在地图 `100030000` 使用通用回城卷 `2030000` 或射手村回城卷 `2030004`，预期目标为 `100000000`；原生还要求角色存活、接地、动作空闲、没有明确攻击事实、未保持移动，且消费栏精确物品数量已知并大于零；当前 GUI 的 `attacking=nil` 由已校验的 `action_idle=true` 作为原生单次动作空闲依据，不把未知伪造成 `false`；替换持续攻击等旧意图时还必须等待所属原生按键真实释放，keyup 未确认时不会派发。`dispatched=true` 只证明原版消费入口已调用，成功必须观察场景代次变化和目标地图精确匹配；库存恰减一是支持证据，库存变得未知或减少后未换图都进入不重试的未知结果 |
| `player.revive()` | 无参数；仅在当前角色 HP 已知为 0 时提交普通复活意图。同一会话对尚未清除的复活意图重复调用返回 `true,"already_requested"`；原生已调用确认按钮后，同一运行实例的后续会话也不重复点击。明确未点击的拒绝可按原因重试；仅观察到角色 HP 为正后，新的死亡才可再次提交。派发不代表已恢复 |
| `player.auto_ap()` | 无参数；一次性调用客户端原版自动能力值分配流程。Runtime 自动绑定当前实例、角色和场景，不依赖属性窗口、快捷键、焦点或图形点击 |
| `player.skill_up(skill_id)` | 正 int32 技能 ID；一次性请求给该技能增加1点。仅支持原生白名单中的冒险家职业和技能，职业组、前置、SP、等级、四转 master level 与分阶累计上限均由原生端逐次复核 |
| `player.equip(object_ref, destination_slot)` | 一次性原生换装；`object_ref` 必须原样来自当前 `game.inventory` 普通装备，`destination_slot` 是该装备唯一兼容的负身上槽。更新线程重新核对实例、运行、角色、场景、源槽、对象指纹、唯一槽、输入空闲和原版背包门禁，只调用一次原版移动请求，不打开背包或使用鼠标/键盘 |
| `player.drop_item(drop_ref, count)` | 从指定堆叠丢出部分或整组物品。`count` 为 1～32767 的整数，不能超过该槽数量。与其他一次性事务共用互斥的 `transaction` 槽。见[丢出物品](#丢出物品) |
| `player.npc_talk(id)`、`player.npc_reply(id, action [, address])` | 在废都和时空裂缝的指定地图交谈或答复本会话的对话；`close` 可结束当前聚焦的可取消对话。见[指定 NPC 对话](#指定-npc-对话) |
| `player.shop_trade(op)` | 在已打开的唯一普通商店提交一笔购买或整槽出售。只接收普通表，不开关店、不整批排队。用法和完成判据见下文。 |
| `player.set_pet_potion(column, item_id, previous)` | 一次性配置事务。`column` 为 `"hp"` 或 `"mp"`，`previous` 为预期旧药号（空栏传 0）。仅接受当前背包有余量、具备对应恢复属性的新药品，须确认单宠出战及对应挂件已穿。`dispatched` 仅表示调用原版配置函数，业务层还须回读原场景两栏、宠物和库存；不打开窗口、不改变警报阈值。 |
| `player.jump(false)`、`player.skill(nil)`、`player.use_item(nil)`、`player.pickup(false)` | 分别只撤跳、攻击／技能、物品或拾取；不取消已开始的原生动作 |
| `player.stop()` / `player.stop("owned")` | 无参清全部方向和动作意图；`"owned"` 只撤调用会话仍拥有的意图，含本次回调尚未提交的草稿。例如移动脚本可用 `context.game.player.stop("owned")` 放开自己的方向和攻击，独立生存脚本的用药槽保持。两者均发起所涉及持键的原生释放，不撤回已派发的一次性事务 |
| `player.status()` | 只读共享快照，见下表；角色动画忙闲另看 `game.character.action_idle` |

设置函数返回 `ok, reason`：`true`表示本tick意图草稿受理，不表示技能已经开始、药效发生或点数已生效；能力不支持返回 `false,"unsupported"`。`skill` 必须恰好传一个参数：显式 `nil` 撤下槽，普通技能仍传正int32 ID；`skill_up` 和 `return_scroll` 必须恰好传一个正int32 ID；`auto_ap` 不接受参数；`equip` 必须传当前 opaque object_ref 和 `-51..-1` 的整数目标槽。缺参、多参、非法类型或越界ID报Lua错误，不默认为撤下或成功。撤下不依赖技能能力，先前动作也不必是技能。类型、方向和其他动作参数错误同样报Lua错误。原生忙时仍可替换/撤下输入，不保存历史待执行动作。有效草稿在回调后统一提交，同tick仅末值投放；回调内 `status().input_*` 可看到已写草稿，`action`仍来自已开始的原生动作。原生拒绝通过后续 `reason` 和原生结果观察，不冒充已执行。一次性请求由原生端先消费再调用，重入或重复写入不会重放；`dispatched=true` 只说明对应原生事务已调用，策略仍须按动作观察同角色的 HP、AP/属性、目标技能等级、装备源槽与目标槽，或回城卷轴的场景代次与精确目标地图确认实际效果；库存差只作支持证据。

物品保护只在成功提交受保护意图后开始，最多 1 秒；同一所有者再次写槽不延长该期限。到期、清除、取消或换图先撤下所属物品意图，原生确认输入释放后才可再次接管；不撤回已派发的游戏动作，也不替调用方重试消费。其他会话直接写保护中的物品槽时得到 `false,"input_slot_protected"`，其余槽不受影响。无参 `stop()` 仍可明确撤掉所有会话的输入。

只在当前回调的后续工作**必须**用物品时，动作会话可写：

```lua
if not context.tick.await_slot("item") then return end
local ok, reason = context.game.player.use_item(item_id)
```

也可以短时保护移动的一根轴，例如只保护爬绳的 Y 轴；其他轴和物品槽仍各自工作：

```lua
if not context.tick.await_slot("move_y") then return end
local ok, reason = context.game.player.move("up", "protected")
```

移动保护沿用物品槽的 1 秒上限、直接冲突拒绝及释放规则；重复写不续期。移动方向由原生作为一个按键组确认：只清所属保护轴，等待者要等原生确认方向变更，若另一轴同时换键可能因此延后；稳定保持另一轴不会阻止当前轴释放。

返回 `false` 后应结束本次回调，下一次回调等原生确认释放再按会话档位继续；回调不会被中途挂起，下次从 `main` 入口运行。返回 `true` 本身不占有动作槽；持有同槽保护的会话不需要等自己。超预算或异常回调不登记等待，也不提交新受保护意图。取消、期限、换图和原生释放照常推进；无关会话不暂停。会话一次等待一个槽，状态 `waiting_slot` 为 `"item"`、`"move_x"`、`"move_y"` 或 `null`。

| 状态字段 | 含义 |
| --- | --- |
| `slots.item.protected` / `slots.item.protection_releasing` | 前者为当前物品意图受保护，见同槽 `session_id`；后者为保护已撤下但原生尚未确认释放，两者不代表道具已消费 |
| `moving_x`、`moving_y` | 各轴已提交的方向意图，无则为 `nil`。`moving` 只在恰有一个轴时提供 |
| `slots.move_x`、`slots.move_y` | 各轴的方向意图 `input_action`、意图所有者 `session_id`、`protected` 和 `protection_releasing`，包括回调内可见的草稿；不表示角色已移动 |
| `slots.attack`、`slots.jump`、`slots.item`、`slots.pickup`、`slots.transaction` | 各槽的 `input_action` 和适用 ID、意图拥有者 `session_id`，以及原生 `reason/effect/dispatched` 与反馈归属 `feedback_session_id`。事务槽不表示按键保持 |
| 顶层 `input_action`、`input_skill_id/input_item_id` | 仅有一个输入槽可唯一投影时提供；决策优先读取对应槽 |
| `action`、`skill_id/item_id` | 能归属的已开始原生动作，不被新输入B覆盖；无已知动作时为nil，不用意图猜测 |
| `busy`、`phase` | 原生动作已知忙为true/running，已知闲为false/idle，否则nil/unknown；输入非空不等于busy |
| `held` | 持续保持的方向与动作语义集合，不是GUI物理键或命中结果；`drop_item` 等一次性事务不计入 |
| `reason/effect/dispatched` | 已有的最近原生输入处理反馈；不承诺逐帧解释全部准入条件。GUI 等待原生准入时可保持intent_accepted、dispatched=false；`effect="unknown"` 不表示成功或失败 |

技能诊断沿用上述同一份快照，不提供逐次施放事件历史：设置 `player.skill(id)` 的 `true` 仅表示草稿受理；`reason="native_skill_pending"` 表示原生技能请求尚在等待消费，`native_skill_rejected` 表示原生调用返回拒绝，`native_skill_admitted` 表示原生调用返回准入。拒绝的具体原因未知，不能由 `busy`、资源变化或任务计数猜测。当前 GUI tick 技能调用没有启用 helper 的方向门控；原生 pending 可在同一宿主更新内被消费，未出现 `native_skill_pending` 不代表没有等待，也不保证跨 tick 可见。保持同一意图时，先拒绝后准入是可能的；状态仅为最近反馈，Lua 档位和 CLI 采样可能错过中间状态，不能据此重建每次尝试。技能的 `dispatched=true` 可表示原生返回已知，拒绝时也可能为 true，不等于准入；`effect="unknown"` 不证明命中或未命中。

复活返回 `true` 只表示草稿受理；事务槽准入失败或派发前拒绝以归属本脚本的 `effect="rejected"` 表示明确未点击，可依原因短时重试。`dispatched=true` 只表示调用确认按钮，未观察同一角色新鲜 HP>0 前不能再次点击；`revive_already_dispatched` 表示该确认仍缺失。消费反馈前必须核对 `feedback_session_id`，不能把旧的 `dispatched` 当作本次复活成功。

回调内槽的 `input_*` 可以是刚写的草稿，原生反馈可能来自此前提交。使用 `session_id` 与 `feedback_session_id` 核对归属，并核对所需物品或技能 ID；仍不能从快照重建逐次尝试。脚本外的 `script status` 读取同一共享投影。

例如，先确认当前角色处于安全场景且没有其他输入控制者，再用以下有界探针观察。技能 ID 须换成当前角色已学会且场景允许的技能。它只设置一次意图，持续记录后续快照；观察到同一技能意图下的准入反馈就尽早撤槽，否则按观察期限撤槽。提前结束是减少输入的保守选择，不是对某次施放的认证，也不会因效果未知补发：

```lua
local function main(context)
    local p, state = context.game.player, context.state
    local skill_id = 1001004
    if not state.started then
        local before = p.status()
        if before.input_action ~= nil then error("skill_probe_input_busy") end
        local ok, reason = p.skill(skill_id)
        if not ok then error(reason or "skill_not_accepted") end
        state.started = context.tick.time
        return
    end
    local s = p.status().slots.attack
    if s.reason ~= state.reason then
        context.game.log(("reason=%s effect=%s dispatched=%s"):format(
            tostring(s.reason), tostring(s.effect), tostring(s.dispatched)))
        state.reason = s.reason
    end
    local admitted_feedback = s.input_skill_id == skill_id and s.session_id == context.tick.script_id
        and s.feedback_session_id == context.tick.script_id and s.reason == "native_skill_admitted" and s.dispatched == true
    if admitted_feedback or context.tick.time - state.started >= 1 then
        p.skill(nil)
        return "done"
    end
end
```

该例仅观察快照而不确保每次过渡可见；结束后另核对会话 `control_released` 与具体游戏事实。

`player` 不提供 `input_settled/control_released` 等内部握手字段。撤下某个槽或观察到该槽的 `input_action=nil`，都不足以证明对应持续输入已停止；脚本结束直接返回 `"done"`，由Runtime确认停止所属持续输入（持键路径包含真实释放）后发布终态，外部消费者读取会话顶层 `control_released`。按ID技能保持的是持续意图，有可读取动作锁时原生在动作结束且准入允许时继续派发；撤下移除意图和未执行派发，不制造技能实体键或技能key-up。`pending_action`已删除。A执行中放入B，当前输入为B、当前已知动作仍为A；撤下B或替换C后，只消费仍有效的输入，不在A结束后补发历史B。相同意图重复提交不重置按下边沿或原生重复节奏。方向独立保持，不为拾取/用药人工暂停；原生自行裁决哪些动作能同时发生。

各动作保持语义按本端原生能力实现，不把Lua调用频率当连发速度：

- **普通攻击/有动作锁技能**：保持后由原生消费者在真实动作结束、满足准入时继续；换档或重复同值不增加施放。GUI技能按ID直调，不依赖快捷键；首次尚未开始的普攻或明确被拒技能，在新鲜原生idle为true时按CInputSystem实际首延迟/重复间隔重试当前意图，设置不可读时不伪造重试频率。
- **无动作锁技能**：成功但没有建立可读取动作锁时，每段连续保持只派发一次；没有可靠busy→idle依据不逐帧耗蓝。GUI需要原生按键释放的蓄力/引导类别明确不支持，不伪造真保持/释放。
- **跳跃**：保持一次原生down，直到撤下才up；不新增地面轮询制造连跳。攀爬态按原版规则消费：jump+方向脱梯起跳，jump无方向被丢弃且不脱梯。需要再次按下时，先用 `jump(false)` 撤下并允许原生放键，再次调用 `jump()`。
- **拾取**：GUI复用已核实CInputSystem实际首延迟/重复间隔，原生时钟缺失时不自动重复；不加统一100ms。
- **消费物品**：共用 100ms 最小派发间隔，换物品或撤下重设不能重置间隔。原版客户端或服务端可能拒绝。宠物食品同一意图不会自动连发；继续持有其他普通物品会反复尝试，满血或满蓝也可能消耗。显式传入消费栏中的 `203xxxx` 等物品仍走普通使用路径，不是 `return_scroll` 的一次性地图确认事务，也不触发 bot 撤退策略。类别分派不保证任意物品都适用，尤其是有选择、确认或专用窗口的物品。
- **回城卷轴**：不进入恢复品重复循环。来源限定 `100030000`，物品与目标如上表。源地图、物品 ID、角色动作事实或库存任一不匹配即拒绝。请求后只等待一次结果，错误目标、库存减少但未换图或超时未知都停手且不自动重试。通用卷的库存下限属于 Agent 主控 的规划规则，原生事务不代替库存规划。

清槽、停止、取消和放键不受药品间隔限制。清空输入不停止空中运动、受击惯性或已经发生的动画；跳跃飞行/落地看物理事实。用药、拾取、技能派发以及 `action_idle=true` 均不是命中、消耗、恢复或buff生效凭据。

完成、取消、期限、角色变化、离开游戏或错误只结束对应会话；清除该会话仍拥有的方向与动作输入，确认最新原生释放后发布终态，不清后来者的有效输入。动作会话使用独立 Lua 状态并共享角色动作槽；受管观察会话同样独立，但不提供 `game.player`，不拥有动作槽，也不参与任务、补给等的输入交接。`script status` 分别在 `scripts` 和 `observers` 中列出两类会话。`script cancel --session` 和 `bridge stop` 只作用于普通动作会话；实例关闭会结束两类会话。镜像只托管只读的 `resident-map-heat`，用于站位热力与贡献奖励；用户脚本不能自行声明为受管。无法核实的奖励保持未知。换图清旧意图，稳定后的新main须根据当前[只读静态场景](#当前静态场景与跨图)重新决定；地形刷新不将旧动作输入带入新图，也不以输入变更改写已知原生动作。除[指定 NPC 的交谈、答复及不限地图的对话取消](#指定-npc-对话)外，普通控件、对话和商店开关仍由 CLI 操作；`auto_ap`、`skill_up`、`equip` 和 `shop_trade` 是窄化的原生一次性事务，不暴露通用窗口、快捷键或图形操作。

**同店买卖。** `game.player.shop_trade(op)` 的表必须只含对应字段，数字用 Lua 整数（观察值可用 `math.tointeger`）。共用 `kind`、`window_ref`（本拍 `game.shop.window.instance_ref`）、`npc_id`、`item_id`、`count`（一般为 1–1000，弹药出售见下文）。例如只在已核验的购买行上调用一次：

```lua
local ok, reason = game.player.shop_trade({kind="shop_buy", window_ref=game.shop.window.instance_ref,
    npc_id=math.tointeger(game.shop.npc_id), item_id=math.tointeger(row.item_id), count=1,
    index=math.tointeger(row.index), buy_tab_index=math.tointeger(game.shop.buy_tab_index),
    unit_price=math.tointeger(row.unit_price)})
```

`shop_buy` 仅限消费栏普通单件正价商品，行号从 0 开始。`shop_buy` 和普通 `shop_sell` 都排除 207、233 组。卖出须传 `slot` 正槽号和 `max_proceeds` 正的本笔收入上限，只能卖整格：

- `shop_sell`：消费栏、其他栏或设置栏的 301 组椅子。椅子限单件，不传装备指纹。206 组箭矢整格可卖 1–32767 支，按单价乘实际数量核对收入。
- `shop_sell_ammo_group`：只卖一整组 207 飞镖或 233 子弹。`count` 为该槽实际剩余 1–32767 枚，不是组数或满组容量。派发前核对原槽、道具号、数量与唯一收购行。`shop_quote` 是收购行 `raw_price` 对应的**整组显示价**，与 `max_proceeds` 直接比较，不乘枚数，也不是充值费用。北斗 1.12 的实际收入可能与显示价不同；调用方还须在提交前按基础价加剩余枚数的折算值核对额度，提交后按该结算额核对钱包，详见[主控清包](../tools/BOT_SUPPLY.md#新版清包与购装)。空组不卖，不执行充值。
- `shop_sell_equipment`：只卖一件，须传 `subject_fingerprint`、`dominator_slot` 负槽及 `dominator_fingerprint`，派发前同时复核待售件和身上对应装备。
- `shop_sell_incompatible`：只卖一件，须传 `subject_fingerprint`，不得传支配装备字段。派发前核实当前角色为已转职的冒险家，待售槽中的普通装备指纹一致、强化次数为 0，且原版 `reqJob` 掩码（1～31）明确排除本职业系。要求未知、通用、新手或只是暂时达不到等级和属性要求时不能据此出售。

例如，已确认 `row` 是本职业不能穿的可售普通装备后：

```lua
local ok, reason = game.player.shop_trade({kind="shop_sell_incompatible", window_ref=game.shop.window.instance_ref,
    npc_id=math.tointeger(game.shop.npc_id), item_id=math.tointeger(row.item_id), count=1,
    slot=math.tointeger(row.slot), max_proceeds=100000, subject_fingerprint=row.equipment.instance_fingerprint})
```

例如，已确认 `row` 是可售的非空飞镖或子弹组后：

```lua
local ok, reason = game.player.shop_trade({kind="shop_sell_ammo_group", window_ref=game.shop.window.instance_ref,
    npc_id=math.tointeger(game.shop.npc_id), item_id=math.tointeger(row.item_id), count=math.tointeger(row.quantity),
    slot=math.tointeger(row.slot), max_proceeds=100000})
```

`true` 只表示接受草稿，交易槽不排队。后续核对 `slots.transaction` 的本会话归属、`dispatched` 和 `shop_quote`（普通交易是单价，飞镖或子弹出售为整组金额，可为 0），以及原店、原场景下的库存与钱包变化。卖出还要确认原槽腾空且同号总量恰好减少 `count`。明确拒绝且未派发才按拒绝处理；结果不明不得重放。调用 `player.stop("owned")` 撤下已处理的事务，下一拍重新核验后才能提交下一笔。

普通动作会话可在 `main(context)` 中调用 `game.attack_terrain(skill_id, object_id, direction [, far_x])`。它询问当前角色位置与当前场景活动对象之间的有向原版弹道：`true` 表示通畅，`false` 表示地形截断，`nil` 表示该分支、对象或几何不可核验，或多个候选弹道的结果不一致。两个 ID 均为 uint32，只有带 `far_x` 的普攻可以传技能号 0，对象号必须为正。方向只接受 `"left"` / `"right"`。同一会话每拍最多核对 12 条射线；弓弩技能的两个起点占两条，预算用完则返回 `nil`。

- 普攻投射如 `game.attack_terrain(0, mob.object_id, "right", 200)`，每次预留三条射线。火枪远端固定为 200，弓弩和拳套按对应被动等级计算。仍须核对实装、弹药和近身挥击条件，查询本身不出手。
- 魔法弹 `2001004` 和圣箭术 `2301005` 使用普通角色原点，不传 `far_x`，例如 `game.attack_terrain(2301005, mob.object_id, "left")`。
- 双弹射击 `5001003` 要求接地、枪械动作匹配，按当前等级的 `resource.range` 传入远端（215 至 350，步长 15），如一级 `game.attack_terrain(5001003, mob.object_id, "right", 215)`。三个近端候选共占三条射线；调用方另行核实技能等级和子弹。
- V17 [已核验弓、弩和拳套](V17_SKILL_RANGE_RESEARCH.md#精确装备的近端候选)的箭技 `3001004` / `3001005`、箭扫射 `3111006`（仅弓）或双飞斩 `4001344` 必须传入调用方按已核验的当前技能和被动等级算出的远端。例如 `game.attack_terrain(3111006, mob.object_id, "right", 420)` 查询远程箭 Lv8 对应的场景；它不代查被动等级。`far_x` 必须为正整数且属于该武器的可用远端值，并要求当前武器动作形象匹配、角色接地。射线取当前原点和脚下落点，行走中、攻击后均可查询，不按 `move_action` 判断施法时机。

该查询不模拟未来站位、不派发输入，也不证明目标被原版选中、施法准入或实际命中。

普通动作会话可用 `game.heat_sample(key, object_id)` 为受管热力图提供一次站位打法注记。`key` 使用热力图库对当前角色、打法和地形生成的条件键；`object_id` 是当前选中目标的正 uint32，不选目标时省略。注记不提交任何输入，也不证明击杀；动作会话停止发布、退出、换图或注记超过 250 毫秒后失效。若某个目标只被选择一拍，观察会话会当帧读到该注记；未提供打法的有效采样独立归档。调用示例和完整行为见[热力图说明](../bot/README.md#动态狩猎热力图)。

回城卷轴调用方必须在提交前完成停手与白名单匹配，并把源场景代次保存到会话状态；以下只展示最小调用边界，生产状态机见 [卷轴路段](../bot/lib/navigation/scroll.lua)：

```lua
local function main(context)
    local state = context.state
    if not state.stopped then
        context.game.player.stop()
        state.stopped = true
        return
    end
    if not state.requested then
        assert(context.game.world.map_id == 100030000)
        local character, status = context.game.character, context.game.player.status()
        assert(character.on_ground == true and character.action_idle == true and character.attacking ~= true)
        assert(#status.held == 0 and status.busy == false and status.blocked_reason == nil)
        -- Native admission still waits for real release, beyond this semantic snapshot.
        local ok, reason = context.game.player.return_scroll(2030004)
        if not ok and reason == "input_busy" then return end
        if not ok then error(reason or "return_scroll_rejected") end
        state.requested = true
        state.scene_generation = context.game.world.scene_generation
        return
    end
    if context.game.world.scene_generation ~= state.scene_generation then
        assert(context.game.world.map_id == 100000000)
        return "done"
    end
end
```

`context.game.player.auto_ap()` 直接调用经整包哈希和入口指纹校验的客户端原版自动分配流程。它不打开属性窗口，不发送 `S` 键，不依赖焦点、坐标或图形点击；Runtime 自动绑定发起时的实例、角色、场景和原生上下文，身份变化时拒绝。原版确认 modal 仍由经布局核验的原生对象处理。请求被派发后，策略必须观察同一角色四项基础属性的非负增量足以覆盖请求前全部 AP；同期升级可以让角色仍保留新 AP。结果不明时不得重试。

`context.game.player.skill_up(skill_id)` 每次只申请1点。原生端复用 CLI `skill-up` 的同一套职业白名单、技能组成员、资源等级、四转 master level、前置、当前 SP、客户端 gate 和分阶累计上限校验；外部 CLI 在活动脚本期间仍保持 `input_busy`，不会与常驻动作槽并发。常驻请求以同角色、同职业、目标技能基础等级恰好增加1作为成功证据；请求期间若升级同时奖励 SP，不要求旧快照满足严格 `SP-1`。未确认请求在原生 fence 中保持防重放，脚本停止或重启也不会自动提交同一点。

`context.game.player.equip(object_ref, destination_slot)` 的 `true` 只表示动作草稿受理；对应会话的 `player.status().slots.transaction.dispatched=true` 也只表示原版移动请求已调用一次。策略必须等待新的 `game.inventory`，确认源槽不再持有旧 object_ref，且目标负槽出现相同 `instance_fingerprint`；地图或场景代次变化不改变已派发换装的确认，发送后结果未知时不得重放。非普通装备、过期引用、同场景源槽变化、多兼容槽、目标槽不匹配、角色动作忙或原版背包门禁关闭均 fail closed。

```lua
local function main(context)
    local state, player, owner = context.state, context.game.player, context.tick.script_id
    if not state.stopped then
        player.stop()
        state.stopped = true
        return
    end
    if not state.requested then
        local ok, reason = player.auto_ap()
        if not ok and reason == "input_busy" then return end
        if not ok then error(reason or "auto_ap_rejected") end
        state.requested = true
        return
    end
    local status = player.status().slots.transaction
    if status.feedback_session_id == owner and status.dispatched then return "done" end
    if status.session_id ~= owner or status.input_action ~= "auto_ap" then
        error(status.feedback_session_id == owner and status.reason or "auto_ap_not_dispatched")
    end
end
```

### 指定 NPC 对话

交谈和答复只接受以下 NPC 模板整数。只能答复本会话打开的对话。所有动作都不接受坐标、菜单项或按钮编号。

- 废都：`npc_talk`、`next` 和 `yes` 适用于废弃都市 `103000000` 的拉克里斯 `9020000`、第一至第五关 `103000800`～`103000804` 的克鲁特 `9020001`、奖励图 `103000805` 和退场图 `103000890` 的内拉 `9020002`。
- 时空裂缝只允许 `npc_talk` 和 `next`，地图不符或未知返回 `false,"npc_scene_mismatch"`，不接受 `yes`。报名图 `221024500` 的警示 `2040034` 只答复错误确认页，不代选菜单。第一至第五、七至九关主图 `922010100`～`922010500`、`922010700`～`922010900` 各只接受本关气球（模板号为 `2040035` 加关号），`next` 对应确认（控件 1）或下一步（8193）。领奖图 `922011100` 的 `2040035` 和退场图 `922010000` 的 `2040047` 只答复下一步。旧式报名和首领交证成功直接换图；不要补点。分房、数字箱和限时奖励图不开放交谈。

1. 先调用 `player.stop("owned")`，等按键释放、角色动作空闲，再提交一次 `player.npc_talk(id)`。原生端要求本图只有一个匹配对象且在视口内，没有对话或商店占用。可以挂绳，不要求接地或距 NPC 在 200 像素内。
2. 开窗和回复分别占用 `transaction` 槽。`false,"input_busy"` 表示尚未受理；`true` 只表示本拍草稿受理。后续按 `player.status().slots.transaction` 核对本会话 `feedback_session_id`。`effect="rejected"` 且未派发时读取 `reason`；`dispatched=true` 还须核对 `session_id`、`input_action`。拿到回执后用 `player.stop("owned")` 撤槽，再另拍提交下一步。对话期间 tick 继续运行。
3. 按 `game.dialog.dialog_open`、`npc_id`、`focused_talk_dialog_open`、`dialog_address` 和 `focused_window.address` 确认当前页；`table.concat(game.dialog.lines, "")` 合并正文。核实内容后才提交一次 `player.npc_reply(id, action)`。`next` 仅匹配类型 0 的下一步或确认按钮，`yes` 仅匹配类型 1 的是按钮。按下前复核页面、焦点和按钮；派发前取消不会按下，已按下则仍向原窗口松开。未确认换页时不要重发。
4. 实际结果看换图、换页或关页。关页时 `dialog_open` 可能是 `nil`；还要确认 `focused_talk_dialog_open`、`registered_talk_dialog_open` 都为 `false`，且 `script_dialog_open` 不为真。**派发不证明过关或领奖，结果不明时不要重试。**

**蓝气球检查箱子**：有效检查只播放特效，不弹窗。交谈前记下 `game.scene.party_events`；核对派发回执后，看同一场景的 `wrong` 是否增加（答错）或 `clear` 是否从 `false` 变为 `true`（过关）。原生端确认本次未开窗且派发后出现上述变化，就结束这次交谈的等待。已有特效不算新结果；若弹出说明页，仍按上面的确认步骤处理。

**只结束对话**：在提交当拍读取 `local d = context.game.dialog`，确认是要结束的窗口后调用 `player.npc_reply(math.tointeger(d.npc_id), "close", d.dialog_address)`。可结束其他会话或手动打开的对话，不限地图和 NPC。未读取当前对话、NPC 或地址不匹配时返回 `false,"npc_page_mismatch"`。

`close` 只点当前聚焦 `CUITalk` 的唯一结束按钮（控件 2）。结束按钮中心必须在对话框内，且不命中其他按钮或菜单项；选项编号 2 不代表结束按钮。无论是提示页、菜单还是确认页，关窗都不依赖正文、`click_validation` 或远控输入。`next` 和 `yes` 仍按各自的回复规则处理。

原生桥在移动光标和按下前复核当前 NPC、对话地址、焦点、页面类型和控件布局。多窗叠放或未登记的对话都以实际聚焦窗口为准；焦点或目标变化时不沿用旧点击。已按下时仍向原窗口松开。关闭顶层后要重新读取露出的窗口，不能沿用上一层的参数。

按上述 `transaction` 回执流程撤槽并观察关页。**只有 `close`** 在确认原页仍未关闭时可另拍有限重试；新窗口、换页或无法确认时停止本次重试。不要据此重发领取或答复。

### 丢出物品

角色落地停稳、动作空闲且 `game.character.drop_gate_open == true` 时，从本端 `context.game.inventory.items` 选定带 `drop_ref` 的 `item`，只提交一次：

```lua
local ok, reason = context.game.player.drop_item(item.drop_ref, 1)
```

`drop_gate_open` 是丢物和换装共用的原版背包状态预检，独立于 `action_idle`。为 `false`（忙）或 `nil`（未知）时先等，期间不占事务槽。原生派发前会再读一次，若已关闭或读不到则拒绝，不调用会弹出提示框的检查。丢物分别返回 `drop_native_gate_closed`、`drop_gate_unavailable`，换装分别返回 `equip_native_gate_closed`、`equip_gate_unavailable`。通过预检仍须通过原版判断及物品限制。

原版检查进入弹窗等嵌套处理时，`native_input_held` 不是拒绝。保留原事务等待回执；若检查返回时已经跨帧、意图未变且还没调用移动物品，丢物返回 `drop_gate_interrupted`，换装返回 `equip_gate_interrupted`（均为 `effect="rejected"`、`dispatched=false`）。只有确认本会话的这类拒绝后才可撤槽、重新读取当拍背包再决定。已撤销、已替换或已派发的请求不会补写拒绝。

原样传入**同一拍**读取的引用，不跨拍缓存。`count` 必须是 Lua 整数。事务槽已占用时返回 `false, "input_busy"`。派发前重新核对客户端实例、本次运行、角色、场景、背包栏和槽位、物品号、数量及栈对象。即使同槽换成同号同量的另一栈，旧引用也失效。

仅支持普通药食、材料和组队凭证。装备、商城物品、弹药、静态资料无法核实或已知受限（如标有 `cash`、`quest`、`tradeBlock`、`accountSharable`）的物品均拒绝。`pquest` 本身不等于 `quest`。静态检查无法排除物品实例或服务端的额外限制。

`ok=true` 只表示本拍草稿受理。派发前取消不会丢出。后续读取 `player.status().slots.transaction`，先确认 `feedback_session_id` 属于本会话。`effect="rejected"` 且 `dispatched=false` 时读 `reason`；若在准入时被拒绝，`input_action` 和 `session_id` 可能为空。确认派发还须核对 `input_action="drop_item"` 和本会话 `session_id`。`dispatched=true` 只表示调用了一次原版物品移动请求。**结果未确认时不要补丢。**

同一客户端未观察到该角色该物品总量减少或原地出现新的同号掉落前，后续丢物会被拒绝（`drop_confirmation_pending`）。停止或重开脚本不清除这项保护。交接时还应核实其他物品不变，双方看到同一件新落地物；接收方须自行拾取，并确认背包中该物品总量恰好增加指定数量，才算交接完成。

## 策略参数与静态场景

运行参数用紧邻策略源码的 `@option` 注释声明。支持 `int`、`number`、`string`、`boolean` 四种类型；未标 `opt`、也没有 `default` 的非布尔参数必填。布尔参数始终可省略：未显式声明 `default` 时默认 `true`，显式 `default=false` 可覆盖该默认值。可选修饰符为 `default=值`、数值型 `min=值` / `max=值` 和 `choices=值1|值2`。默认值、正向布尔 flag 和显式值按声明校验；`--no-flag` 作为无值负向开关直接传入 `false`，不参与 `choices` 校验。

```lua
-- @option[type=int,min=1] mob_id 目标怪物模板ID
-- @option[type=boolean] observe_only 仅观察；省略时默认true
-- @option[type=boolean,default=false] attack_enabled 默认关闭攻击
local function main(context)
    if not context.game.world.ready then return end
    game.log("map=" .. tostring(context.scene.map_id)
        .. ", mob=" .. tostring(context.options.mob_id)
        .. ", observe_only=" .. tostring(context.options.observe_only)
        .. ", attack_enabled=" .. tostring(context.options.attack_enabled))
    return "done"
end
```

CLI 参数名把 Lua 下划线转为连字符，例如 `mob_id` 使用 `--mob-id 1001001`。布尔选项可用裸 `--flag` 与 `--no-flag` 分别传入 `true`、`false`，也可显式写成 `--flag true|false`。省略布尔选项时，`context.options` 收到声明的默认值；未显式声明时收到 `true`，`default=false` 时收到 `false`。`choices` 校验默认值、正向 flag 和显式值；`--no-flag` 不会因 `choices` 未列出 `false` 而拒绝。其他可选参数仅在实际提供或声明默认值时出现在 `context.options` 中。`script describe FILE` 根据注释输出每项参数的类型、必填状态、有效默认值、范围、候选值和调用用法。

CLI 提供的初始场景身份不能作为普通 `@option` 覆盖；核验后，当前身份及地形由原生维护，跨图规则见[当前静态场景与跨图](#当前静态场景与跨图)。`footholds` 中 `x1 == x2` 的条目是竖直墙段（`y1/y2` 为上下端），其余为水平或倾斜地面，`prev/next` 保留原始连接。策略先检查 `terrain.status` 再使用几何；动态 HP、位置、技能和库存等事实仍从当前 `context.game` 独立只读领域读取。

初始化与后续宿主更新均由原生 tick 引擎核对身份及场景。初始化或初始身份核验失败时不进入 `main`；稳定场景的静态资料不可用则仍进入 `main` 并明确返回该状态，策略在动作前检查当前领域的就绪、角色、场景及所需地形事实。调用方已有的预计算 `context.route` 可保留，没有路线不自动生成；当前普通 CLI 入口不查询也不注入路线，只有显式注入的调用方才能提供腿序列，策略自行管理路线缓存与重新规划。

## 示例与实现入口

从 [tick-held-skill.lua](<../shared/scripts/examples/tick-held-skill.lua>) 学习只设置一次技能、保持后撤下并由Runtime确认停止所属持续输入，再用 [tick-jump-attack.lua](<../shared/scripts/examples/tick-jump-attack.lua>) 学习按真实速度起跳、撤下攻击保持及落地确认；运行命令见 [共享脚本README](<../shared/scripts/README.md#示例examples>)。例子按真实事实推进，不以动作接纳代替游戏效果。

实现入口：[TickRuntime.cpp](../shared/lua-runtime/TickRuntime.cpp)、[GUI桥](../beidou-ijl15/ezorsia/AgentBridge.cpp)。领域与预算、状态机和停止语义以本页为准。
