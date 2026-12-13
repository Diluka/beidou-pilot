# 伴游机器人 Lua 包

> 目录结构（2026-12-04 起）：新执行框架入口是 `agent_main.lua` 与 `agent_*.lua`，执行体与协议在 `lib/agent/`、`lib/movement/`、`lib/combat/`；共享原语仍在 `lib/`（terrain、world、io、move、target、shortcut、hunt_range、skill_range 等）。旧行为主控、业务会话、旧模块、旧测试与插件清单位于 `legacy/`：入口是 `legacy/main.lua`，模块 `legacy.lib.x` 对应 `legacy/lib/x.lua`，清单是 `legacy/plugins.conf`。本文其余部分描述旧行为包，其中 `legacy/main.lua`/`legacy/survival.lua` 等入口与 `legacy.lib.*` 模块均位于 `legacy/` 下。

该目录的公共 tick 脚本随同一源码提交构建到客户端镜像的 `/opt/beidou-pilot/bot`。角色临时脚本位于 `/work/scripts`，仅在显式指定路径时执行。`lib.io`、`legacy.lib.state`、`lib.world` 与 `legacy/main.lua` 提供指令邮箱、状态/事件发布、基础世界投影和动态主流程；`legacy/survival.lua` 通过唯一直接依赖 `legacy.lib.survival` 提供独立 HP/MP 生存会话。`lib.terrain` 提供只读地形构图、平台定位与 A* 路径规划。`lib.move`、`legacy.lib.follow`、`legacy.lib.idle`、`legacy.lib.refuge`、`legacy.lib.combat`、`legacy.lib.sustain`、`legacy.lib.return_scroll` 与 `legacy.lib.loot` 实现其各自当前覆盖的行为；具体限制以模块和离线/真实场景验收为准。机器人从 `/work/bot` 读取配置与命令，并写状态、事件和回执。

`legacy/main.lua` 按 tick API 定义动态入口，`legacy/survival.lua` 定义全局 `main(context)` 并且只直接 `require("legacy.lib.survival")`，供 Runtime/CLI 识别独立生存会话。tick 加载器会在内部编译并包装入口，因此不需要、也不应从用户脚本返回一个模块表。两个入口都不会在顶层调用 `game` 或 `player`。

新版 Bot 首次启动前，必须在角色的 `bot/config.conf` 指定一个[四转目标](#新版职业模块)，例如 `target_job=112`（英雄）。没有默认路线。

## 新框架的游戏聊天指令

新版主控运行时可直接私聊机器人，或在队聊发送指令。每个收到消息的机器人独立处理，**只私聊回复发件人**。从 `#帮助` 查看当前可用指令；[全局别名](../workbenches/README.md#全局游戏聊天指令别名) 在下一批消息生效。

没有 Lua 脚本接收时，原版游戏仍正常显示聊天，但机器人不会回复或执行，也不会等主控启动后补做。旧行为包仅供参考，不提供备用聊天入口。已受理的异步服务回信仍可送达。

| 聊天示例 | 结果 |
| --- | --- |
| `#位置`、`#状态`、`#技能` | 查看地图、当前活动、角色读数或已学技能；不改变目标。私聊短问句如“在哪”也能查询位置。 |
| `#跟随`、`#跟随 小明` | 不带名字就跟随发令者，带名字只跟随指定角色。异图时先找人，靠近后仍会继续跟随。英文为 `#follow`。 |
| `#打猎`、`#停止` | 开始当前地图的持续狩猎，或撤销当前活动回到待机。回复受理不代表已经打到怪。 |
| `#复活` | 和角色状态管理共用普通复活；确认同角色恢复才回复成功。 |
| `#补给` | 需要常驻主控与商店资料；由补给服务另行回传结果。 |
| `#任务` | 只查询任务列表；带 ID 或名称时提示用法，不会启动任务脚本或中断当前动作。 |
| `#频道 2` | 提交切换到显示频道 2 的请求；取值 1～20。 |

新版不再单设召唤指令。比如小明要机器人来自己身边，发 `#跟随` 即可；要它改跟小红，发 `#跟随 小红`。机器人仍向小明回信。发 `#停止` 可结束跟随。只走同频道普通门户，不自动换频道、付费传送或使用回城卷。找不到人或走不通时停止并告知发令者。

`#状态` 显示跟随对象；`tools/botctl targets dev/NAME` 的 `follow` 记录目标、阶段和停止原因。宿主可用 `tools/botctl send dev/NAME --kind follow --target 小明`，必须显式给出角色名。详见[持续跟随](../docs/BOT_EXECUTION_MODEL.md#持续跟随)。

## 新框架的角色维护与补给

常驻服和隔离开发服的新版默认无限期主控使用 `lib.equipment`、`lib.care`、`lib.supply` 和 `lib.navigation`，独立检查需求并串行推进当前目标。**无宠时会核对整套预算并消费游戏点券；已有宠物只核对激活和续穿已有套装，不追加购买。** 同版服务共用 Bot 选店资料。开店后由同一主控逐笔清包和购买普通物资，成交核实后才继续。开关店、定向购装、逐组充值与买组、宠物窗口和脚本中心仍在放键后交接。遇到意外探索说明页，自动结束并继续原目标。具体运行界限见[新执行模型](../docs/BOT_EXECUTION_MODEL.md#常驻维护与跨图导航)。

**普通装备默认自动换装，到店默认按保护规则清包；不默认买装备。** 装备、消费、其他栏中某栏至多剩三格且有可出售物品时，即使不缺药也能发起补给。清包不按回收价挑选，允许零价成交。`resident_equipment_enabled=0` 关闭普通自动换装和装备买卖，不影响非装备清包。查看 `maintenance` 的 `equipment`、`protected_equipment`、`equip_free`、`consume_free`、`etc_free`、`cleanup_candidates`、`commerce_error`，以及 `agent/equipment`、`agent/trade` 事件。购装授权与清包上限见[新版清包与购装](../tools/BOT_SUPPLY.md#新版清包与购装)。

## 新版角色状态管理

新版主控默认开启 `condition`，配置 `resident_condition_enabled=0` 后重启可关闭自动处理。手动 `quick revive` 仍可用；主控已在复活时共用同一笔结果。只在同角色 HP 回正、地图和位置有效时确认复活。原本待机就继续待机。死亡时仍在执行的狩猎可在恢复后重建，常驻主控能经普通门户返程，不为此付费传送或使用回城卷；生命未超过原下限、无路、被停止或已被替换时不恢复。一次性移动、攻击不重放。

生命低于 60%、法力低于 30% 时，按当前缺口选背包已有的纯恢复品。增益按已学等级读取，区分防御、战斗与收益；已有属性逐项不降且至少一项变好才施放。施放技能会短暂停下移动和攻击。用药核对库存与实际恢复，技能核对实际增益。`state.json` 的 `condition` 和 `agent/condition` 事件分别显示最近状态和动作结果。适用范围见[执行模型](../docs/BOT_EXECUTION_MODEL.md#角色状态管理)。

背包已有的常见掉落增益药和技能一起比较，同等效果优先技能，不为增益单独拾取或采购。万能疗伤药只解中毒、黑暗、封印、诅咒、虚弱和减速，不施放解异常技能。喂宠和角色用药不会同时占用物品槽。

## 新框架野图待机

默认 Bot 在同一场景连续空闲 **5 秒** 后自动寻找待机位置。启动时没有任务、任务结束或 `quick idle` 停止后都会开始计时。需要更长的停留时间，可在角色 `bot/config.conf` 设置 `idle_refuge_delay=15`（秒）；设为 `0` 关闭。再次停止会撤销避险移动并重新计时，新任务可随时抢占。

脚下平台已安全就原地待机，否则先找可达的安全平台，再考虑有顶部出口、距端点、平台交点和怪物足够远的绳内点（`idle_rope_clearance`，默认 50 像素）。无怪且无刷点、观察不足或没有可用位置时放键等待，不主动攻击或跨图。查看 `agent/idle/refuge` 事件了解选点和复核结果。这里的安全只指降低普通地面怪的接触风险，详见[执行模型](../docs/BOT_EXECUTION_MODEL.md#野图待机)。

## 新框架全图狩猎

Web「战斗 → 全图狩猎」与「狩猎」共用当前地图的持续任务。可多选主攻类型，或用 `quick hunt --mob-ids 100101` 主攻蓝蜗牛。新刷出的同类自动纳入，没有时等待或探路。只为主攻类型转场，不禁止清理挡路怪或群攻顺带打到其它怪。区域连续和区域锁定也支持类型偏好，但不改变原有范围和结束条件。

单攻、群攻各可指定一项，缺少其中一项仍可狩猎；两栏都留空才自动选择。例：`workbenches/workbench dev/NAME quick hunt --skill-id 2001005 --area-skill-id 2111002`。群攻只按本拍能覆盖的实际对象数切换，不为增加覆盖数主动走入怪堆。双飞斩和魔法双击仍是单攻。下方冻结的旧版配置不参与选择。

全图狩猎优先接着打同台前方的怪，换场同时比较怪数、路程、换层和折返。转场和寻找站位时都能顺路清障。弓手和弩手按需加载同一套技巧：单怪贴身就持续给原攻击意图，拉开后优先接射同一只，多怪再评估站位。弓用弓矢，弩用弩矢。只有已核验拳套的双飞斩尝试同台初升跳镖，不能把导航跳跃转为战斗跳跃。

飞行怪按可达的攻击站位参与选场，不需要脚下有平台。只使用本端怪物动作确认的 `can_fly`，不按地图、模板编号或短时离地猜测。战斗和沿途防御都要在出手前核验本拍受击框与技能条件，不会为了抓住一个飞行目标而打断跳跃、爬绳或过门。

在已入图并启用新框架的开发角色上运行 `workbenches/workbench dev/NAME quick hunt`，用 `tools/botctl targets dev/NAME` 对照 `hunt.request_id`、`phase`、`version`、`reason` 和 `attacks`，用 `workbenches/workbench dev/NAME quick idle` 停止。`accepted` 只表示受理。默认转场沿途防御、自动选技，HP 不高于 30% 停止；自动恢复不降低狩猎安全线。详见[指挥与反馈](../docs/BOT_EXECUTION_MODEL.md#持续狩猎)。下方旧行为狩猎配置不控制新框架。

### 单角色狩猎分析

新版主控在全图 Hunt 期间自动采样，独立于组队、协调和网页。选中工作台后展开「狩猎分析」，或用 `tools/hunt-stats dev/NAME` 查看本轮与近期历史。按有效区间比较经验、阶段、移动和平台分布，不将怪物消失当作击杀。详见[采样和统计口径](../docs/HUNT_ANALYSIS.md)。

### 同图分区狩猎

[Web 工作台](../web/README.md#协调器) 启动后自动分别协调常驻服和开发服，不需要预设工作台或队伍。不使用 Web 时也可单独运行 `tools/botfleet run dev`。像平时一样在游戏中组队，让角色各自启动新版 `quick hunt`；也可以先开猎再组队。服务自动找到同队、同图、相互可见的 2～6 个本地狩猎角色。不同队伍互不合并，真人和未开猎队友不占分区。`tools/botfleet plan dev` 只读预览，`tools/botfleet status dev` 查看各队各图是否已进入 `steady`。详见[启动和升级](../docs/BOT_COORDINATION_SERVICE.md#31-操作者入口)。

主区无缝相接；本区没有合适目标才从本区补打切线另一侧最多 20 像素的怪。站位、清障和探路不扩大范围，路径允许借道，群攻可能波及邻区。离队、换队、解散、停止服务或租约失效时，仍有效的狩猎恢复独立选场。参与者变化后自动重新分区。`quick idle` 单独叫停一人；要始终独立，在该角色 `bot/config.conf` 写 `coordination=off` 后重启主控。旧版 `domain_channel` 不参与此流程。

## 模块接口

| 模块 | 函数签名 |
| --- | --- |
| `lib.terrain` | `build(navigation)`、`platform_at(graph, x, y, tolerance)`、`plan(graph, from_index, to_index, options)`、`arrivals(graph, options)`（返回按起点估算各平台落点耗时的函数） |
| `lib.agent.hunt_handler` | `start(goal)`、`update(goal, env)`、`on_result(goal, task, result)`；只发指令，不操作输入。 |
| `lib.hunt.fields` | `scan(graph, world, shot, options)` 比较现场怪群；`refresh` 复核当前区域，`scout` 只按静态刷怪点探路。 |
| `lib.move` | `new(graph)`、`set_path(mover, edges)`、`step(mover, ctx, world)`、`stop(mover)` |
| `legacy.lib.follow` | `update(ctx, world)` |
| `lib.target` | `selector(target)`、`step(ctx, world, navigation, kind, name, ensure_mover)` |
| `legacy.lib.combat` | `select(world, options)`、`step(ctx, world, mob, mover, options)`；`options.defensive=true` 禁止靠近、跨平台追击和无进展换位 |
| `lib.skill_range` | `resolve(request)`；基于原版 V17 证据返回只读攻击效果，不派发动作 |
| `lib.combat.skills` | `choose(character, inventory, requested, options)`；快捷战斗和 Web 选项共用。原生桥按已学等级从本机 IMG 提供名称和 `resource`，Lua 比较可用单体技能的攻击系数，缺失必要数值时拒绝该技能。 |
| `legacy.lib.idle` | `step(ctx, world, graph, ensure_mover)` |
| `legacy.lib.refuge` | `find(ctx, world, graph, options)` |
| `legacy.lib.sustain` | `step(ctx, world)` |
| `legacy.lib.survival` | `step(context)`；只投影 HP/MP、背包和补给交接所需的当前地图身份 |
| `legacy.lib.survival_signal` | `publish(root, session_id, map_id, writer_id)`、`consume(root, session_id, map_id)` |
| `legacy.lib.action_client` | `request(context, plugin_id, slot, op, fields)`、`enabled(context, bot_root)`；生成 request_id 并发布 `action.request` |
| `legacy.lib.action_executor` | `consumer(context, event)`、`flush(context)`；主控侧校验租约并在 tick 收尾执行 `action.request` |
| `legacy.lib.growth_action` | `submit(context, worker, slot, op, fields, native)`；养成事务的代理门禁与本地回退 |
| `legacy.lib.controller_state` | `snapshot(state, mode, scene_generation)`；主控动作状态与目标事实（mode 仅内部判优先级，不进入事实；R1a/R1e/R2） |
| `legacy.lib.supply_controller` | `check_supply(context, world)`、`retreat_observed(world)`、`retreat_record(facts)`、`command_gate(command_kind, retreat, supply_requested, retreat_observed, check_supply)`、`supply_busy(quick_move, retreat)`、`map_binding_guard(supply_guard, hunt_map, safe_map, map_id, scoped_supply)`、`retreat_failure_record(retreat, reason, map_id, session_id)`；主控补给状态机的判定与状态构造，动作/事件/交接仍由主控派发（R4 前置） |
| `legacy.lib.supply_plan` | `read(root)`；统一读取 `plan.conf`，返回 `text`、`hunt_map`、`safe_map`、`safe_map_count`、`retreat_route`、`route`（R4 机械切片 A） |
| `legacy.lib.workflow_window` | `read(root, instance_id, controller_id, character_id)`、`parked(retreat)`、`select(marker, world, growth_sessions, now)`、`workflow_facts(memory, workflow_hold)`、`claim(marker, character_id, scene_generation, survival_session_id, behavior_sessions, growth_sessions, now)`；workflow 输入窗口读取、到达停驻判定、补给装备窗口选择、controller_context 成长窗口事实投影与 `bot.workflow_yield` claim 构造（R4 机械切片 C） |
| `legacy.lib.supply_retreat` | `manual_scene_changed(retreat, retreat_observed, world, character)`、`can_observe(retreat_observed, world, goal, scroll, terrain_status)`、`scroll_outcome(status, reason, world_map_id, goal, generation, source_generation)`、`travel_outcome(status, reason, world_map_id, goal)`、`failure_branch(retreat, retreat_observed, terrain_ready, defer_idle_refuge)`、`shelter_status(status, reason)`；撤退执行状态机的纯决策分类，动作/事件/交接与状态赋值仍由主控派发（R4 机械切片 B） |
| `legacy.lib.command_facts` | `publish_event(context, command, now)`、`publish_state(context, memory, behavior)`、`behavior_for(command)`；应用成功的命令事件、持久命令状态投影与行为命令映射（T4.3 R2 切片 6） |
| `legacy.lib.domain_channel` | `poll(context)`、`publish(context, envelope)`；域协调器接口预留的跨 bot 槽位通道与 `domain.assignment` 输入契约（T6，默认关闭） |
| `legacy.lib.return_scroll` | `match(world, target_map, inventory, now)`、`step(state, context, world, now)` |
| `legacy.lib.scheduler` | `new()`、`run(scheduler, name, now, interval, active_interval, step)` |
| `legacy.lib.equipment` | `step(ctx, world)`、`state(store)`、`approve(store, fingerprint)`、`approved_items(store)`、`mark_sold(store, fingerprint)` |
| `legacy.lib.ap_guard` | `step(ctx, world)` |
| `legacy.lib.skill_allocator` | `step(ctx, world)` |
| `skill_templates` | 纯 Lua 表：12 条冒险家一至四转默认路线、阶段预算与有序绝对等级目标 |
| `legacy.lib.loot` | `select(world, options)`、`step(ctx, world, drop, mover)` |
| `lib.io` | `poll(ctx, now)`、`publish(ctx, world, now, mode)`、`event(ctx, kind, data)`、`encode(value)`、`array(items)`（保留空数组与缺失字段的区别） |
| `lib.config` | `read(path)`、`read_values(root)`、`flag(root, key, default)`、`root(context)`；集中解析 `config.conf`/`checkpoint.conf` 等行式 `key=value` 配置，缓存时机仍由各调用点持有 |
| `legacy.lib.state` | `new()`、`apply(state, command)`、`transition(state, mode, reason)` |
| `lib.receipts` | `offer(ctx, receipt)`、`pending(ctx)`、`drain(ctx)`、`restore(ctx, receipts)` |
| `legacy.lib.intake` | `enabled(ctx)`、`eligible(ctx, command)`、`submit(ctx, command)`、`step(ctx)`、`admit(ctx, command, character)`、`settle(ctx, command)`、`complete(ctx, command)`、`ack(ctx, command, ok, reason)`、`finish_delayed(ctx, request, ok, reason)` |
| `lib.world` | `observe(ctx)` |

未实现的行为模块按签名返回 `nil, "not_implemented"`、`false, "not_implemented"` 或 `"failed", "not_implemented"`。terrain 的 `build`、`platform_at` 和 `plan` 已实现；接口及数据结构契约以 [`docs/PHASE1.md`](../docs/PHASE1.md) 为准，terrain 与邮箱/状态/世界行为均有离线用例覆盖。

## 公共插件主机

镜像公共包包含 `plugins.conf` 与 `bot/legacy/plugins/<id>/main.lua`；主控启动后由 `lib/plugin_host.lua` 读取清单、读取插件入口源码，并通过 Runtime 的 `context.plugins.start` 拉起独立 tick 会话。新增插件只需要添加目录并在公共清单加一行，不需要改主控或其他插件。

- 清单字段：`plugin.<id>.enabled=0|1`、`role=survival|behavior|growth`、`kind`（behavior/growth 必填）、`entry`（镜像包内相对路径）、`order`（正整数，越小越先）、`interval_ms`（普通插件保留；当前只解析校验，不参与调度消费）。声明 `role` 的条目是会话条目，必须同时给出 `entry` 与 `order`；普通插件不声明 `role/kind/entry/order`。未知键、非法值或缺必填使整份清单无效。
- 会话条目：8 个现有会话（survival、idle/navigate/follow/hunt、equipment/ap/sp）按 role/kind 声明，由主控插件主机按清单 `order` 启动与监督。legacy 启动路径与清单字段已随 R3/R5 删除，清单只声明插件主机启动的会话与插件。会话 id 为 32 位十六进制（原生取消协议要求），主机发布 `bot.sessions` 共享事实供主控发现；`done`/`supply_handoff` 正常结束不重启，其余故障退避重启。普通插件使用 `bot/legacy/plugins/<id>/main.lua` 由同一主机启动；默认启用 `plugin.growth_admission` 插件会话，负责成长窗口选择并发布 `bot.growth_lane` 事实，主控只观察让行。旧 `legacy=1` 写法不再被识别，会作为未知键让整份清单无效。
- 入口：`bot/legacy/plugins/<id>/main.lua` 定义 `main(context)`，用 `legacy.lib.plugin.run(context, spec)` 接入生命周期（`describe/load/tick/on_event/on_preempt/on_resume`，缺省回调跳过）。`spec.events` 内的主题才进入 `on_event`；`plugin.preempt`、`plugin.resume` 保留给准入钩子。回调抛错由 Runtime 结束会话，主机按故障处理。
- 主机：主控在世界观察后调用 `legacy.lib.plugin_host.step(context)`，session id 为 32 位十六进制（原生取消协议要求），每 tick 用 `context.tick.session_status` 检查。会话结束且已放键时，`return_value=done` 或 `return_reason=supply_handoff` 视为预期退出，发 `plugin.done` 且不重启；其余发 `plugin.fault`，按 1s/2s/4s 退避重启；超过 3 次重启发布 `plugin.disabled` 并停止。源文件缺失或清单非法发布 `plugin.invalid`，同样退避后禁用；输入未释放时先等待。
- 兼容：未注入 `plugin_root` 或 Runtime 没有 `context.plugins` 时插件主机 no-op；主控据此进入“无托管能力”状态，只记录一次 `plugin_host/unavailable` 并保持安全停手/放键，不再切回单会话执行业务。CLI 注入 `plugin_root=/opt/beidou-pilot/bot` 读取源，`plugin_package_root=Z:\opt\beidou-pilot\bot` 作为 Runtime 包根（桥先转换 CLI 容器包根为原生路径）。
- 边界：本阶段不做权限隔离；插件会话约定不得递归启动/停止其他插件。默认清单登记 8 个会话条目并启用 `plugin.growth_admission` 调度插件；`plugins/example` 是普通演示插件，默认不启用。
- 意图/决策协议：插件在 `spec.intents(context)` 返回意图（单表或数组，字段 `level/intent/score/exclusive/preemptible/slots/ttl_ms`）；`legacy.lib.plugin.run` 自动补 `request_id` 并发布 `intent.normal`/`intent.urgent`，默认每 1s 重发一次（`spec.intent_interval_ms` 可覆盖，0 表示每 tick），避免逐 tick 发布挤占事件总线容量。`decision.grant/yield/preempt/release` 分发给 `on_grant/on_yield/on_preempt/on_release`；`legacy.lib.plugin.release(context, request_id)` 结束自己持有的窗口。
- 主控仲裁：主控在 `plugin_host.step` 之后调用 `lib/arbiter.step(context)`（pcall，失败写 `arbiter/error`）。意图声明动作槽（当前词表 `item`/`move`/`skill`/`pickup`，空槽为 wildcard），`state.holder`（一般/排他，唯一）与 `state.urgent`（紧急，唯一）在槽集不相交时可共存；urgent 只在槽冲突时抢占 holder，持有期间与之冲突的一般候选等待、其余正常仲裁。一般意图按评分 + aging 排序、超过 `PREEMPT_MARGIN` 后让位；exclusive 拒绝普通抢占、urgent 可抢且不恢复旧窗口；外部 latest-only 请求用 `arbiter.submit_external`（wildcard）。同一 `request_id` 的重发是租约续期，刷新窗口 TTL 且不重复 grant。主控每 tick 只有一个事件总线 poll 入口（仲裁器），插件事件交给注册消费者/审计。决策只发事件；`item`/`equip`/`auto_ap`/`skill_up` 槽动作已改由动作代理执行；逐帧行为槽由唯一租约持有者在自己的会话提交（T4.2c 切片范围见 `docs/BOT_FRAMEWORK.md` §9.3.4）。
- 主控动作状态（T4.3 R1a/R1e/R2）：主控在 tick 收尾发布共享事实 `bot.controller_state`（`busy/kind/scene_generation`，R1e 起追加当前目标 `target`，R2 起不再包含 mode；TTL 1s），kind 覆盖 `dead`/`revive`/`retreat`/`quick_move`/`command`/`travel`/`field`/`rope_exit`/`growth`/`recover`；kind 或目标变化时写 `controller/state` 审计（行为模式切换由 `command/state` 审计覆盖）。行为插件自主激活前读取该事实判断主控是否正在动作；R1e 起 follow 会话还从 `target` 确认跟随对象（selector 目标仍由主控直接导航）。R1e-2 起主控另发布 `bot.navigate_request`（`id/kind/target/route_path/deadline/map_id/scene_generation/character_id/nav_generation`，TTL 1s，变化时写 `navigate/request` 审计），navigate 会话据此自主申请 `move` 槽租约并执行 quick move / 地图绑定回图。主控另发布 `bot.controller_context`（`controller_session_id/kind/phase/status/character_id/scene_generation/growth_window/growth_supply_token`，TTL 1s，变化时写 `controller/context` 审计），成长 admission 的 supply 装备窗口、成长 worker 的 supply scope 与 retiring 交接、主控到达 handoff 都消费该事实；bot 运行时不再读取协调者发布的 `bot.primary_goal`，该事实仍由 `primary_coordinator` 作为对外投影发布给 CLI/public 补给工具，publisher 随 supply 工具迁移删除。
- 动作代理（T4.2c）：插件经 `legacy.lib.action_client.request` 发布 `action.request`，主控 consumer 链（`action_executor.consumer`，之后是 T7 的 `intake.consumer`）用 `legacy.lib.arbiter.lease_valid(context, plugin, request_id, slot)` 校验当前 holder/urgent 租约后在自己的会话执行，回 `action.result`（value=`{plugin, request_id, slot, op, accepted, reason?}`）并写 io 审计 `action/execute`。执行器先把请求排队，主控在 tick 收尾（所有 `player.stop("owned")` 清理之后）统一执行，避免主控自己的停止逻辑清掉刚写入的动作草稿。已代理槽位：`item`（切片 1，`use_item` 带 int32 item、`release_item` 安全放槽免租约）、`equip`（切片 2，带 opaque `object_ref` 与 `-51..-1` 的 `destination_slot`）、`auto_ap`（切片 2，无参数）、`skill_up`（切片 2，带正 int32 `skill_id`）。除 `release_item` 外都必须持有匹配且未过期的同名槽租约；slot 与 op 绑定，非法 plugin/request_id/字段类型/槽位声明或租约不匹配时 accepted=false（`invalid_request`/`unknown_op`/`lease_invalid`）且不执行。事件值仍是浅层标量；请求只在真正动作时发布，不逐 tick 发。角色配置 `action_proxy=0` 回退本地直提；生存侧代理启用时 grant 5 秒不可用、授权 6 秒超时或请求发布失败会切回本地直接提交并限频记 `survival/action_proxy_degrade`（transitional）。结果事件只做审计/失败日志，不驱动状态机。逐帧行为槽（`move`/`skill`/`pickup`）保持由唯一租约持有者在自己的会话提交（范围见 `docs/BOT_FRAMEWORK.md` §9.3.4）。

## 只读 V17 攻击范围查询

```lua
local result = require("lib.skill_range").resolve({
    action = "skill", skill_id = 2001005, level = 20,
    weapon = "wand", passives = {}, passives_complete = true,
})
assert(result.status == "known" or result.status == "partial" or result.status == "unknown")
```

普攻使用 `action = "attack"`，不传 `skill_id` 或 `level`。`weapon` 可传武器类别（例如 `bow`、`crossbow`、`claw`）或原版装备 ID，只有已确认裸手时才传 `0` / `unarmed`。计算装备相关被动时，`job` 是原版职业数值，`passives` 可直接使用原版 `character.skills`（也接受技能 ID 到等级数的表）。正好对应的被动已读到时使用其等级；只有传入完整技能表且 `passives_complete=true` 才能把缺项视为未学。枪不消费远程箭或远程暗器。

结果含 `version`、`status`、按作用分开的 `effects`，以及在需要时的 `reason`。`known` 是适用原版分支的几何与遮挡规则已知，不代表本帧一定能出手或命中；`partial` 的 `missing` 列出缺失字段。`unknown` 下分别用 `unrecognized_skill_id`（不在已盘点的 V17 角色技能中）、`insufficient_evidence`（已盘点但无已解规则）和 `applicability="not_applicable"`（被动、非攻击、未学习、已确认职业或武器不符）区分结果，不返回零射程。被动只返回修正说明，不提供可派发攻击。

- `effects` 记录目标、原点、朝向和地形模式；几何以游戏像素表示。`forward_bands` 的 `near_x` / `far_x` 沿朝向，最后一段截在远端，`center_y` 相对原点，竖向半宽按段近边距离除以 `divisor` 取整。`rectangle` 使用左/上/右/下坐标（X 向右、Y 向下）；`scaled_rectangle` 分开保留原始框与变换。实际选择依据怪物矩形而非脚点。
- `ignore_terrain` 仅指指定原版分支不检查弹道地形；`directed_terrain` 指原版检查有向地形，不表示已有某条射线的遮挡结果。物理投射的近端、近身挥击切换和近战动作框没有统一的已知数值。召唤或附带效果的原点可为 `summon` 或 `selected_hit_point`，不能用角色坐标代替。
- 本接口不读取客户端状态，也不修改战斗决策；调用方提供当前观察。证据、版本、适用条件和未覆盖项见 [V17 技能范围研究](../docs/V17_SKILL_RANGE_RESEARCH.md)。

## 常驻装备、AP 与 SP

镜像默认 Bot 由 CLI 只启动唯一的 `legacy/main.lua` 指令主控；主控插件主机随清单启动 `legacy/survival.lua`、四个独立行为会话（idle、navigate、follow、hunt）与三个养成会话，CLI 按模块标记从 Runtime 会话状态发现它们并回填启动报告。若发现主控之外仍有清单会话在运行，CLI 拒绝重复启动，需先 `bot stop`。装备、AP、SP 与行为执行全部由插件主机会话负责，主控不再运行原动态执行路径。生存入口使用 10Hz gear，只读取角色 HP/MP、背包和补给交接所需的当前地图身份，以 `0.2s` scheduler 复用 `legacy.lib.sustain`；`config.conf` 的 `hp_item/mp_item`、60%/65% HP 与 30%/35% MP 滞回阈值、无药继续和 `sustain/no_potion` 事件均保持不变，事件带生存会话 ID。T4.2b 起 item 槽用药接入主控仲裁：确实出现消耗动作时发布 `intent.urgent`，收到主控 `decision.grant` 后才提交动作；释放类 `use_item(nil)` 不受门禁，需求解除后主动 `intent.release` 交回窗口。申请后 5 秒无裁决、已获授权超过 6 秒无主控消息时自动降级为直接提交并记 `survival/arbiter_degrade`，需求解除后自动恢复仲裁路径；角色配置 `survival_arbiter=0` 可整体回退旧路径，缺省启用。T4.2c 起授权期间的动作改由主控代理提交（item 槽单一写者切片）：生存会话只发布 `action.request`（`use_item` 带 item 与当前 grant 租约，`release_item` 负责安全放槽），主控校验租约后在自己的会话执行 `player.use_item`，生存会话不再直接调用；`action.result` 只做审计/失败日志（失败限频写 `survival/action_rejected`）。角色配置 `action_proxy=0` 可回退本地直提，缺省启用；请求发布失败、主控缺席（`action.result` 2 秒未回）或授权超时降级时切回本地直提并限频记 `survival/action_proxy_degrade`（transitional）。代理模式在授权期间用同一 `request_id` 重发 `intent.urgent` 续租，避免 5 秒 TTL 释放造成 `lease_invalid` 抖动；本地直提回退路径不续租，保持 T4.2b 语义。主控只从插件主机发布的 `bot.sessions` 事实读取生存会话 id，不再读取 CLI 旧注入字段，也不运行 sustain 或 resident 调度；`lib.resident.lua` 与主控的行为直连回退已删除。事实缺失（主机尚未拉起会话）或旧 Runtime 没有插件会话 API 时，主控只做安全停手/放键并记录一次 `plugin_host/unavailable` 事件，不切回单会话执行。

T4.3 R1f-1 起：`legacy.lib.behavior_session` 只保留自主门禁（`autonomous`/`autonomous_enabled`），goal 委派门禁与 `legacy.lib.field_resident` 的 goal 入口已删除；`stop/stay` 回执不再读 coordinator goal，改用“仲裁器无其它行为 holder + 行为会话已放键 + native release 已确认”确认点；获得应用窗口并应用成功的命令发布 `command.<kind>` 总线事件（R1b 过渡范围，插件暂只读）并写 `command/event` 审计。四个行为会话的最终动作提交同样接入主控一般意图（T4.2b）：`legacy.lib.behavior_session` 在授权之后增加门禁，会话按固定 `request_id`（kind、目标 generation 或自主 epoch、会话 ID）发布 `intent.normal`（`ttl_ms=60000`，持有期间每 1s 重发同一 ID 续租），收到 `decision.grant` 的下一 tick 才执行本会话原有的 `lib/*_resident.main`；等待授权期间返回 `true,"waiting"`、不提交动作，撤销、放键与 `bot.behavior_retire` 交接语义不变。T4.3 R1c/R1d/R1e 起 idle、hunt、follow 与 navigate 会话改为自主激活：`legacy.lib.behavior_session.autonomous` 按 `bot.command_state` 的命令 kind 与 `bot.controller_state` 的 `busy`（以及 retire 事实）自行申请/交回租约，主控不再发布这些行为的 goal 委派，并在直接动作前用只读 `legacy.lib.arbiter.holder(context)` 确认它们已让出仲裁；hunt 的指标/热力投影改为主控直接读 `bot.field.hunt` 会话事实，follow 从 `bot.controller_state.target` 取跟随对象并在目标变化时先撤销再重新激活。navigate 读取主控发布的 `bot.navigate_request`（quick move 与地图绑定回图，含主控递增的 `nav_generation`，跳图场景变化不会撤销租约），按请求 id 发布 `bot.navigate_result`，主控只等结果、会话缺席时保留直接 travel/target 回退；`npc:`/`portal:`/`point:` selector 目标的 follow 仍由主控直接导航。动作槽按动作类别声明：idle/follow/hunt 占 `move,skill,pickup`，navigate 只占 `move`，与生存的 `item` 槽不相交，因此紧急用药不会打断行为移动；过渡期评分为 idle 0.5、hunt 0.6、follow 0.7、navigate 0.8，后续按现场调整。被 `decision.preempt`/`decision.yield` 时清空授权并用 `player.stop("owned")` 释放本会话输入；目标撤销、行为结束或 `done` 交接时主动 `intent.release` 交回窗口。若 5 秒内没有收到授权（例如本会话连续超限 skip 错过 `decision.grant`），撤回旧租约、换新 `request_id` 重新申请并记 `behavior/arbiter_recover`，避免“持有租约但不动作”的无人值守卡死。角色配置 `behavior_arbiter=0` 或 Runtime 无 `context.events` 时四个入口完全回退旧路径（不发布意图、不等待授权），默认启用；开关按会话缓存一次，运行中修改需要重启 Bot。T4.3 R2 切片 6 起，命令事件发布、`bot.command_state` 逐 tick 投影与行为命令→行为事实映射收口到 `legacy.lib.command_facts`，主控只保留模块调用，事件发布先于 Intake 结算。

三个养成会话（equipment、ap、sp）的最终事务提交接入主控 normal 排他窗口（T4.2b）：`legacy.lib.growth_resident` 在算出有效 admission 窗口后，除原共享事实检查外还要持有主控动作槽租约；`legacy.lib.growth_arbiter` 按 `request_id`（worker、admission window、会话 ID，恢复时附加 epoch）发布 `intent.normal`（`exclusive=true`、`ttl_ms=10000`、每 1s 重发续租），收到 `decision.grant` 的下一 tick 才调用原 `M.step` 提交换装/加点，仍保留 scheduler、原生 item 槽与事务 fence 检查、report 字段和 `finished_growth_window` 语义。动作槽按事务类别声明：equipment 占 `equip,move`，ap 占 `auto_ap`，sp 占 `skill_up`；equipment 的 `move` 与行为会话冲突（排他等待），与生存的 `item` 槽不相交，因此紧急用药可与养成窗口共存。等待授权期间不调用 worker step、返回 `claiming/arbiter_pending` 且 `blocking=true`，让控制器 `growth_admission` 保留 claim（否则报告 window 非 blocking 会被当作事务已结束而撤销）；equipment 等待期间还会 `player.stop("owned")` 并中断本会话 mover。窗口结束/撤销/禁用、`supply_handoff` retiring 或 resolution 完成后 `want=false` 并主动 `intent.release` 交回窗口；被 `decision.preempt`/`decision.yield` 时清授权并释放本会话输入。若 5 秒内没有收到授权，撤回旧租约、递增 epoch 换新 `request_id` 重新申请并记 `growth/arbiter_recover`。角色配置 `growth_arbiter=0` 或 Runtime 无 `context.events` 时三个入口完全回退旧路径（不发布意图、不等待授权），默认启用；开关按会话缓存一次，运行中修改需要重启 Bot。T4.2c 切片 2 起最终事务本身改经主控动作代理提交：`legacy.lib.growth_action.submit` 在 `growth_arbiter` 已授予租约且 `action_proxy` 启用时发布 `action.request`（equipment 带 opaque `object_ref` 与目标负槽、ap 无参数、sp 带 `skill_id`），主控校验 `equip`/`auto_ap`/`skill_up` 槽租约后在自己的会话执行并回 `action.result`；事务确认仍以世界观察（装备实例指纹、四维/AP、目标技能等级）为准，不依赖回执。仲裁已启用但没有可用租约时不绕过仲裁提交，保持等待并撤掉本 tick 的 receipt；只有请求发布失败才回退本地直提并限频记 `growth/action_proxy_degrade`（transitional）；`action_proxy=0` 时三个会话整体回退本地直提。supply 自身的撤退/补给动作仍由 legacy 主控与外部工具执行，supply 重设计保持 #746/T4.3 延后。

`legacy/main.lua` 每 tick 只观察世界和角色事实、发布控制事实并执行命令、导航与主控过渡动作；行为与常驻事务全部由插件主机会话执行，主控不运行 resident 调度，也不在会话缺席时接替执行。托管会话之间的固定优先级为 `独立 survival item 槽 > equipment > AP > SP > 行为会话`，冲突由主控仲裁器按动作槽裁决。养成会话先用原算法只读检查候选；只有绑定当前角色、场景和精确会话的需求才能申请动作窗口。没有余点或没有可执行候选时，检查本身不暂停动态层。授权后仍重新核验输入和原生事务门禁，保留定位安全平台、稳定锚点和等待换装确认的原流程。

`legacy.lib.equipment` 只消费完整原生 inventory 事实：普通装备、唯一 `body_slots`、`object_ref`、`instance_fingerprint`、实际实例属性、升级次数和静态要求都必须可用。候选与当前实例必须同槽；武器还必须同子类，并要求静态 `attack_speed` 已知且不变慢（数值越低越快）。自动升级采用严格 Pareto：全部已覆盖正向属性不低、限时不更早、至少一项或武器攻速/有效期更优，且剩余升级次数不减少。当前可穿同时满足原版派发前总属性和换装后的稳定总属性；仅差等级或四维、职业不符、多槽位、特殊装备或任何未知实例一律保护，不进入待售。空槽只补不会联动其他槽位的普通单槽防具，武器、盾牌、整体服和多槽饰品不自动补。

战斗、动作忙、怪物观察未知时绝不换装。默认只在静态刷怪点和当前怪物都为空的城镇启用；野外（包括挂绳）必须先把经过真机验收的 `map_id` 写入 `resident_equipment_safe_maps`。白名单地图的平台由静态刷怪点与当前怪物的保守步行/向下掉落可达模型证明安全，失败时模块才接管动态层前往最近可达安全平台；绳上还必须有原生 `on_rope=true`、连续稳定且 200px 内无活动怪物。该模型不证明飞行、传送或远程攻击，因此这类地图不得加入白名单。`player.equip(object_ref, destination_slot)` 受理前先持久化事务 fence；确认同时要求目标负槽出现同一 fingerprint、引用作用域仍属于原事务，且提交源槽不再持有同一 `object_ref`。超时、转场或脚本重启后的未决 fence 进入 unknown 并禁止重放。持久化失败时不提交换装。

`lib.world.observe` 向策略层投影角色 `id/name/level/job`、`ability_points/ap`、`skill_points/sp`、`skills`、`skills_complete`、`on_rope` 和怪物观察完整性。当前角色名望没有可信原生观察，`reqPOP>0` 的装备以 `pop_unknown` 保护，不自动换装。规划前技能表不完整时 SP 守护完全停等；已消费请求等待确认时则继续持有动作优先级，直到完整观察确认或超时进入 unknown。AP 守护只对精确冒险家职业白名单调用无参数 `context.game.player.auto_ap()`，事务前先用 `player.stop("owned")` 释放本动态会话拥有的移动与旧动作，不撤销独立生存会话的 item 槽；请求时保存 STR/DEX/INT/LUK，四项非负增量合计覆盖请求前全部 AP 才确认。同期升级可留下新 AP，不会把新点误判为旧事务失败。两秒内未确认时进入 `auto_ap_unknown`，释放动态层但保留防重放状态；同一角色的同一请求不会再次提交。

SP 守护每次先停止动态输入，再只调用一次 `context.game.player.skill_up(skill_id)`；随后只以完整观察中的目标技能基础等级恰好增加1确认，因此升级同期奖励 SP 不会干扰确认。确认前不提交下一点；确认超时或返回 unknown 后不重发该点；只有同一角色的目标技能后来确实增加1才解除，换角色或换模板也不会把未决原生 fence 当作已清除。转职只由游戏流程完成，守护观察到 job 变化后重新选择阶段；达到30／70／120级但 job 尚未变化时报告 `awaiting_job_advancement` 并停等。二至四转分别使用 `max(0, 3*level-89)`、`max(0, 3*level-209)`、`max(0, 3*level-357)` 的本阶累计上限，表外同阶技能也占容量，避免用低阶剩余 SP 灌入高阶。四转未登记技能或当前 `master_level` 已到上限会跳过并继续扫描后续目标，书籍或任务解锁后自动从路线开头重新评估。

`legacy/skill_templates.lua` 是纯 Lua 数据，覆盖 hero、paladin、dark-knight、fire-poison、ice-lightning、bishop、bowmaster、marksman、night-lord、shadower、buccaneer、corsair 十二条路线。默认武器按攻略固定为英雄剑、圣骑士剑、黑骑士单枪、弓／弩、标／刀、拳套／手枪；英雄和圣骑士四转按双手武器方案，不自动投入盾技能。`skill_template=auto` 在二转后按实际 job 唯一选路；一转100／200／300因本系技能表共用，可安全使用共用的一转顺序。飞侠400和海盗500的一转主攻已经分叉，`auto` 会以 `skill_route_required` 安全停等，必须在 `/work/bot/config.conf` 显式写入 `skill_template=night-lord`、`shadower`、`buccaneer` 或 `corsair`。也可提前为100／200／300显式指定未来路线；实际转职分支与模板不符时以 `job_route_mismatch` 停止。

可用 `resident_equipment_enabled=0`、`resident_ap_enabled=0` 或 `resident_sp_enabled=0` 单独关闭对应守护；`resident_equipment_safe_maps=100000000, ...` 只列入已验证不存在飞行、传送或远程威胁的野外地图，默认空值。已确认换下且被严格支配的旧装备会生成数量为一的自动出售证明；启用宿主补给编排后，下一次安全到店维护可领取证明、重验并出售，补给完成后还可按预算购买至多一件严格升级。未知交易冻结证明或 fence，不自动重放。加点不可回退，安装到已有角色前应先核对模板、武器路线、技能书与实际技能记录。

## 运行范围与已知限制

机器人具备 idle 野外避险、击飞后重规划、平台巡逻、绳梯与水平跳、绳通道进出（跳抓、绳上任意高度跳离、绳间跳转）、顺路拾取、掉层恢复、远程距离筛选和普通门户绑定回图。动态主入口及其可达的 travel／跨图／撤退清理统一使用原生 `player.stop("owned")`，只释放本会话拥有的输入；Runtime 终止某个会话时同样不会全局撤销独立生存会话。目标可达性与战斗效果依赖现场地形；跨平台弹道/命中尚待真机确认。同平台拾取扫荡沿用移动中分次按下、松开拾取键的路径。此版 Bot 需要支持独立动作槽的 GUI 镜像。公共 Bot 随镜像更新，已有客户端必须重建到目标提交才能切换；不再重装或覆盖工作台副本。手动运行自行维护的旧 Lua 时，须确保停跳、停药和停止拾取已迁移到各自槽。城镇门户 `landing_mismatch`、NPC/商店后输入冻结、`tick_overrun` 根因及自动补给闭环限制见[客户端能力](../docs/CLIENT_LIMITATIONS.md#伴游机器人当前能力和限制)。

常驻服仅按已授权计划正常游玩，不使用 GM 写入或直接修改数据库；交互后若输入冻结，按工作台关闭重开并核对实际输入。被动观测见[刷怪指标](#刷怪指标采集合同)和[动态热力图](#动态狩猎热力图)。

## 明确任务狩猎

`legacy/quest_hunt.lua` 是工作台快捷任务在完成控制权交接后运行的专用脚本，游戏聊天不调用它。它从 `/work/bot/quest.conf` 读取严格的 `key=value` 配置，例如：

```ini
quest_id=2137
mob_ids=210100
count=1
item_targets=4000003:3
seconds=240
external_state=1
heal_item=2000000
```

- 独立运行时只处理客户端已观察为 `started` 且进度是十进制数字的任务；记录缺失、已完成、空进度或未知格式全部停下。`external_state=1` 表示任务进度由外部编排器持续核验，Lua 不自行解释多目标编码。
- `mob_ids` 可写逗号分隔的精确模板 ID；选怪只接受这些目标。`item_targets` 使用 `item_id:count` 逗号列表，背包数量全部达标后以 `item_objectives_complete` 结束。`count` 保留给独立单目标进度；外部状态模式通常写 `1`。
- `/work/bot/config.conf` 的 `attack_mode` 可为 `melee`、`ranged` 或 `skill`；仅 `skill` 要求正数 `attack_skill_id`。原生 `player.attack()` 或 `player.skill()` 拒绝会作为 `combat_action_*` 返回，不会伪装成普通目标重试。常驻分配由插件主机的养成会话负责，任务脚本本身不自动分配 AP/SP。
- 复用 `legacy.lib.combat`、`legacy.lib.loot`、`legacy.lib.sustain`、`lib.terrain` 和 `lib.move`。配置 `heal_item` 时覆盖本次任务的 HP 药品；技能模式低 MP、低 HP 且没有配置补给或地形不可用会返回具体原因并释放输入，近战和远程普攻不会因无 MP 停止。外部编排器在低补给原因后另行运行有界 `legacy/safe_spot.lua`，并报告安全停点是否确认。
- NPC 接取、交付、跨图路线、实例级控制租约、未知 GUI 结果 fence 和任务状态复核均由容器内 `quest_supervisor` 负责；Lua 不点击 NPC，也不把脚本终态当成任务完成。现场验证启用 NPC 路径后，编排器会运行 `legacy/movement_probe.lua`：在地面向右、再向左做最多 2 秒的短距尝试，只有观察到至少 5 像素真实位移并释放输入才恢复后续步骤。

## Idle 野外防御（旧版）

`idle` 不再把“停手”解释为危险地图中的绝对静止。怪物列表可读且存在活动怪物时，主流程持续执行以下顺序：

1. 已经开始的避险路径继续执行，不在跳跃、掉落或攀绳途中停下来清怪。
2. `legacy.lib.refuge` 先找当前怪物按同平台行走和向下掉落模型无法到达、且玩家可达的平台；没有平台时，才选择有足够净空并能从顶部回到已知平台的绳内点。
3. 到达后重新核对真实平台或 mover 已确认的绳附着。角色被击飞、掉层或从绳上掉落后，旧目标立即作废，从新的落点重新选择最近可达避险点。
4. 确实没有可达避险点时，若角色接地、`action_idle=true`，只对 `idle_threat_radius` 内的同平台活动怪提交防御攻击。`combat.step(..., {defensive=true})` 不靠近、不用方向键转身、不跨平台追击，也不在三秒无进展后换位；目标不在当前朝向或超出实际攻击范围时会回到避险评估。
5. 怪物观察未知、角色腾空且没有活动 mover，或所有候选暂时失败时放键等待，并通过 `idle/wait`、`idle/refuge`、`idle/threat`、`idle/recover` 记录阶段变化。

`idle_threat_radius` 只定义“当前同平台近身风险”，不是怪物等级或仇恨判断。当前观察没有怪物等级、攻击方式、远程射程或伤害来源，因此无法识别飞行、瞬移、远程怪和地图机关；动态平台安全也只使用当前怪物，不读取静态刷怪点。长期挂机前仍应使用宿主 `tools/safe_platforms.py` 核对静态刷点。`idle_rope_clearance` 同时约束绳内点离绳端、平台交点和当前怪物的最小距离；绳段过短或顶部没有已知落脚平台时不选。

`stay`/`stop` 结束当前任务并进入受保护 idle：没有风险时保持原位，野外风险出现时允许避险。角色在绳上收到 follow/hunt/travel 命令时，先持续按上尝试回到该绳已验证的顶部平台；若期间被击落到其他可识别平台，记录 `left_rope_fallback` 后从该平台交给目标模式。八秒仍未落到可识别平台时发布 `idle_rope_exit_timeout`，放键并回到受保护 idle。`stop`/`stay` 会立即取消待处理的离绳交接。

## 低补给停手

先配置 `plan.conf` 的 `safe_map`，再用现有 `tools/botctl plan dev/NAME --hunt-map MAP_ID` 生成角色路线与 `/work/bot/supply.conf`。工具按实测最大 HP/MP 与武器选择 HP 药、MP 药和适用普通弹药，每类四组为目标量。独立 `resident-supply` 观察当前原版装备和库存；任何一类严格低于自己的目标量 5% 就发起一轮撤退。例：目标 1000 支时，49 支触发，50 支不触发；不同类别即使共享同种药也不能把目标相加。旧手填的 `*_low` 不是计划，需要重新生成。完整空武器槽或普通武器不需要弹药；未知观察、过期计划和暂不支持补充的飞镖/子弹分别报告，不能当作零库存。已独立确认低的药品不被未知弹药遮蔽。

动态主控撤回当前行为，按既有路线撤到 `safe_map`；原生确认放键后以单次 ID 停驻为 `supply_hold/arrived`。容器编排器在同一租约内接续购物，生存会话持续运行；每次原版开关商店或买卖只在相应场景的短授权内派发。确认补给达到逐类安全水位并放键后，同一主控恢复之前的待命、狩猎或跟随。库存不足留在安全图；交易结果未知则保留租约和回执，不重放。手动 `#补给`、Web 和 CLI 入口不变；`tools/bot_supply.py supervise` 对新版自动交接只跟踪，不另外买货。见 [补给工具说明](../tools/BOT_SUPPLY.md)。

撤退路线默认 `/work/bot/route.retreat.json`，可用 `retreat_route` 覆盖，必须预先以 `tools/bot_route.py` 从狩猎图规划到安全图，与去猎图的路线分开；每段核对唯一同名、坐标和目标地图相符的普通门户。白名单回城卷仅在停手、接地、动作空闲、库存可信且相对普通门户节省至少一次跨图时提交一次；换图或交易未知不重试。补货时顺路将通用回城卷轴 `2030000` 尽量补到 10 个，无货或不足不阻止恢复。

执行时 `mode=retreat`；失败、停止或结果待核对时进入 `supply_hold`。`state.json.supply_retreat` 记录实际状态、目标地图、失败原因和交接 ID。`sheltered` 是同图保护，不是抵达；只在现场完整时选择同图避险。`stop`/`stay` 可结束正在执行的撤退并保持停手，不会启动新一轮购物。

R4 前置切片起，主控补给状态机中可独立测试的判定与状态构造收口到 `legacy.lib.supply_controller.lua`：低水位事实读取（`check_supply`）、撤退现场可确认判定（`retreat_observed`）、`memory.supply_retreat` 记录与撤退失败状态/事件载荷、命令循环的 `supply_protected`/`supply_busy` 门禁、地图绑定 `supply_guard` 判定。撤退的停手清理与输入释放、撤退行走/路由/回城卷、交接（handoff/resume）、workflow 输入读取条件与全部事件发送仍逐字保留在主控 `legacy/main.lua`；本切片不改字段、事件名、事件时机或回执结果，后续 #746/R4 切片再迁移这些动作。R4 机械切片 C 把 workflow 窗口的到达停驻判定、补给装备窗口选择、`controller_context` 成长窗口事实投影与 `bot.workflow_yield` claim 构造收口到 `legacy.lib.workflow_window.lua`。

## 地形平台定位

`lib.terrain.build(navigation)` 直接消费 `context.scene.terrain.navigation`，返回引用原始数据的 graph；成功时包含 1 基平台数组以及原样保留的 `walls`、`ropes`、`candidates`、`model` 和地形边界。输入缺失时返回 `nil, "navigation_unavailable"`；必需字段或结构无效时返回 `nil, "navigation_invalid:<field>"`，不会重新从 footholds 派生平台。

build 同时从 `navigation.ropes` 派生绳通道节点 `graph.rope_nodes`：每根绳在 `[y1,y2]` 内按 40px 采样，加入两端与平台相交层高度，节点 id 接在平台之后。绳按"任意高度可进出的竖直通道"建模，不是平台层之间的固定边。

`lib.terrain.platform_at(graph, x, y, tolerance)` 按平台 `segments` 线性插值高度，仅在平台与线段范围内且高度差不超过容差时返回平台索引；重叠命中时选高度差最小者，平局选索引较小者，无命中返回 `nil`。坐标使用地图像素，y 向下为正。示例：

```lua
local terrain = require("lib.terrain")
local graph = assert(terrain.build(context.scene.terrain.navigation))
local platform = terrain.platform_at(graph, context.game.character.x, context.game.character.y, 25)
game.log("platform=" .. tostring(platform))
```

`lib.terrain.plan(graph, from_index, to_index, options)` 消费候选边，用 A* 按 `walk`、`step`、`jumpup`、`drop`、`rope` 以及已验证的 `portal` 策略代价生成连续路径；并从平台与绳通道派生四类绳边：`rope_grab`（平台跳抓，或走到边缘走出后下落段抓下方悬空绳）、`rope_climb`（同一根绳相邻节点上下）、`rope_hop`（绳上任意高度按住方向跳到另一根绳）、`rope_leave`（绳上任意高度跳离落到平台；落点与绳轴同列时按上到绳顶自然脱绳）。A* 节点空间包含平台节点与绳节点，路径边的 `from/to` 可能为绳节点。`options.blocked` 可按 `"from:to"` 禁用平台对的全部边，或按 `"from:to:kind"` 只禁用一种边；键一律按整数格式化，navigation 数值为浮点（如 `15.0`）时同样生效；跳跃高度、速度可选调整。无路返回 `nil, "no_path"`，非法平台与模型缺失分别返回 `invalid_platform`、`model_unavailable`。上述 terrain 接口只读地形快照，不执行移动或 `player` 动作。

## 安全挂机平台分析

宿主工具 `tools/safe_platforms.py` 读取当前场景和静态地图，按近似模型列出同时满足以下条件的平台：平台内没有静态刷怪点或当前场景怪物、怪物无法到达、玩家可从当前平台到达。它不发送游戏输入，只调用工作台的只读 `inspect scene` 与 `inspect map <id>`：

```bash
tools/safe_platforms.py dev/NAME
tools/safe_platforms.py dev/NAME --json
```

默认输出按路径代价排序的安全平台（平台号、x 范围、y、路径边摘要与长度）、推荐平台，以及被排除平台的原因（`spawn`、`monster_reachable`、`player_unreachable`、`monster_unlocated`）。刷怪来源同时包含 `inspect map` 的静态刷怪点和 `inspect scene` 的当前怪物快照，避免把已经站怪的平台判成安全。`--json` 额外给出平台、移动边、刷怪点、怪物可达集合与玩家可达集合。

工具从原始 footholds 独立组装诊断平台，平台号仅在这份报告内有效。它不读取客户端的导航图，也不识别仅单向接入的原生地面分支；不能用报告的平台号或可达结果代替 Bot 的实测。移动边在本工具内近似重建：

- 同平台行走；
- 下落：目标平台更低，且 x 范围重叠或水平边缘距离不超过 `drop_max`；
- jumpup：目标更高、上升不超过 `jump_rise`、水平间距不超过 `jump_gap`（默认 `jump_rise + stand_height`）；
- rope：按绳索与平台层生成上下边。

玩家可达集合从当前平台用 `walk`/`drop`/`jumpup`/`rope` 边做 Dijkstra；怪物可达集合从所有刷怪点所在平台出发，只允许同平台行走和向下掉落，不允许爬绳和跳台阶。模型常量默认值与 `SceneNavigation.h` 的 `kBodyHeight/kJumpRise/kDropMin/kDropMax/kRopeGrab` 一致，可用 `--jump-rise`、`--jump-gap`、`--drop-max`、`--stand-height`、`--rope-grab` 覆盖。

可选 tick 脚本 `bot/legacy/safe_spot.lua` 与 idle 共用 `legacy.lib.refuge` 的动态平台安全规则，选择当前模型下最近的玩家可达安全平台，并用 `lib.move` 沿 `terrain.plan` 路径走过去；当前平台已经安全时只报告坐标，没有可达安全平台或怪物平台无法定位时以失败结束，不把未知结果报告成安全。该诊断脚本只选平台，不使用 idle 的绳上降级避险。它必须随 `bot` 包一起安装后运行：

```bash
tools/botctl install dev/NAME
workbenches/workbench dev/NAME script run bot/legacy/safe_spot.lua --seconds 30
```

限制：

- 怪物模型使用静态刷怪点和当前场景怪物的平台归属，未建模怪物巡逻范围 `rx0/rx1`、跳跃、爬绳、瞬移或召唤；地图存在这类怪物时，安全结论不保证。
- 刷怪点无法定位到平台时按全图不安全处理；地图只有 `link` 引用、没有本地 footholds 时工具直接报错。
- 玩家模型不建模墙和头顶平台对跳跃的遮挡，也不单独推导 `horizontal_jump`/`downjump`；它比客户端原生 `terrain.plan` 保守或近似。`legacy/safe_spot.lua` 在移动前会用 `terrain.plan` 逐个验证安全候选，规划失败即报告而没有安全目标。
- `legacy/safe_spot.lua` 只使用场景中的当前怪物位置，不读取静态刷怪点；宿主工具同时使用静态刷怪点和当前怪物快照，长期安全性以宿主工具为准。
- 分析只针对当前地图和当前时刻，不计算跨图、出租车/船等脚本交通。

## 新版职业模块

为每个角色在工作台的 `bot/config.conf`（容器内 `/work/bot/config.conf`）写**一个冒险家四转职业 ID**，再启动新版 Bot。例：

```ini
target_job=112
```

这条配置同时指定英雄职业链 `0 → 100 → 110 → 111 → 112` 和每阶段技能目标。其他选项：圣骑士 122、黑骑士 132、火毒魔导师 212、冰雷魔导师 222、主教 232、神射手 312、箭神 322、隐士 412、侠盗 422、冲锋队长 512、船长 522。启动时若缺失、重复、格式错误、目标非四转或已经走上其他分支，主控报错，不启动执行体。修改后重新启动。`skill_template` 仅供旧版使用，不能代替新版目标。

角色达级或启动时已超过门槛，主控自动停手，等执行体释放输入后交接给 [quick advance](../docs/CLI.md#共用快捷服务)。法师一转 8 级，其余 10 级，后续 30、70、120 级。每次只选下一阶。转职后自动续启主控，按实际职业重新判断，继续原目标。未到下一转时，先用原版自动分配剩余 AP，再按同一职业模板逐点分配 SP；两个加点开关沿用 `resident_ap_enabled`、`resident_sp_enabled`，默认都开。初心者不提前分配本职业的点数。

**野图转职前先避险。** 角色受击后镜头会跟随击退，可能导致脚本中心按钮位置变化。转职时暂停狩猎，立即复用[野图待机](#新框架野图待机)寻找安全平台或绳内点，连续两次复核位置不变且未掉血后才交接。`idle_refuge_delay` 仅控制普通待机。`profession.reason=advance_refuge` 表示正在准备；没有可用位置或观察不全时不打开菜单，继续复核，可用 `quick move` 指定位置。无怪且无刷点的地图直接交接。普通升级只需短暂放键分配 AP、SP，不为加点绕路。

`state.json` 中的 `profession` 给出目标、职业、等级和当前处理状态。转职和加点提交前分别保存 `growth-advance.receipt.lua`、`growth-ap.receipt.lua`、`growth-sp.receipt.lua`；结果不明只观察，不用再次提交来试探结果。已有其他对话或商店时等待，不代选其他页面。加点短暂停止移动和战斗，不重建会话；转职后主控会话 ID 会变化，查看当前状态请用 `tools/botctl status dev/NAME`。

## 自动签到与在线奖励

新版 Bot 默认自动领取，无需额外指令。角色每天签到一次，账号在线奖励按 **10、30、60、120、240、360、480 分钟**逐档领取。以脚本中心显示的今日累计时长和已领标记为准，重登后也能补领已达标的档位。北京时间零点开始新的一天。新人福利仍需[单独领取](../docs/CLI.md#共用快捷服务)。要停用自动领奖，在角色 `bot/config.conf` 写 `resident_rewards_enabled=0` 后重启 Bot。

职业操作优先。角色存活且对话、商店空闲时，主控保存当前目标、停止执行体并放键，宿主一次只处理签到或一个档位，结束后续启。领取期间移动和战斗会暂停，主控会话 ID 会变化。请为签到留至少一个消耗栏空位；背包不足时推迟五分钟检查，不会清包。时长不足时按还差的分钟数安排下次检查，不持续打开菜单。

`state.json` 的 `rewards` 显示当日签到 `daily`、按分钟索引的 `online`、最近一次菜单时长 `online_minutes`、最近结果 `last` 和下一项的 `next_at`（Unix 秒）。`events.jsonl` 的 `agent/reward` 记录各次结果。`claimed` 表示实际到账，`already_claimed` 表示菜单显示已领。提交后 `unknown` 或交接中断不会当作成功，本日不重发该项，其他档位仍可继续。`reward.receipt.lua` 与 `reward-state.lua` 保留交接和当日进度，普通重启不恢复旧目标。

签到与在线奖励只在同一聚焦页面内等布局稳定，发奖后只对本次已核实的同一张结果页重试关窗，不重领。`rewards.last` 和事件中的 `close_attempts`、`close_error` 分别记录结果页关窗次数与关窗错误。续启时若仍有窗口，`rewards.reason=window_blocked`，主控不接管无关对话，不恢复移动和攻击，仍可用「停止」撤销旧目标。`state_stale` 表示状态过期，不等于主控仍在运行或已经退出；先核对 `script status` 和交接记录。

## 默认值

默认配置键与值如下；`bot/defaults.lua` 是角色 `config.conf` 合法键集合的唯一契约来源，本表、[`docs/PHASE1.md`](../docs/PHASE1.md) 的 config keys 表与 `bot/legacy/test/test_config_contract.lua` 逐项锁定：

| 键 | 默认值 |
| --- | --- |
| `owner_name` | `""` |
| `owner_character_id` | `0` |
| `attack_skill_id` | `0` |
| `attack_mode` | `"melee"` |
| `attack_range` | `110` |
| `min_range` | `60` |
| `ranged_skill_id` | `3000002` |
| `ranged_skill_bonus_per_level` | `15` |
| `ranged_skill_level` | `0` |
| `skill_mp_cost` | `10` |
| `ammo_item_id` | `2060000` |
| `ammo_low` | `50` |
| `hp_item` | `0` |
| `mp_item` | `0` |
| `follow_distance` | `80` |
| `stop_distance` | `40` |
| `pot_hp` | `60` |
| `pot_mp` | `30` |
| `loot_radius` | `150` |
| `idle_refuge_delay` | `5` |
| `idle_threat_radius` | `180` |
| `idle_rope_clearance` | `50` |
| `metrics_enabled` | `1` |
| `map_heat_enabled` | `1` |
| `memory_enabled` | `0` |
| `action_proxy` | `1` |
| `survival_arbiter` | `1` |
| `behavior_arbiter` | `1` |
| `growth_arbiter` | `1` |
| `external_intake` | `1` |
| `domain_channel` | `0` |
| `coordination` | `"auto"` |
| `resident_equipment_enabled` | `1` |
| `resident_equipment_safe_maps` | `""` |
| `resident_ap_enabled` | `1` |
| `resident_sp_enabled` | `1` |
| `resident_rewards_enabled` | `1` |
| `resident_condition_enabled` | `1` |
| `target_job` | `0` |
| `skill_template` | `"auto"` |

将配置写入角色 `/work/bot/config.conf`，格式为 `key=value`，例如 `attack_mode=ranged`、`min_range=40`。合法键集合就是上表：`bot/legacy/lib/state.lua` 只合并表内键，缺失或无法解析的数字使用默认值，字符串默认值原样保留；表中没有的键不进入 `bot.config`，等价于忽略。

### 角色可选开关

以下运行期开关缺省值见上表。`action_proxy`、`survival_arbiter`、`behavior_arbiter`、`growth_arbiter`、`external_intake` 缺省启用，写 `0` 关闭并回退旧路径，且都要求 Runtime 提供事件总线（没有事件总线时即使写 `1` 也回退）；`domain_channel` 与 `memory_enabled` 缺省关闭。

- `action_proxy`：item/equip/auto_ap/skill_up 动作由主控代理提交；`0` 回退各会话本地直提。
- `survival_arbiter`：生存用药走 `item` 槽意图仲裁；`0` 回退旧直接提交路径。
- `behavior_arbiter`：idle/navigate/follow/hunt 走一般意图仲裁；`0` 回退直接运行旧路径。
- `growth_arbiter`：equipment/ap/sp 成长事务走排他意图窗口；`0` 回退旧本地直提路径。
- `external_intake`：旧版的 CLI、Web 邮箱命令进入统一 latest-only 外部意图入口；`0` 回退逐条立即处理。
- `domain_channel`：域协调器接口预留的跨 bot 槽位通道，只认 `1`，缺省关闭。
- `memory_enabled`：旧 `bot` 命名空间模式/位置 reconcile 与 `memory/repair` 事件，缺省 `0`，只有显式非 `0` 才启用。

这些开关由各会话在启动时读取一次并缓存，运行中修改 `config.conf` 需要重启 Bot。`owner_name`/`owner_character_id` 供跨图跟随识别 owner 身份，留空或 `0` 时按当前跟随目标解析。

## 指令、状态与事件

宿主把命令写入 `/work/bot/queue/slotN.cmd`（N 为 1 至 8），每行一个 `key=value` 字段。`id/kind/ttl/source` 必填，正 TTL 还需 `created_ms`（Unix 毫秒），`target` 可选；`kind` 支持 `hunt`、`follow`、`move`、`combat`、`supply`、`stop`、`stay`、`status`、`revive`（`move` 另需 `move_kind`/`target`/`session_id`/`character_id`），`source` 为 `host`、`cli`、`web` 或 `chat`。例如：

```text
id=c1
kind=status
ttl=10
created_ms=1760000000000
source=host
```

宿主先把完整内容写入临时文件，选取空槽后 rename 到槽位；单一写入者避免槽位竞争。脚本约每 0.5 秒按槽号扫描，以 rename 领取为 `.processing`。Windows 下覆盖已有 state 的 rename 失败后会删除旧文件再重试，因此更新存在短暂无文件窗口，不保证严格原子替换。命令处理后写入 `queue/done/<id>`（内容 `ok`）或 `queue/rejected/<id>`（内容 `rejected=<reason>`）；重复 ID 不会再次执行，最近 100 个 ID 会留在会话内去重。`ttl=0` 不过期；正 TTL 从命令内 `created_ms` 起计时，过期命令写入拒绝回执。

来源只用于审计与回执定位，不决定优先级。新版 Lua 直接接收聊天，按 `source=chat` 和发令者私聊回复，不向宿主命令邮箱转投。`kind=status` 与 `kind=revive` 保持立即处理，其他合法行为指令取最新一条。被替代的邮箱请求收到 `rejected=superseded`，过期收到 `rejected=expired`。下文的旧版行为逻辑仅供参考。

follow 返回 `wait` 时主流程停止现有 mover；目标平台或场景代次变化，或 owner 的期望位置移动达到 `stop_distance` 时重算路径，同平台内的小幅位置变化继续复用路径。自然场景中 owner 与 bot 位于不同平台且路径规划返回 `no_path` 时，跟随不能保证接近目标；原 headless dev 冒烟在修复后仍观察到 `follow/wait: owner_platform_unreachable`；headless 已退役，跨平台跟随效果按当前 GUI 场景观察。

### 一次性场景目标与无目标等待

跟随可靠的玩家目标时，完整场景确认目标消失后，旧版默认等待 1 秒；最近在近处见过目标时等待 0.5 秒。随后自动发起一次位置查询，拿到与当前会话和地图匹配的同频道路线后复用普通跨图执行；新场景重新观察到目标后继续同图跟随。查询、路线或跨图失败会报告原因，不反复查询或盲走。

在普通 `kind=follow` 邮箱命令的 `target` 字段中可指定 `npc:<名称>`（也可用 NPC 模板 ID）、`portal:<名称>` 或 `point:<名称>`。NPC 从当前场景按精确名称/模板 ID 定位并锁定实体；门户与练级点坐标由角色 `/work/bot/targets.conf` 只读提供：

```text
<map_id>:point:<名称>=<x>,<y>
<map_id>:<instance_id>:<scene_generation>:portal:<名称>=<x>,<y>
```

门户坐标须从当前实例的 `inspect scene`/`inspect map <map_id>` 唯一匹配后导出；实例、地图或场景代次不符时不会复用。所有导航复用当前场景地形图的 `terrain.plan` 与 `move`；同平台仍执行末段移动。只有角色接地、位于目标平台且进入目标范围才发 `target/arrived`；门户范围使用自身边界，NPC/点目标使用 `stop_distance`。到达后不代做 NPC 对话或门户交互；目标缺失/消失、坐标或平台未知、无路及执行失败以 `target/wait` 给出原因，并停止输入、回到 idle。

跨图 travel 和 `portal:` 默认保守排除源/目标平台水平范围不相交的 drop 候选，记录 `drop_rejected_unproven` 汇总；发生 no_path 不退回旧规划，移动边执行失败后停手并报告边信息。`legacy/quest_approach.lua` 将任务 NPC 的原生 200 像素交互范围内可站立的地形点作为目标，不要求走到 NPC 脚下；始终以实际接地位置核对距离。若已确认起始无对话、接近途中自然打开唯一且匹配目标的对话，脚本返回 `done/target_dialog_opened` 并放键，不点击窗口，也不表示任务或转职完成。该策略不证明剩余边安全，可能增加绕路。普通 NPC/point 与 hunt/follow 不自动启用；补给的 `legacy/shop_approach.lua` 以精确 NPC 模板 ID 调用 `target.step` 并显式设置 `nav.drop_policy = "conservative"`，地图、场景身份、目标或安全路径变化即停手。商店内部场景仍须逐店真机验收后才加入自动装备购买目录。

`hunt` 优先攻击观察到的怪，其次处理安全的掉落；无目标时在当前地图按平台候选顺序逐次规划巡逻，路径失败则记录并跳过，覆盖一轮后等待刷新。跨平台拾取依赖地形路径；当前保护仅按 owner 距离判断，不包含掉落归属判断。`hunt/patrol`、`hunt/platform`、`hunt/skip`、`hunt/recover`、`hunt/cycle` 和 `loot/navigate` 事件记录规划与实际状态，路径受地形和移动能力限制，GUI 实际效果需按地图验证。

`hunt/platform_visit` 每次结束时记录一个完整访问窗口，`data` 包含 `session_id`、`map_id`、`scene_generation`、`platform`、`entered_at`、`left_at`、`dwell_s` 和 `reason`。访问以连续两拍接地且观察到同一平台为准，起点用第一拍的时间。不同平台确认后，从前一平台第一次观察不到的位置截断驻留时间；短跳或单拍抖动后回到同一平台不拆分。切图（包括同地图新代次）、死亡、补给撤退、模式切换、跨图旅行和观察中断分别记作 `scene_changed`、`death`、`retreat`、`mode_changed`、`travel`、`observation_lost`；普通换平台记作 `platform_changed`。同一拍既换场景又明确停止狩猎时，优先记录明确的终止原因。起止时间使用当前脚本 tick 的单调秒值，仅在同一次会话内比较。未结束窗口不输出；外部直接取消脚本、断线或关客户端时没有后续 tick，不能补造离开时间。此事件不改变狩猎决策，也不调整现有 metrics 的计算。

在工作台日志中只读取已结束的平台访问：

```bash
tools/botctl logs dev/NAME --lines 200 | jq -c 'select(.type == "hunt/platform_visit") | .data'
```

常驻 Bot 的 `observation/mob_hp_drop` 在同一怪物实例的相邻 `server_mob_hp` 序号出现正下降时写一条。`hp_before` 和 `hp_percent` 是两次样本，`delta_hp` 是本次降幅（百分点），`damage_percent` 是本观察段累计降幅，`hit_count` 仅是观察到的下降次数。首次样本只建立基线；重复序号不计，升血只更新基线。缺样或跳号后重新建立基线，不补算中间下降；对象从列表消失、身份或场景变化后累计另起一段。可用 `session_id`、`map_id`、`scene_generation`、`object_id` 和 `first_observed_at` 区分观察段，`hp_sequence` 定位该段内的具体样本。未观察到的首击、尾击或 `0%` 不补算，回血后再下降可让累计超过 100。该事件不受 `metrics_enabled` 控制，不代表实际命中数、伤害归属或击杀，也不影响战斗决策。

```bash
tools/botctl logs dev/NAME --lines 200 | jq -c 'select(.type == "observation/mob_hp_drop") | .data'
```

同平台 100px 内有安全掉落时进入扫荡，沿掉落簇往返并每三 tick 在独立 tick 放开、重新提交拾取意图，区域清空或 5 秒超时退出；超时后对仍在区域内的对象暂缓再次扫荡 15 秒，先使用逐目标拾取路径；HP 低于 40%、附近有怪或 owner 靠近时不进入或中止扫荡。`loot/sweep` 汇总对象消失数、起止掉落数、意图提交受理/拒绝数、回退与耗时；受理仅指 Lua 意图受理，不能判断原生是否处于冷却，对象消失不一定代表成功入包；主流程抢占或切换时会撤销并汇总，外部取消脚本不保证输出汇总。`pickup()` 的成功仅代表意图受理；当前 GUI 开发场景中单次保持未连续拾取，跨 tick 放开并重按时沿途拾到多件，但实际范围、其他环境和掉落归属仍需验证。

拾取前使用客户端背包容量和占用槽位判断：目标栏有空位才直接拾取；满栏仅在观察到该物品 `stack_max` 且已有堆叠未满时放行。当前 GUI 背包观察不提供 `stack_max`，因此满栏同物品能否叠加无法确认，保守跳过。拾取按键不指定对象，附近 100px 的掉落中只要有不可拾或无法判断的对象（包括相邻平台），就暂停整个簇的拾取，继续战斗或巡逻；被阻挡的本平台掉落簇按地图和场景代次标记为暂弃，避免反复选择同一批；每次重新观察容量，阻挡容量恢复或场景变化后重新评估，不清除其他原因造成的暂弃。满栏及未知分别限频记录 `loot/inventory_full`、`loot/inventory_unknown`。补货可选启用[策略清包](../tools/BOT_SUPPLY.md#策略清包)：任意普通 NPC 商店可卖出按源码保护规则筛选出的物品，维护时优先选可补齐需求的杂货店。普通杂物和非补给消耗按保护规则自动筛选，被当前同槽实例明确支配的装备才可出售；更好、等价、未来可用、任务、收藏和未知物品保留。策略清包不扩大 resident 的单件证明数量，也不再要求逐物品授权或显式确认清单。可先用 `python3 tools/bot_supply.py junk dev/NAME --dry-run` 预览。

补给达到安全低水位后，宿主可在同一维护周期依据原生世界地图自动规划路线，访问源码真机注册且配置取其子集的装备商店：Lua 只保守接近精确 NPC，宿主立即重新读取 object/template，普通商店开关与买卖均走串行的游戏线程原版语义函数，不使用 `talk`、桌面鼠标、窗口焦点、图形坐标或快捷键。只有当前槽已占用、实际报价与资料完整、当前可穿、同槽同类别、剩余升级槽/期限/武器速度不退步、全部比较属性不降且至少一项更优、背包无等价或更优实例、候选唯一、容量与金币保留均满足时才买一件。Python 先落盘 purchase fence 并确认新增的实际 object/fingerprint；它不强制换装，resident 必须把该实例装入计划负槽，宿主再以 item、槽位、fingerprint、同一现场对象指针和源正槽消失确认不是同内容副本后，才允许恢复 hunt。`pending`、`unknown` 或尚未 resident 确认的 `done` 阻断后续自动购买。完整配置见[补给与清包](../tools/BOT_SUPPLY.md)。

`/work/bot/state.json` 常规间隔约 1 秒更新。`resident` 字段保留原形状供外部只读消费，托管运行时的主控侧恒为 `{"module":"none","status":"idle"}`；生存/装备/AP/SP 的状态由各自插件会话投影，主控不再写 `resident/fault` 或 `resident/unknown` 事件。Windows 覆盖回退时有短暂缺失窗口；`/work/bot/events.jsonl` 记录命令、模式和错误事件，单文件达到 1 MiB 时滚动到 `events.1.jsonl`。启动进入 `recover`；世界就绪且当前场景有可用地形图时转为 `idle`。mover 只在 follow/hunt、装备安全点迁移或 idle 确实需要避险移动、原地防御时按场景代次创建；空地图和已确认安全平台不创建 mover。checkpoint 当前只校验并保留，不重放上次动作或恢复旧模式/目标。

`tick/slow` 是状态发布间隔候选：两次成功发布的 `os.time()` 整数秒之差至少 3 时最多每 60 秒记录一次，包含 tick index、delta、动作类别和 `reason=unknown`。它使用系统墙钟且只有秒级精度，可能受调度、钟表调整或发布节流影响，不表示单次 tick 超时，也不区分 CPU 和 IO；Lua tick 上下文不暴露预算值，`budget_ms` 为 null。\n\n`state.json.session_id` 取自只读 `context.tick.script_id`，即当前 Runtime tick 会话 ID。

角色 HP 归零后进入 `dead`、结束之前的动作并放键。`status`、`stop`、`stay` 和只读任务列表仍可用，不触发复活。收到新的狩猎、跟随、前往、补给或可执行任务指令时才尝试普通复活；确认同角色 HP 回正且地图和位置可用后再执行该指令。复活期间，Bot 文件邮箱只保留一条等待中的动作指令；停止、过期、未识别原版确认框或结果未确认时给出失败回执，旧指令不会在人工复活后补跑。可先用远程画面检查原版复活窗口，再发新指令。已调用过确认按钮但结果未确认时，同一运行实例不重发。

## 宿主运行手册

前置条件：宿主具备 Python 3、`workbenches/workbench`，并已准备对应分区的工作台角色；`dev` 服已就绪。角色只能写成 `live/NAME` 或 `dev/NAME`。仓库根目录执行：

```bash
tools/botctl install dev/NAME
workbenches/workbench dev/NAME open
tools/botctl ready dev/NAME
tools/botctl send dev/NAME --kind status --ttl 10
tools/botctl status dev/NAME
tools/botctl logs dev/NAME --lines 50
tools/botctl stop dev/NAME
```

`install` 只创建角色的邮箱回执和售卖目录；已有完整邮箱的角色继续启用。它不会复制或覆盖脚本、配置、存档、计划、邮箱内容及事件。`open` 确认入图后由 CLI 启动镜像公共 Bot 的主控会话，主控插件主机再按清单启动生存/行为/养成会话；不主动进入 `hunt` 或 `follow`。重复启动时复用已运行的主控，不另开第二组。无路径 `workbenches/workbench dev/NAME script start` 手动启动同一组公共会话，不启动客户端；`script status` 分别显示主控、四个行为会话、生存会话和只读 observers 的运行状态与终态。生产入口只启动主控 + 插件主机托管；手动 `script start bot --continuous` 直接启动 `legacy/main.lua` 而不注入插件主机，主控会按“无托管能力”安全停手并记录 `plugin_host/unavailable`，不再承诺行为执行。`ready` 只读核对动态会话与新鲜心跳。`stop` 显式停止这一组 Bot 会话并分别检查释放；关闭客户端仍由 workbench 单独管理。

`send` 先确认当前会话正在消费邮箱；不就绪时拒绝且不占用槽位。就绪时先写临时文件再以不覆盖的硬链接发布到空槽，最多等待回执 3 秒。超时不代表命令未执行，不要重发；先检查原命令 ID 的回执与状态。外部意图被后续命令覆盖时回执为 `rejected=superseded`，紧急事件期间等待会延后到紧急结束。启动后遗留的 `.processing` 会拒绝为 `interrupted`，不重放旧动作。

配置键及状态/事件字段见上方“默认值”“指令、状态与事件”。常见故障：

- “没有运行中的 bot script”：先运行 status；脚本已结束时无需 stop，也不要重复 start。
- `/work/bot` 写入失败：检查角色目录挂载权限与空间，勿用宿主绕过 workbench 写客户端状态。
- 脚本已结束或状态输出无法确认放键：按 status 检查终态；未确认 control_released 时将其视为停止未验收，不要关闭/重启客户端来掩盖现场。
- NAME 格式错误：必须提供 `dev/角色名` 或 `live/角色名`。

## 同图快捷门户

新版 Movement 和 Hunt 从 `context.scene.terrain.portals` 与平台几何建立同图有向边，按入口实际指向解析，不按地图编号、名称或坐标登记。长平台可以走同台捷径；连续传送逐段核实落点。脚本、跨图、碰撞、重名和不能唯一定位平台的记录不作为按上捷径。详见[地图内快捷门户](../docs/MAP_SHORTCUTS.md)。

规划计入入口和出口两侧的步行与连续按门的间隔。刹停后复核入口，按一次 `up` 并在下一 tick 释放；只有同一场景中的目标平台和落点接地才算完成。3 秒内未确认时，本任务禁用失败的传送方向，仍可改走普通路线。旧行为框架沿用原有目录。

## 跨图寻路

先安装 bot 并让客户端入图，然后可用 `tools/botctl plan dev/NAME --hunt-map 20000` 从当前场景地图调用 `bot_route.py` 生成 `/work/bot/route.json`，并更新 `/work/bot/plan.conf` 的 `hunt_map` 和 `plan_revision`。已有其他计划项保留，旧的 `route` 路径覆盖会清除；观察或寻路失败时原计划和航线保持不变。此命令只规划，不启动脚本或切换模式。idle 或 hunt 模式下，地图不同时 bot 使用路线前往目标；到达后保持原模式。显式 stop/stay 暂停自动旅行，发送 hunt 可恢复。路线不可用时等待，不在错误地图狩猎。每次重规划更新 revision，使失败后的同目标路线可以重新尝试。

也可手动在宿主侧生成航点，再交给独立 tick 脚本执行：

```bash
# 生成从 10000 到 20000 的航点（写入角色 bot/route.json）
python3 tools/bot_route.py dev/NAME 10000 20000 \
  --output private/workbenches/dev/NAME/bot/route.json

# 在客户端内逐航点走到传送门并按上
workbenches/workbench dev/NAME script run /opt/beidou-pilot/bot/legacy/travel.lua --seconds 240
```

- 航点来源是客户端原生 `world-map route`，只覆盖普通门户；船、出租车等脚本交通不在图中，找不到路线时返回非零并提示调用方分段处理，不能保证识别所有脚本门。CLI 当前提供停手后的 `taxi fixed henesys-ellinia` 精确事务，以及分阶段的 `ship ticket/board/await ellinia-orbis` 精确定时船事务；它们都不会写入 `route.json`，也不能由普通运行中 bot 直接调用。定时船检票成功后会单独启动内置受信 guard，在甲板立即进入安全船舱并等待到站；事务完成后普通 bot 仍须重新规划并重启。
- 每个航点执行 `terrain.plan` + `move.step` 到传送门坐标，再按上并确认换图。靠近地面绳索时短暂腾空、且仍能唯一定位到源平台，就先收方向等落地。若助跑上跳、水平跳或走出平台的下落边在离地前被击飞打断，或普通跨图路线攀绳时确认脱离绳轴，等待确认落点后从实际平台重规划，不因这次中断禁用原边；每段路线最多进行四次这类边级重规划（与其他可恢复边失败共用额度）。下落实际抵达目标平台但偏离预定落点时，从实际坐标重规划，不消耗失败重试次数，也不沿用旧路径。重试用完或超时时释放输入并返回原因，`no_path` 不会盲目直走。
- 每张图在出发前从确认接地的实际平台检查图内可达。原出口尚未触发且确认走不到时，按顺序检查本图其他身份唯一、无脚本的普通按上门；它们必须通往原路线后续地图或最终目标。先从触发区与真实地面的交集选可达站位，再靠近并停稳。无论原定门还是替代门，站位同时落在其他门户的触发区时都不按上。无法从当前场景预检其他地图的地形，找不到能接回原路线的出口时仍报告失败。按上提交后，以客户端实际落图推进路段；结果未确认、超时或进入意外地图时放键结束，不重试原门或盲换另一扇门。
- 执行日志会记录 `leg i/N map=... plan ... -> portal ...` 与换图结果；`travel/exit_alternate` 记录原出口不能继续的原因及待检查的替代出口。上层模式可以在失败后避险；进入 `idle` 或到达避险点不代表跨图成功。

## 持久化状态（memory）

常驻装备默认开启时，主包会加载 `/work/bot/memory.lua` 以持久化保护前沿和待售证明；这不会自动启用旧的 bot 模式/位置 `reconcile`，该行为仍须显式配置 `memory_enabled`。

- 文件是可读 Lua 表（根 `schema = 1`），先写 `.tmp` 再 rename；Windows 覆盖回退时存在短暂缺失窗口，上限 64KB；
- API：`legacy.lib.memory` 的 `load/save/get/set/unset/flush/clear/reconcile/repair_meta`；损坏文件自动改名为 `.bak` 并重置，不崩溃；
- **客户端实时观察是唯一权威**：装备模块每次只从当前完整 inventory 重建候选和保护关系。持久数据只保存当前无法直接观察的处理意图、规则版本、实例指纹和最近状态，不用旧槽位替代现场观察；
- `memory_enabled` 仅控制旧 `bot` 命名空间的模式/位置 reconcile 与 `memory/repair` 事件；`resident_equipment_enabled=1` 足以加载装备持久化。

### 装备换装与自动出售证明（equipment）

- 命名空间 `equipment` 使用 `schema = 3`：`protected[fingerprint]` 保存未来可用、职业不符、多槽位或未知实例的保护原因；`sell_list` 保存带稳定 `proof_id`、旧装备完整内容签名、支配者完整内容签名、目标负槽、规则版本和 `quantity=1` 的自动出售证明；
- 换装成功后只在新实例仍严格支配旧实例时创建 proof。装备请求前分配并持久化 proof 身份，换装确认或脚本重启恢复都复用同一身份，不会为一次换装重复增加可售数量；
- `object_ref` 只用于同一运行、角色和场景内的原生事务。普通装备 `serial=0`，持久 fingerprint 只是完整内容证明，不是跨运行的物理唯一 ID；相同内容副本可在现场重验后任选一件，但一份 proof 永远只授权出售一件，相同 fingerprint 的多个副本不会放大数量；
- resident 以原子 JSON 文件把 proof 发布到 `/work/bot/equipment-sales/ready/`。宿主 apply 前将其领取到 `pending/`，确认成交后进入 `done/`，请求可能已发送但无法确认时进入 `unknown/`；`pending` 和 `unknown` 不自动回到 ready，并冻结后续自动交易等待人工核对。旧 schema 2 记录只有在当前完整实例观察重新证明严格支配后才迁移，其他记录继续保护；
- 商店出售前再次核对当前正槽内容签名和目标负槽支配者；原生请求还在游戏线程重读两边 fingerprint 后才发送。任何缺失、变化、规则版本不支持或保护冲突都保留装备，不猜测已经售出。

## 战斗模式（近战/远程/技能）

`config.conf`（或 defaults）可配置：

```ini
attack_mode=ranged                 # melee | ranged | skill
attack_range=110                   # 弓/弩基础射程，不含技能加成
min_range=60                       # 地面远程攻击的保守最短距离
ranged_skill_id=3000002            # 远程箭（弓箭手 1 转）
ranged_skill_bonus_per_level=15    # 远程箭每级射程增量
ranged_skill_level=0               # 技能列表不可读时的手动档位
attack_skill_id=1000               # skill 模式主攻技能；MP 不足回退普攻
skill_mp_cost=10
```

常驻和任务狩猎按实际要使用的攻击核对原版 X/Y、朝向、武器和被动，不要求手工填射程。`skill` 达到 `skill_mp_cost` 时查该技能，MP 不足则重新查普攻；`melee` 和 `ranged` 都查询实际装备的普通攻击。目标丢失、改变方向或失去必要事实时撤下本会话的攻击输入。原版几何未核实的武器或技能保守停手，不回退到固定 60px 或弓弩距离；`combat/attack_range_unverified` 给出缺失原因。

魔法双击忽略弹道遮挡；魔法弹核对原版有向射线。当前已接入单手棍棒 `1322005` 的普通攻击、强力攻击和群体攻击，以及弓 `1452051` 和已核验 V17 弩的断魂箭/二连射、拳套 `1472061` 的双飞斩。近战核对所有可选动作框；物理技能核对所有分带和射线、是否会先挥击，以及是否有其他怪物也可能被选中。已验证的远程箭和远程暗器按角色技能列表读取，不能用手工档位代替未知等级。物理远程普攻与上述装备以外的分支仍未核实。距离覆盖参数保留给旧战斗路径，不参与这两种狩猎的出手许可。

### 拳套跳镖

以下是未启用有效范围判定的旧战斗路径，不是当前常驻或任务狩猎的配置指南。旧路径从已装备武器识别拳套。同平台目标在地面射程内且水平距离不小于 `max(80, min_range)` 时地面出镖；水平距离在 20px 到该距离之间时，先撤下地面攻击，再面向目标起跳，首次观察到仍在上升且脚点比目标高至少 20px 时提交一次攻击。较近且后方地形足够开阔时，可先反向迈步，转回面向怪物，再带着后撤速度起跳；若滑向怪物或后方失去余量，先在地面收住速度。保留已稳定的跳跃键直到攻击已派发或出手窗口失效。出镖后，在同平台仍有余量、后撤方向无墙和近身怪时保持后撤方向，落地或失去余量就收键。V17 双飞斩动作锁期间，静止起跳仅按方向不保证产生位移；放键也不立即消除已有惯性。距离和高度是保守策略边界，不能作为原版命中公式。

水平距离小于 20px 时沿同平台拉开。拉距方向有处于地面射程内的目标且前方无近身怪阻挡时，可以边走边朝另一只怪出镖；没有该窗口就先拉开。用双飞斩时将 `attack_mode` 设为 `skill`、`attack_skill_id` 设为 `4001344`，并按实际等级设置 `skill_mp_cost`。目标失效、动作被抢占或落地时撤下跳镖输入。空闲原地防御保持原规则；策略不自动施放快速镖，也不会为了攻击远处目标默认跳到顶点。

快速暗器不需要单独设置攻击间隔。地面持续出镖由原生动作解锁驱动；跳镖仍按实际离地、高度和攻击派发判断，落地后看 `action_idle`，不按固定动画时长等。用同一角色、拳套和 Lv10 双飞斩做的 V17 隔离服对照中，Lv1 快速暗器使地面连续出手间隔中位数从 27 缩到 24 个原生更新，过期后回到 27；静止跳镖仍在起跳后第 2 个更新提交，落地后动作锁从 10 缩到 7 个更新。这是实测样本，不是应写入脚本的延时。

### 跨平台攻击的安全站位

狩猎优先从能隔开地面怪物的位置攻击。能直接判断几何且可忽略弹道遮挡的分支，可在附近选择安全平台；待角色实际接地后再次核对。需要原版弹道的分支只在当前站位判断通畅，不把导航能到达当作射线通畅。

无活动怪的平台按以下顺序选择：

1. **隔离平台**：无静态刷怪点，地面怪按行走、台阶和向下掉落模型也到不了。
2. **可能有怪走入的平台**：无静态刷怪点，但怪物可能从别的平台到达。
3. **当前已清空的刷怪平台**：暂时无怪，仍可能重新刷怪。

能在当前站位安全攻击时可以留在原处；附近有更安全的可达站位时，先移动、接地，再核对距离和目标。换位有距离上限，避免为一只移动中的怪绕路。站位刷怪、观察不完整、目标离开或跨平台攻击无进展时结束当前攻击，重新选位或回退到原来的战斗、拾取和巡逻。任务狩猎仍只攻击目标怪；非任务怪也参与站位安全判断。`combat/perch` 记录站位、目标平台和风险档。安全档位只描述当前能判断的地面接触风险，无法证明怪物的飞行、远程攻击、传送或地图机关不会命中；射程是预判，动作受理也不代表已经命中。

同平台接近时，狩猎只提出满足攻击几何且留有停车余量的落脚点，到位后再次核对实际朝向和弹道。若没有可验证的落脚点，记录 `combat/attack_stance_unavailable` 并换目标。导航仍沿用自己的平台与安全限制。

## 刷怪指标采集合同

下文是旧版 `legacy` 的平台窗口统计。新版全图 Hunt 使用[单角色采样](../docs/HUNT_ANALYSIS.md)，两者均遵循 `metrics_enabled`，但文件和口径不同。

主流程默认启用 `legacy.lib.metrics` 被动采集，在 `/work/bot/config.conf` 设置 `metrics_enabled=0` 可关闭，默认值为 `1`。初始化失败会记录 `metrics/error` 并在本会话禁用；采集调用异常限频报告，不阻塞原有动作。采集在平台投影后观察、跟踪狩猎目标，并记录明确的卡住事件；平台或场景变化仅记录变化事实，不猜测选择原因与采样策略。当前喝药返回值只表示请求，拾取 `picked` 可能只是掉落消失，均不能证明实际消耗或拾取，故不计为确认事件；死亡和 HP 净下降由模块观察，避免重复计数。它不执行动作或选点评分。退出及异常可能在下次周期写入前发生，不能保证最后一个窗口落盘。

```lua
local metrics = require('legacy.lib.metrics')
local samples = assert(metrics.new('/work/bot/metrics.json'))
metrics.observe(samples, context, world) -- 每 tick；失败只记录，不影响动作
metrics.target(samples, selected_mob)   -- 无目标传 nil
metrics.event(samples, 'hp_potion', {map_id=world.map_id, platform=platform, mob_template=template})
```

文件为 `schema: 1`、`records` 数组；每条记录是一段窗口内的 `map_id`、怪物所在 `platform`、`mob_template`（未知为 null），`scene_generation`、`window_start/window_end` 是脚本 tick 秒和场景代次，不是跨会话的墙钟。`sample_windows` 是窗口数；怪种行的 `dwell_s` 只计角色停留的平台上，连续两次观察到该怪种的时间；不同怪种的暴露可以重叠，不能相加作为平台总驻留。未观察到怪不等于没有刷怪。`complete=true` 要求整个窗口连续、同场景同平台，且每拍的怪物和掉落列表都明确完整。主流程还要求角色已接地；切图、采样超时、预算跳过或提前退出采集的窗口不算完整。两个空列表也可以完整；完整只说明本端列表的覆盖情况，不证明全图没有怪，也不证明击杀或经验来源。

平台行（`mob_template=null`）另记角色连续有效观察的 `dwell_s`，不依赖怪物列表；`platform_complete` 仅代表该平台时间窗口的有效观察连续，不代表怪物或拾取观察完整。正常平台切换前的已观察部分可参与汇总，跨平台的采样间隔不归入任何平台；掉线、切图或采样超时则排除该窗口。`exp_delta_observed` 是角色经验的正变化，`arrow_delta_observed`、`hp_potion_delta_observed`、`mp_potion_delta_observed` 是相邻可用样本中配置物品数量下降量的累加；它们标注 `estimated=true`、`attribution=platform_window`，不是怪种归因或已确认消耗，可能混入其他来源。角色升级或经验倒退、库存不可读或物品不再可见时，相应窗口字段为 null；库存增加只更新基线，不反推消耗；相邻采样间同时发生补货/拾取和消耗会抵消，未采到的变化也可能被遗漏，所以它既不是首尾库存净变化，也不是消耗总量的可靠上下界。未配置药品、同一物品配置为多种用途也为 unknown。\n\n宿主汇总中的 `platform_observation` 只统计 `platform_complete=true` 的平台行，观测时长达到 60 秒才显示每分钟估计率；各字段单独排除未知窗口；平台经验速率另外要求该窗口 `complete=true`，不完整窗口仍保留原始经验变化。`rate_coverage` 标明每项实际窗口数及分母。拾取率尚无可靠来源，保持 unknown；低样本、暴露与选择偏差仍须人工分析。\n\n`kills` 仅在整个完整窗口的目标覆盖都经调用方确认（`world.metrics_targets_complete=true`）时有值；目标消失、身份或平台不一致都不能当作击杀。已知目标失活仍是估计，并非服务端击杀确认；`kill_time_sum/kill_time_samples` 是选中到估计结束的秒数及样本数。目标经验另需调用方提供可信唯一归因（`world.metrics_exp_attributable=true`），且同一采样间隔内等级不变、经验上升；有一笔无法归属，该窗 `exp` 就是 null。当前 GUI 不具备这两种证明，主流程明确接为 `false`，所以即使 `complete=true`，`kills` 与目标 `exp` 也保持 null，不补成 0。`hp_potions/mp_potions/arrows`、`drops_seen/drops_picked`（按物品 ID）、`damage_taken/deaths/stuck_events` 分列保留原始计数；HP 净下降及死亡仅归角色平台、不归怪种，净下降会被同时发生的治疗抵消。null 是未知，不等于零；调用方必须在有足够证据时才传递事件，按键请求不等于物品实际消耗或拾取成功。`insufficient` 表示击杀未知或少于 5、或驻留不足 60 秒；跨窗口分析应先排除不完整窗口再判断样本量。

调用方在 `observe` 之后、下一采样之前可用 `metrics.visit(samples, {arrival_reason=..., exit_reason=..., collection_policy=..., policy_seed=...})` 显式登记新的一次平台访问；默认会截断此前目标和采样基线；主流程在新平台观察后传入 `preserve_observation=true`，只附加访问元数据并保留新平台基线；上次访问的 `exit_reason` 写入关闭窗口，新的进入原因、规则 ID、种子、`visit_start` 写入新窗口。`entries` 为已知访问中该怪种的首次记录次数，缺少访问事件为 null；它不等于全图访问次数。漏采或切图按不完整窗口截断；未知离开原因不可当正常巡逻。建议使用中性、可复现轮转或随机采样并覆盖可达平台，不要依据当前效率选择，采样不足不能用于推断平台优劣；本模块不实现调度或声称采样公平。`kill_time_sum` 允许目标跨窗口，完整时长归入结束窗口，跨缺口或场景变更不计。

每约 20 秒将已关闭窗口写入 `/work/bot/metrics.json`，先写临时文件再 rename；Windows 覆盖回退有短暂无文件窗口。单文件上限 256 KiB，最多保留当前及 `metrics.1.json` 两代，继续滚动会丢弃最旧一代并发布 `metrics/rotate`；宿主必须定期复制以保存更长历史。采集异常应由接线方旁路处理，不得阻塞机器人动作。宿主可选使用 `python3 tools/farm_stats.py dev/NAME --json` 或给出文件路径做离线汇总；工具不操作游戏，不做目标策略，未确认完整的窗口不进入速率计算。长时研究须定期自行复制数据。

## 动态狩猎热力图

客户端入图后默认运行独立的 `resident-map-heat` 只读会话；无须启动 Bot，动作脚本切换、停止或接管输入不停止它。每角色只有该会话写 `/work/bot/maps/<map_id>.json`。可在角色配置设 `map_heat_enabled=0`，下次登录不采集。用 `workbenches/workbench dev/NAME script status` 查看 `observers`：运行中等待有效奖励时为 `return_reason=awaiting_three_kills`，有效采样为 `return_value=collecting`。

进入新场景先等待，不写该图。在北斗 v1.12 中，采集器只计收到正怪物经验且伴随本人伤害贡献的奖励；**过去 30 秒内至少三份单怪击杀奖励**才打开采样，怪物模板不限。掉血、离开视野、路过及任务/GM 直接发的经验都不计，纯蹭队友经验的提示也不计。奖励包不含怪物对象号或最后一击者；共同击杀中符合本人贡献的奖励可以计入，无法确认的低贡献奖励不计。门槛不足时暂停，换图后重新等三次。达到门槛前的时间和经验不写入记录。

- **站位**使用角色实际接地的平台。仅连续两拍同图、同场景、同站位、同打法，间隔不超过 2 秒且无 tick 超限时，才累计 `dwell_s`。`visits` 每个确认访问在该条件档计一次；短跳或失败观察会断开采样基线，不会靠写盘补计时间或新增访问。
- **经验**使用符合上述条件的怪物奖励，不使用角色总经验差。相邻两拍的奖励累计可读、等级未变且计数未重置时，才将同一间隔加入 `exp_s` 和 `exp_delta_observed`；否则计入 `unknown_exp_samples`，不按零处理。`exp_coverage = exp_s / dwell_s`，`exp_per_minute = exp_delta_observed × 60 / exp_s`，有效经验时长达到 60 秒才返回估计率。有效零经验与未知不同。
- **交战观察**位于 `targets[目标平台号]`。角色站 A、选中位于 B 的目标时记录 A→B 的样本和怪种，目标只出现一拍也可以计入。只有前后两拍仍选择同一对象、目标平台也未变化，才累计 `hp_drop_percent`（下降百分点之和）和 `hp_drop_samples`。目标位置是交战时的怪物位置；下降不等于命中或击杀，缺样不补算。目标平台没有经验字段，即使只有一个目标也不把角色的经验增量分配给它。

Lua 读取最小示例：`context` 是当前 tick，`config` 是当前狩猎配置，`graph` 是按同一场景的导航数据构建的 `lib.terrain` 图。

```lua
local map_heat = require('legacy.lib.map_heat')
local key = map_heat.context(context, config, graph)
-- 可选：仅在动作脚本拥有确定的狩猎打法时发布注记。
if key and context.game.heat_sample then context.game.heat_sample(key, selected_object_id) end
local platforms = assert(map_heat.read('/work/bot/maps', map_id, key))
local observed = platforms[('%d'):format(platform_index)]
local exp_per_minute = observed and observed.exp_per_minute  -- 未知或不足为 nil
```

常驻观察器不猜测打法。Bot 在普通狩猎时提供短时有效的打法与目标平台注记；没有注记（例如手动或独立任务狩猎）则进入独立的 `unclassified` 条件档，读取时同样传入 `{attack_mode='unclassified'}` 作为 `config`。条件键隔离角色、十级等级档、具体职业、已观察到的武器模板和主攻技能等级、攻击配置、平台几何及采集版本；旧版角色总经验数据不会混入新版怪物奖励档。条件不足时不采样；读不到匹配条件时返回空表，不回退到其他角色或打法。`last_sample_day` 是最近样本的 UTC 日序号（Unix 秒除以 86400 向下取整）；样本来自当前采集策略，在比较前仍应考虑覆盖、位置暴露和采样偏差。

文件 `schema=1`，形状为 `contexts[条件键].platforms[站位平台号].days[UTC 日序号]`，桶内为经验和 `targets` 聚合。约每 10 秒发布快照，离开访问也尝试结算，外部取消或退出无最后一拍时可丢失未落盘区段。仅保留当前 UTC 日与前 13 日，读端也过滤过期；一次重访不会复活旧样本。每图最多 3 个条件档，每个站位→目标日桶最多保留 8 个怪种，单文件不超过 256 KiB。写入失败限频发布 `map_heat/error`；格式损坏报告后从空快照继续。快照先完整写临时文件再替换，Windows 回退替换期间可能短暂读不到文件，但不会读到半份 JSON。遇 `recovery_required` 先保留并核对对应 `.bak`，再恢复有效快照。

## 运行时预算

bot 主循环以 `@tick.budget_ms 1000` / `@tick.overrun skip` 运行（默认 100ms / abort）：GUI 宿主的调度、换图规划、状态与指标落盘叠加时实测单次回调可到约 600ms；skip 在超限时只中断当次调用并保留会话，避免 200ms 的 `tick_overrun abort` 让长跑机器人直接停下。1000ms 以下慢帧不会增加 `tick.overruns`，但仍进入 `max_resume_us` 和 session phase profile；不能用 `overruns=0` 证明性能正常。

主循环通过 `context.tick.profile_mark` 把墙钟时间标记为 `metrics/world/poll/supply/terrain/idle/hunt/follow/travel/publish`，未进入首个标记的时间归 `entry`。`script status` 的 `tick.session_profile` 按当前会话累计 samples、总耗时、峰值和固定 histogram；正常返回、错误和 overrun 都会收尾，且不增加文件写入。该数据用于定位后再分帧或收敛热路径，不改变 1000ms 预算。当前仓库没有通用 bot 自动 watchdog；持续卡死或宿主失联仍需外部监督，不能把放宽预算或 skip 当作性能修复。

## 离线测试

从仓库根目录运行：

```bash
bash bot/test/run.sh
```

脚本使用仓库固定的 Lua 子模块编译 Lua，并执行接口、默认值、入口与测试辅助脚本语法检查；`test_io.lua` 使用假文件系统检查队列回执、状态 JSON、状态机、世界投影和事件轮转，同时校验合成和真实捕获地图几何 fixture。生存用例检查入口唯一依赖、0.2 秒调度、最小 HP/MP/背包投影、`stop("owned")`、地图绑定交接信号及拆分主会话不重复用药；托管主控用例用共享 hosted 假上下文（`plugin_root`、`context.plugins`、`bot.sessions` 事实、会话状态与 shared/events 骨架）检查会话事实发现、会话缺席时只安全停手/放键、旧注入字段不回退、旧 Runtime 缺插件 API 时一次性事件与停手、常驻投影与世界访问观察。行为相位用例经 `bot/legacy/test/fixtures/phase_frame.lua` 直接驱动 `legacy.lib.hunt_phase`/`legacy.lib.follow_phase`，保留原巡逻/战斗/击退/绳梯恢复覆盖。行为与养成仲裁用例用真实 `legacy.lib.arbiter` 模拟主控、假总线校验裁决 payload 只含标量，覆盖未授权不提交、grant 后下一 tick 提交、同 `request_id` 续租、紧急 item 槽共存、撤销释放、授权等待恢复与回退开关。动作代理用例用插件会话与主控会话共享假总线、真实 `legacy.lib.arbiter` + `legacy.lib.action_executor`，覆盖 item 槽动作经主控执行的完整链路、租约不匹配/未授予/过期不执行、`release_item` 免租约、非法 op/slot/request_id 拒绝、`action_proxy=0` 回退、请求发布失败与主控缺席的降级及限频审计；切片 2 另覆盖 equip/auto_ap/skill_up 事务槽的主控执行、字段与槽位声明校验、AP worker 经代理提交与等待观察、发布失败本地回退、租约缺失不绕过仲裁并撤掉 receipt。统一外部意图入口用例用真实 `legacy.lib.arbiter` 模拟主控外部通道、假总线校验事件 payload 只含标量，覆盖 latest-only 覆盖回执、紧急事件不打断、强制切换、来源识别、TTL 过期、`external_intake=0`/无事件总线回退、邮箱来源白名单与 main 接线。命令事实用例用伪 shared 与伪总线检查逐 kind 恰好一条 `command.<kind>` 事件且为浅层标量、`bot.command_state` 字段集合与签名去重、行为命令映射逐 kind，以及 main 只保留 `legacy.lib.command_facts` 调用且事件发布先于 Intake 结算。同 ID 多实例、未来/未知装备保护、战斗与安全锚点门禁、unknown 防重发、SP=0、转职、跨阶累计上限、四转未学／master 卡点跳过及无参数 AP 请求保持覆盖。成功时包含以下输出：

```text
bot io/state/world tests ok
survival sidecar tests passed
action proxy tests passed
scheduler tests passed
hosted controller contract ok
AP guard tests passed
skill template tests passed
skill allocator tests passed
bot smoke ok: 38 modules
```

## 测试辅助脚本

`bot/test/capture_terrain.lua` 只读取当前 GUI 场景的 `context.scene.terrain.navigation`；需在地图 `102000000` 执行，运行前由角色准备步骤创建 `/work/bot/fixtures/` 目录，脚本生成 `/work/bot/fixtures/map_102000000.lua`，供审阅后复制为仓库夹具。夹具只保留地图代次和静态导航几何。

`bot/test/owner_drive.lua` 是 owner 移动试验脚本：向右 2 秒、向左 2 秒、原地跳一下，再循环；不攻击、不拾取、不使用物品。将其复制到 owner 角色的 `/work/scripts` 后，以 CLI 的会话期限运行，例如 `script run owner_drive.lua --seconds 10`。`--seconds` 由 CLI 控制，当前全局默认 30 秒；脚本文件不能单独覆盖该默认值。

这些测试辅助脚本不会自行启动机器人；行为以各模块及实际场景验证为准。

## 手工试用工作台脚本

将试验脚本放到所属工作台的 `scripts/`，用 `script run 路径` 或 `script start 路径` 显式运行。测试完整目录包时另取目录名，保留已有工作台脚本；试用结果不会替换公共包或影响下次自动启动。
