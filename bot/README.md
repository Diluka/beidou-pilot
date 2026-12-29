# 伴游机器人 Lua 包

[Agent 主控](agent_main.lua)负责指令、当前目标、维护交接和会话监督。[调度器](agent_scheduler.lua)协调[移动](agent_movement.lua)与[战斗](agent_combat.lua)执行体。工作台指定任务和只读热力观察各有独立入口；它们不启动额外的常驻主控。

## 启动和停止

先按[工作台指南](../workbenches/README.md)准备资源、绑定已有角色。**入图后主控就可能开始维护，无需等你下达狩猎指令。** 新工作台默认允许买卖装备、购买宠物和消费游戏点券。只想在当前地图刷怪，先在 [Web](../web/README.md#创建工作台与托管设置) 保存「仅狩猎」，或从仓库根目录执行以下示例（会替换该工作台的托管组合并清除四转目标）：

```bash
tools/botctl settings dev/NAME --save '{"enabled":["hunt","potions","buffs"],"targetJob":null}'
workbenches/workbench dev/NAME open
workbenches/workbench dev/NAME script status
tools/botctl ready dev/NAME
workbenches/workbench dev/NAME quick hunt
tools/botctl targets dev/NAME
workbenches/workbench dev/NAME quick idle
```

- 已启用邮箱的角色每次运行在确认入图后自动启动一次。手动启动用 `workbenches/workbench dev/NAME script start` 或 `tools/botctl start dev/NAME`。缺少主控或执行体时检查镜像；请求结果不明时先查会话，不能重复启动。指令、状态与事件在 `/work/bot`，临时脚本在 `/work/scripts`，公共包只从镜像的 `/opt/beidou-pilot/bot` 装载。
- `tools/botctl status dev/NAME` 查看投影，`tools/botctl logs dev/NAME` 查看日志。`quick idle` 结束目标，主控仍可继续维护。主控异常退出时，只有当前角色 `action_idle=true`、命令空闲或已结束、所有动作会话终止且 `control_released=true`、`held_keys=[]` 时，才会返回 `status=idle`、`manager_running=false`。未确认不等于可以继续提交。
- `tools/botctl stop dev/NAME` 停止已识别的 Bot 并核对放键，`workbenches/workbench dev/NAME close` 关闭所属客户端。`ready` 返回 `legacy_bot_running` 时只查看、停止或关闭，不再向旧实例投递。返回 `unknown_script_running` 时先用 `script status` 确认归属，再按授权用 `script cancel --session SCRIPT_ID` 精确停止。
- 升级或回退都先确认原实例停止、没有未决操作，再用 `open --ref COMMIT` 启动对应镜像。保留原工作台、私有配置和历史凭证；切换版本不会把未确认交易变成可重试请求。

`tools/botctl send dev/NAME --kind KIND` 支持 `follow`、`hunt`、`stay`、`status`、`stop` 和[纯机器人队长报名 `kpq`](#废弃都市组队任务)；跟随时加 `--target 角色名`。宿主通过 `queue/slot1.cmd` 至 `queue/slot8.cmd` 投递，按请求号查看 `queue/done/` 或 `queue/rejected/` 中的回执。命令被接受不表示动作已完成；实际到达、击杀和收益另查客户端。自动化脚本优先用[工作台快捷操作](../docs/CLI.md#当前角色的快捷操作)，无需自行组装邮箱文件。

## 按角色设置托管

`tools/botctl settings dev/NAME` 查看已保存的组合，客户端未启动也可用。加 `--save` 提交完整 JSON：`enabled` 只列要开启的键，**没列的全部关闭**；`targetJob` 是[四转职业 ID](#新版职业模块) 或 `null`（清除目标）。保存会准备角色邮箱，与 `tools/botctl install dev/NAME` 一样启用下次入图自动启动，不会立刻发起狩猎。

| 预设 | 开启的模块 |
| --- | --- |
| 仅狩猎 | `hunt` 狩猎与攻击、`potions` 使用已有恢复药、`buffs` 施放已学增益技能。使用现有弹药，不吃增益药，不补货、不清包、不成长，死亡后停手。 |
| 自动练级 | 在仅狩猎之上加 `restock` 补货、`ap` 能力值、`sp` 技能点、`advance` 转职、`revive` 复活、`return_trip` 返程、`refuge` 避险、`metrics` 狩猎统计、`map_heat` 地图热度。 |
| 全权托管 | 以上全部，加 `buff_items` 增益药、`sell_items` 出售杂物、`sell_equipment` 出售装备、`buy_equipment` 购装、`equip` 换装、`pet` 宠物管理、`pet_buy` 购宠、`cash` 点券消费、`rewards` 领奖、`travel` 跨图移动与换频道、`paid_travel` 付费传送、`scroll` 使用回城卷、`party` 组队与跟随、`coordination` 协同狩猎、`chat` 聊天指令、`quest` 快捷任务执行。 |
| 自定义 | 任意其他组合。比如在仅狩猎基础上只加 `restock`，就能补药和弹药，不出售物品、不加点。 |

**所有预设（含「全权托管」）都不含 `manuals` 兑换指导书和 `expand` 扩充消耗栏。** 要使用[闲时补药与扩格](#闲时补药与扩格)，选好预设后单独勾选所需项目；扩格还要开启 `cash`。

启用即授权，预设与逐项设置效力相同。自动维护、Web、CLI 和聊天发起的 Bot 动作遵守相同开关；启用不绕过预算、装备保护、角色核验或生命安全检查。关闭模块后不再发起该项新动作，已经提交的交易、加点等仍先核对，不重放。停止和放键始终可用；玩家本人在原版客户端的操作不受限制。

设置按分区和工作台写入角色 `bot/config.conf`。每项 `manage_<键>=1` 开、`=0` 关。新旧工作台缺少 `manage_manuals` 或 `manage_expand` 时对应项默认关；其余项缺失时沿用对应旧开关，均未设置时默认开。保存完整组合会覆盖全部托管开关，保留其他配置。例如旧 `resident_condition_enabled=0` 对应关闭恢复药、增益技能、增益药和复活，`resident_equipment_enabled=0` 对应关闭换装和出售装备。旧购装配置见[清包与购装](../tools/BOT_SUPPLY.md#新版清包与购装)。升级时先核对实际组合，尤其是过去没有独立开关的项目。

自动启动、手动启动、重启和交接恢复均先读取设置。运行中保存后，核对 `tools/botctl ready dev/NAME`：只有 `ready=true` 且 `management` 与 `settings` 的 `revision` 一致，才确认当前主控已采用这组设置。没有新鲜回报时先查会话和镜像版本，不能把保存成功当成已切换。

## 废弃都市组队任务

**玩家当游戏队长，带 2 或 3 个 Bot。** 所有人 21～30 级，在同一频道的废弃都市组队。每个 Bot 都要在报名之前启动新版主控，开启 `party`、`coordination`、`chat`、`quest`、`hunt`、`travel`、`rewards`。建议同时开启 `potions` 和 `buffs`，带足药水、弹药，装备、消耗和其他栏各留空位，收起会自动拾取的宠物。`rewards` 也会管理城内奖励，等日常领奖等交接结束再报名。

1. **你找拉克里斯报名即可。** 队员从城里实际进入第一关时自动暂停跟随或狩猎，无需发 `#跟随`、`#狩猎` 或副本指令。中途才启动主控不会接手。
2. **首关可以一起打怪，捡了优惠券也可以整叠丢给队员。** Bot 各自找克鲁特领题，按自己的背包总数收券。比如还差 1 张却捡到 10 张，就扔回 9 张，下一位缺券的 Bot 捡到后也这样处理。够数的只帮打，不再捡券。
   - 队长和队员各自比较在哪里能更快推进下一个目标。用本人本关的接战速度作参照，再看各台的赶路、进展、损血、掉台和恢复时间。掉到不能接战的平台后，回绳的时间也算恢复成本。队友在场且怪物血条确实在下降才考虑让位。没有合适的台可以等，不要求试遍所有台。
   - 在绳底遇到施法等动作没跳起来，会先松跳键，等空闲再试。从地面或低台抓住中绳后，横坐标还差几像素也会继续攀爬或选台。爬中绳取券时，确认目标台的券已消失就重新选路。去右侧低台从上层重叠处下跳，不横跳跨越缺口。落错台后，按实际空跑时间暂缓为同一张券绕路，顺路能捡仍会捡。
   - 直接跳去打怪前，若上次落脚处被挤占，最多等上次失台恢复那么久，有券可取就先去捡。暂让接战不妨碍通行、捡券和交证，危险时先等恢复。
   - 离台前会检查当前位置能打到的怪。同台、隔台一起选，优先顺着当前朝向出手，不为隔台攻击走向边缘。转身后复核射程；目标走远或持续没有进展就重新选路。缺券时仍先捡券。
   - 用 `script status` 查看副本会话日志里的“废都选台”“废都等落点”“废都隔台”和“废都结算”。隔台日志只表示提交了攻击意图。进展按观察到的目标血条变化估计，开启 `metrics` 时还会参考本人贡献奖励（取较大值，不累加）；`?` 表示缺少证据。它不代表本人击杀数或队伍券数。
   - 连续 30 秒没看到可捡的券、持券数也没变时，Bot 会在队聊说“我还差 2 张优惠券（8/10），暂时没看到能捡的。”同一缺口只报一次。
   - 全部收齐才集合换证。请站在克鲁特身旁，等队员逐一当面丢证，自己捡起每一份。三人交 2 张、四人交 3 张，你找克鲁特交齐后过门。
3. **绳子、平台、木桶各先找克鲁特领题。** 四人局你留在机关外；三人局你也要占一处，Bot 尽量配合你当前的位置。看队聊提示，站稳后由你双击克鲁特检查。错题后等大家换好再检查，需要你换位置时会提示。首关和机关关开门后，Bot 错开过门：首位先走，后面的人确认前面的队员都已离开原图两秒再过。换图后重新确认全员到齐。
4. **末关全队打怪收齐 10 张通行证。** Bot 在平地上持续朝同一方向走、动作空闲却两秒没有挪动时，会短暂松开一次方向，再按当前位置和目标继续走。回克鲁特旁亲自捡起队员交来的证，凑齐后提交。交完再对话一次领自己的奖。各人单独领奖，在奖励图和退场图分别找内拉回城。等所有队员回城再解散。

**中途放弃**：你是队长时，保留队伍，直接找内拉确认离开。仍在执行本局的 Bot 进入退场图后会自己找内拉回城。先发 `#停止`、直接解散或 Bot 已因异常停手时，可能需要手动带它回城。

纯 Bot 队伍把实际队长移到拉克里斯身旁（200 像素内），只对队长执行一次 `tools/botctl send dev/NAME --kind kpq`。队长通过队聊核对成员准备情况后报名。回执表示接单，入场以全队实际换图为准；不因没有弹窗就再次报名。

`tools/botctl status dev/NAME` 的 `kpq` 记录当前阶段、券证数量和停止原因。正常回城后仅恢复仍适用的原目标。原本跟随队友的 Bot 如果先回城，会在城里等对方出现再跟上，不会尝试寻路回奖励图。`#停止`、工作台待命或其他有效新目标可打断本局；更换队长、名册变化或关闭所需权限也会停止，不会在同一局自动重启。未确认的丢证、交付和领奖不会补点。异常时请先核对角色、队聊、背包及窗口，必要时正常退出后重新组队。

## 新框架的游戏聊天指令

开启 `chat` 且新版主控运行时，可直接私聊机器人或在队聊发送指令。每个收到固定指令的机器人独立处理，**指令只私聊回复发件人**。从 `#帮助` 查看当前可用指令；[全局别名](../workbenches/README.md#全局游戏聊天指令别名) 在下一批消息生效。

如果 Web 另行启用了[私聊与队聊应答](../web/README.md#可选私聊与队聊应答)，`chat` 也允许将原对话最近 32 条消息交给配置的模型。指令和回执只作为下次普通聊天的背景，不触发模型；私聊回执不进入队聊。台词只回原私聊或原队伍。自然语言不能让角色执行动作，模型不可用时不影响原指令。

没有 Lua 脚本接收时，原版游戏仍正常显示聊天，但机器人不会回复或执行，也不会等主控启动后补做。已受理的异步服务回信仍可送达。

| 聊天示例 | 结果 |
| --- | --- |
| `#位置`、`#状态`、`#技能` | 查看地图、当前活动、角色读数或已学技能；不改变目标。私聊短问句如“在哪”也能查询位置。 |
| `#跟随`、`#跟随 小明` | 不带名字就跟随发令者，带名字只跟随指定角色。异图时先找人，靠近后仍会继续跟随。英文为 `#follow`。 |
| `#打猎`、`#停止` | 开始当前地图的持续狩猎，或撤销当前活动回到待机。回复受理不代表已经打到怪。 |
| `#复活` | 和角色状态管理共用普通复活；确认同角色恢复才回复成功。 |
| `#补给` | 需要常驻主控与商店资料；由补给服务另行回传结果。 |
| `#任务` | 只查询任务列表；带 ID 或名称时提示用法，不会启动任务脚本或中断当前动作。 |
| `#频道 2` | 提交切换到显示频道 2 的请求；取值 1～20。 |

小明要机器人来自己身边，发 `#跟随` 即可；要它改跟小红，发 `#跟随 小红`。机器人仍向小明回信。发 `#停止` 可结束跟随。找不到人或走不通时停止并告知发令者，不自动换频道。

常驻主控跨图跟随与指定地图移动共用选路。开启 `paid_travel` 后，私聊、队聊的跟随都可能花费游戏金币：只有能缩短路线才选超级传送，等长优先不付费。`scroll` 允许在已验证路线使用通用回城卷，保留 10 张。消费前再次找人；每段落图后重查目标，重新见到目标前最多付费传送一次。限时主控只走普通门。

`#状态` 显示跟随对象；`tools/botctl targets dev/NAME` 的 `follow` 记录目标、阶段和停止原因。宿主可用 `tools/botctl send dev/NAME --kind follow --target 小明`，必须显式给出角色名。详见[持续跟随](../docs/BOT_EXECUTION_MODEL.md#持续跟随)。

## 新框架的角色维护与补给

常驻服和隔离开发服的新版无限期主控按已开启的项目独立检查需求，串行推进当前目标。**同时开启宠物管理、购宠和点券消费时，无宠角色可能在登录后按整套预算消费游戏点券。** 已有宠物只核对激活和续穿已有套装，不追加购买。配置宠物药栏还需开启用药。同版服务共用 Bot 选店资料。开店后由同一主控逐笔清包和购买普通物资，成交核实后才继续。开关店、定向购装、逐组充值与买组、宠物窗口和脚本中心仍在放键后交接。遇到意外探索说明页，自动结束并继续原目标。具体运行界限见[新执行模型](../docs/BOT_EXECUTION_MODEL.md#常驻维护与跨图导航)。

**补货、出售杂物、出售装备、购装和换装分别控制。** 装备、消费、其他栏中某栏至多剩三格且有允许出售的物品时，即使不缺药也能触发清包。清包不按回收价挑选，允许零价成交。查看 `maintenance` 的 `equipment`、`protected_equipment`、`equip_free`、`consume_free`、`etc_free`、`cleanup_candidates`、`commerce_error`，以及 `agent/equipment`、`agent/trade` 事件。购装预算与清包上限见[新版清包与购装](../tools/BOT_SUPPLY.md#新版清包与购装)。

## 新版角色状态管理

死亡先停手放键。只有开启 `revive` 才允许自动复活或 `quick revive`；主控已在复活时共用同一笔结果。只在同角色 HP 回正、地图和位置有效时确认复活。原本待机就继续待机。另开 `return_trip` 且仍允许狩猎时，死亡时仍在执行的狩猎可在恢复后重建，常驻主控能经普通门户返程，不为此付费传送或使用回城卷；生命未超过原下限、无路、被停止或已被替换时不恢复。一次性移动、攻击不重放。

生命低于 60%、法力低于 30% 时，按当前缺口选背包已有的纯恢复品。增益按已学等级读取，区分防御、战斗与收益；已有属性逐项不降且至少一项变好才施放。施放技能会短暂停下移动和攻击。用药核对库存与实际恢复，技能核对实际增益。`state.json` 的 `condition` 和 `agent/condition` 事件分别显示最近状态和动作结果。适用范围见[执行模型](../docs/BOT_EXECUTION_MODEL.md#角色状态管理)。

普通 Hunt 只在近期有两次可比的大幅回血、没有自身用药或群疗干扰、同场唯一可见队友仍在保守治疗范围且资源变化与治疗相符时，才按实收间隔估计下一次覆盖。生命余量能承受近期损血、预计恢复足以回到补血线且即将到来，才在原红药提交前复核，最多 0.5 秒，不续期。再次受伤、异常、支援读数失效或回升不足立即按原规则用药。`agent/potion_support` 事件记录复核和收尾；既不证明对方正在施法，也不把回升归功于指定技能。独猎、补蓝与解药不等支援。

增益药（`buff_items`）和增益技能（`buffs`）各自独立。两者都开时，背包已有的常见掉落增益药和技能一起比较，同等效果优先技能，不为增益单独拾取或采购。万能疗伤药只解中毒、黑暗、封印、诅咒、虚弱和减速；本人的解药不会为队友可能施放净化而推迟。喂宠和角色用药不会同时占用物品槽。

## 新框架野图待机

开启 `refuge` 后，Bot 默认在同一场景连续空闲 **5 秒** 后自动寻找待机位置。启动时没有任务、任务结束或 `quick idle` 停止后都会开始计时。需要更长的停留时间，可在角色 `bot/config.conf` 设置 `idle_refuge_delay=15`（秒）。再次停止会撤销避险移动并重新计时，新任务可随时抢占。

脚下平台已安全就原地待机，否则先找可达的安全平台，再考虑有顶部出口、距端点、平台交点和怪物足够远的绳内点（`idle_rope_clearance`，默认 50 像素）。无怪且无刷点、观察不足或没有可用位置时放键等待，不主动攻击或跨图。查看 `agent/idle/refuge` 事件了解选点和复核结果。这里的安全只指降低普通地面怪的接触风险，详见[执行模型](../docs/BOT_EXECUTION_MODEL.md#野图待机)。

没有刷怪点不代表安全。选点还要排除地面怪能走到、掉落到或可能从邻台碰到的位置。避险不会借带跨图门的绳梯中转或停留。到位后第一次观察到 HP 下降就撤销安全确认；再次在同一平台或绳上站定后损血，即使中间离开、回血或隔了较长时间，也会记录 `repeated_hp_loss`，本调度会话在当前场景内排除该处并改选。途中损血不算在目的地。HP 下降是受击的间接证据，不能区分所有扣血来源。

## 新框架全图狩猎

Web「战斗 → 全图狩猎」与「狩猎」共用当前地图的持续任务。可多选主攻类型，或用 `quick hunt --mob-ids 100101` 主攻蓝蜗牛。新刷出的同类自动纳入，没有时等待或探路。只为主攻类型转场，不禁止清理挡路怪或群攻顺带打到其它怪。区域连续和区域锁定也支持类型偏好，但不改变原有范围和结束条件。

单攻、群攻各可指定一项，缺少其中一项仍可狩猎；两栏都留空才自动选择。例：`workbenches/workbench dev/NAME quick hunt --skill-id 2001005 --area-skill-id 2111002`。群攻只按本拍能覆盖的实际对象数切换，不为增加覆盖数主动走入怪堆。双飞斩和魔法双击仍是单攻。

全图狩猎优先接着打同台前方的怪，换场同时比较怪数、路程、换层和折返。转场和寻找站位时都能顺路清障。弓手和弩手按需加载同一套技巧：单怪贴身就持续给原攻击意图，拉开后优先接射同一只，多怪再评估站位。弓用弓矢，弩用弩矢。只有已核验拳套的双飞斩尝试同台初升跳镖，不能把导航跳跃转为战斗跳跃。

飞行怪按可达的攻击站位参与选场，不需要脚下有平台。只使用本端怪物动作确认的 `can_fly`，不按地图、模板编号或短时离地猜测。战斗和沿途防御都要在出手前核验本拍受击框与技能条件，不会为了抓住一个飞行目标而打断跳跃、爬绳或过门。

在已入图并启用新框架的开发角色上运行 `workbenches/workbench dev/NAME quick hunt`，用 `tools/botctl targets dev/NAME` 对照 `hunt.request_id`、`phase`、`version`、`reason` 和 `attacks`，用 `workbenches/workbench dev/NAME quick idle` 停止。`accepted` 只表示受理。默认转场沿途防御、自动选技，HP 不高于 30% 停止；自动恢复不降低狩猎安全线。详见[指挥与反馈](../docs/BOT_EXECUTION_MODEL.md#持续狩猎)。

### 单角色狩猎分析

开启 `metrics` 后，主控在全图 Hunt 期间自动采样，独立于组队、协调和网页。选中工作台后展开「狩猎分析」，或用 `tools/hunt-stats dev/NAME` 查看本轮与近期历史。按有效区间比较经验、阶段、移动和平台分布，不将怪物消失当作击杀。详见[采样和统计口径](../docs/HUNT_ANALYSIS.md)。

### 同图分区狩猎

[Web 工作台](../web/README.md#协调器) 启动后自动分别协调常驻服和开发服，不需要预设工作台或队伍。不使用 Web 时也可单独运行 `tools/botfleet run dev`。像平时一样在游戏中组队，让角色各自启动新版 `quick hunt`；也可以先开猎再组队。服务自动找到同队、同图、相互可见的 2～6 个本地狩猎角色。不同队伍互不合并，真人和未开猎队友不占分区。`tools/botfleet plan dev` 只读预览，`tools/botfleet status dev` 查看各队各图是否已进入 `steady`。详见[启动和升级](../docs/BOT_COORDINATION_SERVICE.md#31-操作者入口)。

Web 新队伍默认「自动分工」。各角色开启狩猎、协同、统计和组队托管后，正常组队、开猎即可，不用填名单、划区域或预选战术。只开启「仅狩猎」不会自动打开统计和协同。全程可单独停止成员；计划不能代替角色开猎。

**自动分工给出建议，角色自己选路。** Web 在全员上报 `advisory_version=1` 后，先用等宽建议积累基线，证据充分后可试行平台建议。切换仍先撤旧、停手和放键；激活时 `coord.conf` 的 `advisory=1` 表示建议。移动与战斗执行体都确认后才回 `active`，表示已收到，不表示人已到位。旧端或未带标志的分区沿用原硬范围，升级时要核实全队版本。

建议不限制站位、选怪、探路、沿途防御或战斗中的改道。越线不会触发停手或回区。没有建议时照常全图狩猎。只有本来就要选下一群、两边都需出发时，才考虑建议区内的可行怪群。用原有半秒重扫间隔判断路程是否相近：预计耗时和计入换层、转向的原分各相差不超过半秒，覆盖不减，已有实收、风险和团队投入判断仍优先。

有建议且需要选场时，`events.jsonl` 的 `agent/hunt/advisory` 对照同一次扫描的本地首选 `local_*` 和建议区首选 `advised_*`。`platform`、`x` 表示怪群窗口的平台和中心，`count` 是有可行接战点的怪数，`eta_ms` 是预计接战耗时。`matched` 表示本地首选就在建议区，`available` 表示建议区有可行窗口；`chosen` 指向实际选用的一方，`reason` 解释一致、同档采纳、可原地接战、本地更优、团队判断或缺少候选。连续无场只记一次 `none`。这些事件不代表实际收益，狩猎样本格式不变。

**手选分区约束行动。** 「等宽分区」固定无缝主区，本区没有合适目标才从本区补打切线另一侧最多 20 像素的怪。「经验优先」沿用整平台预演，实际落到责任区内才确认到位，不可达或入区超时会拒绝本轮分工。站位、清障和探路不扩大范围。路径允许借道，群攻可能波及邻区。固定平台不补打邻区；只在责任平台接地时对区内地面目标出手，跳镖和飞行怪不参与。「自由行动」撤销分区，保留原本的 Hunt。

平台分工要求本端上报 `platform_version=1` 和地形版本。认领、撤销仍用 `schema=2`；平台激活用 `schema=3`，以 `terrain_version` 和 `platforms` 取代旧的 X 分区字段。`platforms` 是逗号分隔的 `平台号:左界:右界` 整数闭区间，同一平台只列一次，最多 480 字节。建议和固定分区都要核对地形版本。离队、换队、解散、停止服务或租约失效时，仍有效的狩猎恢复独立选场。参与者变化后自动重新分区。`quick idle` 单独叫停一人；要始终独立，关闭该角色的 `coordination` 托管开关。

## 工作台指定任务

用 `workbenches/workbench dev/NAME quick quests` 查询任务；执行用 `workbenches/workbench dev/NAME quick quest ID`，也可指定精确任务名。查询不接管角色，执行需开启 `quest`，不要求已启动 Bot。需要操作时先取得实例控制租约；如有公共主控，先停止主控，再停止其执行体，确认控制释放且没有持键。用户脚本或未识别的占用会阻止接管。结束后不自动恢复旧目标。

[任务编排器](../cli/beidou_pilot/quest_supervisor.py)依任务资料和背包缺口调用[任务脚本](quest/)：跨图、接近 NPC、指定目标战斗、收集、使用任务物品、交互后移动核验和低补给避险。`quest.conf` 的 `item_targets` 记录各物品所需总数，只有仍缺少的任务物品才作为拾取目标。普通 Hunt 不主动拾取，不能代替任务收集；宠物自动拾取另计。

任务战斗选项在角色 `bot/config.conf` 中：`attack_mode` 默认 `melee`，可选 `ranged` 或 `skill`（须给出已学的 `attack_skill_id`）；可选 `skill_mp_cost`、`min_range`、`hp_item`、`mp_item`、`pot_hp`、`pot_mp`。任务单独指定的 `heal_item` 优先。低补给时尝试到达安全停点，不能把尝试当作已脱险。结果按任务、背包、地图和脚本终态确认，未知时查看现场，不重放。

## 目的地和恢复

`quick move map MAP_ID` 明确前往某张地图；`quick move point 名称` 读取角色 `bot/targets.conf` 中的同图地点，格式为 `地图号:point:名称=x,y`。移动目的地不会变成练级图绑定。自动补给和死亡恢复只按被打断且仍有效的目标判断返程；更换或停止目标后不再恢复。用 `workbenches/workbench dev/NAME quick supply` 请求当前主控补给，核对 `completed` 或 `partial`。不可确认时核对实际库存、金币与收据。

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

任务低补给时由 [safe_spot.lua](quest/safe_spot.lua) 尝试同图避险。宿主分析结果不能代替实际落点与放键确认。

限制：

- 怪物模型使用静态刷怪点和当前场景怪物的平台归属，未建模怪物巡逻范围 `rx0/rx1`、跳跃、爬绳、瞬移或召唤；地图存在这类怪物时，安全结论不保证。
- 刷怪点无法定位到平台时按全图不安全处理；地图只有 `link` 引用、没有本地 footholds 时工具直接报错。
- 玩家模型不建模墙和头顶平台对跳跃的遮挡，也不单独推导 `horizontal_jump`/`downjump`；不能据此推断实际路线一定可执行。
- 分析只针对当前地图和当前时刻，不计算跨图、出租车/船等脚本交通。

## 新版职业模块

`sp` 和 `advance` 只要有一项开启，就需要指定**一个冒险家四转职业 ID**。只开 `ap` 不需要目标。可在 Web 选择，或在工作台的 `bot/config.conf`（容器内 `/work/bot/config.conf`）填写，例如：

```ini
target_job=112
```

这条配置同时指定英雄职业链 `0 → 100 → 110 → 111 → 112` 和每阶段技能目标。其他选项：圣骑士 122、黑骑士 132、火毒魔导师 212、冰雷魔导师 222、主教 232、神射手 312、箭神 322、隐士 412、侠盗 422、冲锋队长 512、船长 522。启动时若需要目标但缺失、重复、格式错误、目标非四转或已经走上其他分支，主控报错，不启动执行体。修正后重新启动。

开启转职后，角色达到或超过等级门槛时，主控自动停手，等执行体释放输入后交接给 [quick advance](../docs/CLI.md#共用快捷服务)。法师一转 8 级，其余 10 级，后续 30、70、120 级。每次只选下一阶。转职后自动续启主控，按实际职业和当前权限重新判断。无需转职时，按各自开关先用原版自动分配剩余 AP，再按同一职业模板逐点分配 SP。初心者不提前分配本职业的点数。

**野图转职前先避险。** 角色受击后镜头会跟随击退，可能导致脚本中心按钮位置变化。转职时暂停狩猎，立即复用[野图待机](#新框架野图待机)寻找安全平台或绳内点，连续两次复核位置不变且未掉血后才交接。`idle_refuge_delay` 仅控制普通待机。`profession.reason=advance_refuge` 表示正在准备；没有可用位置或观察不全时不打开菜单，继续复核，可用 `quick move` 指定位置。无怪且无刷点的地图直接交接。普通升级只需短暂放键分配 AP、SP，不为加点绕路。

`state.json` 中的 `profession` 给出目标、职业、等级和当前处理状态。转职和加点提交前分别保存 `growth-advance.receipt.lua`、`growth-ap.receipt.lua`、`growth-sp.receipt.lua`；结果不明只观察，不用再次提交来试探结果。已有其他对话或商店时等待，不代选其他页面。加点短暂停止移动和战斗，不重建会话；转职后主控会话 ID 会变化，查看当前状态请用 `tools/botctl status dev/NAME`。

## 自动签到与在线奖励

开启 `rewards` 后，角色每天自动签到一次，账号在线奖励按 **10、30、60、120、240、360、480 分钟**逐档领取。以脚本中心显示的今日累计时长和已领标记为准，重登后也能补领已达标的档位。北京时间零点开始新的一天。新人福利可[单独领取](../docs/CLI.md#共用快捷服务)，购宠预算不足时也可能触发领取。

职业操作优先。角色存活且对话、商店空闲时，主控保存当前目标、停止执行体并放键，宿主一次只处理签到或一个档位，结束后续启。领取期间移动和战斗会暂停，主控会话 ID 会变化。请为签到留至少一个消耗栏空位；背包不足时推迟五分钟检查，不会清包。时长不足时按还差的分钟数安排下次检查，不持续打开菜单。

`state.json` 的 `rewards` 显示当日签到 `daily`、按分钟索引的 `online`、最近一次菜单时长 `online_minutes`、最近结果 `last` 和下一项的 `next_at`（Unix 秒）。`events.jsonl` 的 `agent/reward` 记录各次结果。`claimed` 表示实际到账，`already_claimed` 表示菜单显示已领。提交后 `unknown` 或交接中断不会当作成功，本日不重发该项，其他档位仍可继续。`reward.receipt.lua` 与 `reward-state.lua` 保留交接和当日进度，普通重启不恢复旧目标。

签到与在线奖励只在同一聚焦页面内等布局稳定。在线奖励入口或选档被明确拒绝时，领奖流程核实并结束本次原页；发奖后只对本次已核实的同一张结果页重试关窗，不重领。`rewards.last` 和事件中的 `close_attempts`、`close_error` 分别记录结果页关窗次数与关窗错误。续启时若仍有窗口，`rewards.reason=window_blocked`。`state_stale` 表示状态过期，不等于主控仍在运行或已经退出；先核对 `script status` 和交接记录。

## 闲时补药与扩格

**只开 `rewards` 会领书，不会开书或买格子。** `manuals` 和 `expand` 可分别开启。常驻主控没有活动目标、角色落地、全图无活怪和刷点且窗口空闲时才检查，不会为此打断狩猎或专程回城。

- **`manuals` 按需补药**：HP 或 MP 上限不超过 600 且对应药品不足时，每次兑换 1～10 本。每本给白色药水、活力神水各 10 瓶，另有万能疗伤药、召回石和高级快乐百宝券。两种奖励恢复药各自补后不超过 100 瓶；例如红药剩 10 瓶、蓝药剩 80 瓶，最多换 2 本。按消耗、其他、现金三栏缩量，消耗栏至少留 4 格。装不下就留书。实际吃药仍由 `potions` 控制；[补货时抵扣可替代的奖励药](../tools/BOT_SUPPLY.md#发起与核对补给)。
- **`expand` + `cash` 购买消耗栏格子**：消耗栏只剩 3 格或更少，或确需换药却因消耗栏不足而连一份也放不下时，按当前容量决定是否购买。**每次实际花 6,800 点券增加 8 格，每个工作台按北京时间每天最多自动购买一次**。容量超过 88 格不买；其他栏或现金栏不足时单独扩消耗栏无助于兑换。

查看 `maintenance.redeem`、`maintenance.expand` 和 `agent/redeem`、`agent/expand` 事件。成功兑换或明确拒绝后，至少 5 分钟再评估该项。结果不明时，角色 `bot/` 下的 `agent-redeem.receipt.lua` 或 `agent-expand.receipt.lua` 会暂停对应操作，重启或跨日也不重放。先关闭该项并停主控，按原请求核实扣书、实物、点券和栏位；不能确认就保留收据，勿换请求号重试。确认后再归档对应未决收据，保留 `.last.lua` 冷却记录；若已购入但未记下冷却，等次日再开启扩格。

## 遗留对话自动恢复

即使关闭自动领奖，常驻主控也会处理遗留的脚本中心和有明确结束按钮的[可取消对话](../docs/LUA_TICK_API.md#指定-npc-对话)。等待时暂停移动和攻击，可查询和停止；可清理的对话前也能接收跟随或狩猎，关窗后只继续最新有效目标。当前副本和交易等专用流程优先。不会替你选菜单、确认买卖或点“是”。商店、确认框和无法核实的窗口不自动点。

使用配套的 [Web 控制台](../web/README.md) 时，主控在最后一次实际键鼠操作后让出 15 秒，只看画面不计。请同步更新 Web 和客户端，旧控制台不提供输入时间。`state.json` 的 `dialog_recovery` 和 `agent/dialog_recovery` 事件记录阶段、原因、NPC 和本轮次数；`remote_input` 表示仍在让出操作，`dialog_unverified` 表示暂不能安全关闭。`submitted` 只是申请，`closed` 才表示已观察到对话消失。

## 交接故障后待命

领奖或付费传送故障后，宿主若以待命模式续启，`state.json` 的 `rewards.handoff_idle` 标明来源：`reward` 或 `teleport`。常驻主控也在 `maintenance.handoff_idle` 显示同一标记。领奖结果仍按收据记账，旧目标作废。主控保持调度、移动和战斗会话在线，并按上述规则处理残留对话。若商店或不支持的页面一直未关闭，请先核实现场，不要重发交易或领取。

待命会话按托管设置保留用药、增益、复活和野图避险。它暂停自动领奖、转职与加点、换装、宠物管理、补给和复活返程，避免故障后再次自动交接。新指令仍按权限执行，包括明确要求的跨图移动或补给及其必要交接。暂停只对本次主控会话生效，不改托管设置；普通重启后恢复自动任务。

## 同图快捷门户

新版 Movement 和 Hunt 从 `context.scene.terrain.portals` 与平台几何建立同图有向边，按入口实际指向解析，不按地图编号、名称或坐标登记。长平台可以走同台捷径；连续传送逐段核实落点。脚本、跨图、碰撞、重名和不能唯一定位平台的记录不作为按上捷径。详见[地图内快捷门户](../docs/MAP_SHORTCUTS.md)。

规划计入入口和出口两侧的步行与连续按门的间隔。刹停后复核入口，按一次 `up` 并在下一 tick 释放；只有同一场景中的目标平台和落点接地才算完成。3 秒内未确认时，本任务禁用失败的传送方向，仍可改走普通路线。

## 本轮活动区与目标顺位

本端独猎也能使用[站位分格](lib/hunt/HEAT.md)。在相近条件下，优先选本人实收高且安全可达的接战站位；没有充分观察时仍按原有打法。主控以短时共享事实把当前格证据交给指挥，移动、战斗不读取日志。当前区域的作战顺位由[短时趋势和近期背景](../docs/HUNT_ANALYSIS.md#本地双图与选怪)决定；它不分配技能、路线或单怪所有权。

`tools/hunt-maps dev/NAME --html` 可将当时的两张图输出到标准输出。这里的 `metrics` 决定是否记录，和下节常驻贡献奖励观察的 `map_heat` 分开。详见[同一快照导出和复盘](../tools/HUNT_MAPS.md)。

## 动态狩猎热力图

客户端入图后默认运行独立的 `resident-map-heat` 只读会话；无须启动 Bot，动作脚本切换、停止或接管输入不停止它。每角色只有该会话写 `/work/bot/maps/<map_id>.json`。`map_heat` 控制热力采集，`metrics` 控制狩猎采样和奖励共享，两者分别设置。用 `workbenches/workbench dev/NAME script status` 查看 `observers`：运行中等待有效奖励时为 `return_reason=awaiting_three_kills`，有效采样为 `return_value=collecting`。

进入新场景先等待，不写该图。在北斗 v1.12 中，采集器只计收到正怪物经验且伴随本人伤害贡献的奖励；**过去 30 秒内至少三份单怪击杀奖励**才打开采样，怪物模板不限。掉血、离开视野、路过及任务/GM 直接发的经验都不计，纯蹭队友经验的提示也不计。奖励包不含怪物对象号或最后一击者；共同击杀中符合本人贡献的奖励可以计入，无法确认的低贡献奖励不计。门槛不足时暂停，换图后重新等三次。达到门槛前的时间和经验不写入记录。

- **站位**使用角色实际接地的平台。仅连续两拍同图、同场景、同站位、同打法，间隔不超过 2 秒且无 tick 超限时，才累计 `dwell_s`。`visits` 每个确认访问在该条件档计一次；短跳或失败观察会断开采样基线，不会靠写盘补计时间或新增访问。
- **经验**使用符合上述条件的怪物奖励，不使用角色总经验差。相邻两拍的奖励累计可读、等级未变且计数未重置时，才将同一间隔加入 `exp_s` 和 `exp_delta_observed`；否则计入 `unknown_exp_samples`，不按零处理。`exp_coverage = exp_s / dwell_s`，`exp_per_minute = exp_delta_observed × 60 / exp_s`，有效经验时长达到 60 秒才返回估计率。有效零经验与未知不同。
- **交战观察**位于 `targets[目标平台号]`。角色站 A、选中位于 B 的目标时记录 A→B 的样本和怪种，目标只出现一拍也可以计入。只有前后两拍仍选择同一对象、目标平台也未变化，才累计 `hp_drop_percent`（下降百分点之和）和 `hp_drop_samples`。目标位置是交战时的怪物位置；下降不等于命中或击杀，缺样不补算。目标平台没有经验字段，即使只有一个目标也不把角色的经验增量分配给它。

Lua 读取最小示例：`context` 是当前 tick，`config` 是调用脚本提供的可选打法注记，`graph` 是按同一场景的导航数据构建的 `lib.terrain` 图。

```lua
local map_heat = require('lib.observation.map_heat')
local key = map_heat.context(context, config, graph)
-- 可选：仅在动作脚本拥有确定的狩猎打法时发布注记。
if key and context.game.heat_sample then context.game.heat_sample(key, selected_object_id) end
local platforms = assert(map_heat.read('/work/bot/maps', map_id, key))
local observed = platforms[('%d'):format(platform_index)]
local exp_per_minute = observed and observed.exp_per_minute  -- 未知或不足为 nil
```

常驻观察器不猜测打法。动作脚本可以提供短时有效的打法与目标平台注记；当前 Agent 不主动发布注记。没有注记则进入独立的 `unclassified` 条件档，读取时同样传入 `{attack_mode='unclassified'}` 作为 `config`。条件键隔离角色、十级等级档、具体职业、已观察到的武器模板和主攻技能等级、攻击配置、平台几何及采集版本；旧版角色总经验数据不会混入新版怪物奖励档。条件不足时不采样；读不到匹配条件时返回空表，不回退到其他角色或打法。`last_sample_day` 是最近样本的 UTC 日序号（Unix 秒除以 86400 向下取整）；样本来自当前采集策略，在比较前仍应考虑覆盖、位置暴露和采样偏差。

文件 `schema=1`，形状为 `contexts[条件键].platforms[站位平台号].days[UTC 日序号]`，桶内为经验和 `targets` 聚合。约每 10 秒发布快照，离开访问也尝试结算，外部取消或退出无最后一拍时可丢失未落盘区段。仅保留当前 UTC 日与前 13 日，读端也过滤过期；一次重访不会复活旧样本。每图最多 3 个条件档，每个站位→目标日桶最多保留 8 个怪种，单文件不超过 256 KiB。写入失败限频发布 `map_heat/error`；格式损坏报告后从空快照继续。快照先完整写临时文件再替换，Windows 回退替换期间可能短暂读不到文件，但不会读到半份 JSON。遇 `recovery_required` 先保留并核对对应 `.bak`，再恢复有效快照。

## 运行时预算

主控的预算与超限策略由 [Agent 入口](agent_main.lua) 的 `@tick` 声明决定。`script status` 的 `tick.session_profile` 记录各会话耗时与峰值；调度和动作频率见[频率对照](../docs/TICK_FREQUENCY.md#机器人决策与动作分频)。没有超限不能证明帧耗时正常。

## 离线测试

从仓库根目录运行：

```bash
bash bot/test/run.sh
```

离线检查覆盖主控与调度、移动、战斗、角色维护、任务和观察。验收还要按[CI 与合并验收](../docs/CI.md)核对真实客户端中的动作结果、会话终态和放键。

## 测试辅助脚本

`bot/test/capture_terrain.lua` 只读取当前 GUI 场景的 `context.scene.terrain.navigation`；需在地图 `102000000` 执行，运行前由角色准备步骤创建 `/work/bot/fixtures/` 目录，脚本生成 `/work/bot/fixtures/map_102000000.lua`，供审阅后复制为仓库夹具。夹具只保留地图代次和静态导航几何。

`bot/test/owner_drive.lua` 是 owner 移动试验脚本：向右 2 秒、向左 2 秒、原地跳一下，再循环；不攻击、不拾取、不使用物品。将其复制到 owner 角色的 `/work/scripts` 后，以 CLI 的会话期限运行，例如 `script run owner_drive.lua --seconds 10`。`--seconds` 由 CLI 控制，当前全局默认 30 秒；脚本文件不能单独覆盖该默认值。

这些测试辅助脚本不会自行启动机器人；行为以各模块及实际场景验证为准。

## 手工试用工作台脚本

将试验脚本放到所属工作台的 `scripts/`，用 `script run 路径` 或 `script start 路径` 显式运行。测试完整目录包时另取目录名，保留已有工作台脚本；试用结果不会替换公共包或影响下次自动启动。
