# 补给工具与闭环

## 共用店铺索引

补药、自动装备购买和策略清包共用主检出的 `private/bot-data/shops/<服务版本>.json`，例如 `private/bot-data/shops/beidou-server-1.12.json`。同版本的 `live` 和 `dev` 共用一份 Bot 资料，无需按角色导出。新建客户端只读挂载整个目录到 `/bot-data/shops`。货单与游戏资源的发布许可未确认，原始导出和生成索引不提交 Git、不打进镜像。

用 `workbenches/workbench dev/NAME plan` 查看 `data.shop_server_version`。工作台从官方服务镜像标签识别版本；无法识别时，可在确认版本后显式设置 `BEIDOU_SHOP_SERVER_VERSION=beidou-server-1.12`。宿主 `bot_supply.py` 优先使用显式版本，未指定时读取 `plan`。工具仍支持用 `BEIDOU_SHOP_INDEX` 指定文件，文件内 `source_versions.shops` 必须与当前版本一致。版本未知、索引缺失或版本不符时不跨版本选店；新版主控仍可使用背包物品。

维护者在主检出按服务版本更新资料。已有匹配索引可直接按版本名放置。下例使用隔离开发服导出器和原版客户端地图，不查询常驻服：

```bash
mkdir -p private/bot-data/shops tmp/shop-index
index=private/bot-data/shops/beidou-server-1.12.json
git clone --depth 1 --branch 1.12 https://github.com/BeiDouMS/BeiDou-Server.git tmp/shop-index/server-source
python3 tools/export_dev_shop_catalog.py --output tmp/shop-index/shops.json \
  --server-source-root tmp/shop-index/server-source --server-source-ref 1.12 \
  --server-source-commit 75a86268738ca8845e06ea9d59ec36d15b22c91b
python3 tools/export_shop_placements.py --client-root /path/to/original-client \
  --shops tmp/shop-index/shops.json --output tmp/shop-index/placements.json
python3 tools/shop_index.py build --shops tmp/shop-index/shops.json \
  --placements tmp/shop-index/placements.json \
  --output "$index"
python3 tools/shop_index.py report "$index"
python3 tools/shop_index.py query "$index" --item 2000001
python3 tools/shop_index.py query "$index" --shop 1051002
```

索引仅提供选店候选，实际交易须在商店窗口核对商品、价格、库存和成交结果。索引按商店 ID、商品 ID、地图和已知收购类别查询，保留商品、位置、脚本或动态入口、无法匹配项和覆盖统计。地图资料只提供 NPC 位置和静态怪物事实，不提供货单。自动选择只访问有唯一普通入口、并能确认未配置静态怪物的位置。

索引、附近入口或必要货单无法确认时，先报告缺失，不以未知为缺货而改走远店。普通门户的去程和适用的回程段数是可比较的路线证据；同等路线有唯一出入口及原版站位证据时比较几何下界。下界不代表平台实际可走距离或耗时。

## 新版清包与购装

新版无限期主控直接在 Lua 盘点和决策，不需要运行下方旧宿主工具。普通补给、显式 `quick supply` 和背包预警都使用相同的选店与逐笔核实流程。装备、消费、其他栏中有一栏剩余不超过 3 个空槽，且该栏有已知普通商店可收购的候选时，可独立出发。新拾取的淘汰装备可以触发到店复核，资料仍不足就保留。普通 ETC 和 200–202 中仅提供临时攻防、命中或回避且角色状态管理不会使用的普通消耗品按整槽出售。任务、特殊标记、未知效果和保护名单优先；原生明确拒绝超出本轮收入上限的槽位时，跳过这一槽继续检查其余物品。

默认每轮策略清包不超过 2000 件和 100000 金币，普通材料一格 200 件时最多可卖十个满格。按整格计入本轮累计，剩余额度不足不拆堆。可在角色的 `bot/supply_host.json` 收窄清包范围，或按地图、NPC 和物品显式启用购装。例如下面的 `cleanup.max_count=100` 会使 200 件整格不入选：

```json
{
  "cleanup": {"item_ids": [4000000], "max_count": 100, "max_proceeds": 100000},
  "equipment_enabled": true,
  "equipment_max_cost": 10000,
  "equipment_mesos_reserve": 500000,
  "equipment_shops": [{"map_id": 100000101, "npc_id": 1011000, "items": [1302007]}]
}
```

未配置或 `item_ids` 为空时，按保护规则选取全部合格槽位；清单不能解除保护。背包装备须当前可穿、未经强化、静态要求和用途一致且被身上同槽实例全面超越。确认换下的旧件另按单件证明执行，不占普通清包额度，不因存在相同指纹的副本扩大可卖数量。旧版已发证的内容不转入新版清包。配置无效、存在旧版未决清包或装备交易时，暂停新买卖，药品等核心补给独立判断。

清包以释放槽位为目的，不比价。商店接受零价物品时也卖，确认原槽为空、同号物品总量准确减少且金币未变。开店后，同一主控先清包，再购买普通药品、箭、卷轴和食品。每笔先写 `agent-trade.receipt.lua`，按本拍的原店、原槽和真实余额确认后才能继续。`agent/trade` 记录成交或拒绝、数量、金额和同店事务计时。结果不明或未确认就被打断时保留收据，不重放、不恢复被打断的任务；须先核对角色、场景、原槽、总量、金币与事件，不能仅凭重启推断失败。

飞镖和子弹的充值、买组仍单笔交接。卖完材料后可从其他页签切入消费页。明确未点过充值行且本端操作受阻时，本轮不为它另换店；其他可补物资继续按缺口处理，未充满不报齐。交接时快照过旧只限时重读状态，不重发动作。

购装默认关闭。仅在本轮核心补给达到安全量后，按索引及现场报价购买至多一件明确升级，不能用购买填空槽，背包已有等价或更好升级时不买。成交后核对新增实例、关店并指定换装。`equipment.receipt.lua` 记录未决换装，`equipment-proofs.log` 记录换下与售出，购装的交易收据在确认穿戴后才清除。

## 旧版宿主工具

`python3 tools/bot_supply.py status dev/NAME` 读取当前最大 HP/MP、消费栏、武器槽和已核验补给商店目录。HP/MP 候选必须单次名义恢复量达到对应上限的 50%；工具先按原生世界地图门户段数选择最近的完整商店，再在该店内按“满足条件后的恢复量最小”选择，因此不会为全局更小的药绕行更远商店。固定恢复读取 `spec.hp/mp`，百分比恢复读取 `spec.hpR/mpR`。每类核心目标为所选物品最大堆叠的四组；显式 `info.slotMax` 优先，北斗当前普通消耗品省略该字段时按服务端默认 100 计算。从武器槽确定弹药需求，不读职业号做门禁。弓和弩分别匹配弓矢、弩矢，并优先攻击加成更高的兼容箭矢；空武器槽和不使用弹药的装备只补药。拳套和枪的飞镖、子弹是补充式弹药，当前不能自动补充；仍计划并核对药水补给，在 `unfulfilled_ammo` 标出未完成项，不报告整轮完成或自动恢复狩猎。商店须可达并同店覆盖本轮所有可交易的核心项目；不会为了回城卷另选更远商店。所选商店若静态目录及现场 `shop read` 都提供通用回城卷轴 `2030000`，工具另把它作为目标 10 个的机会性储备；所有成交仍以现场商品与 `unit_price` 为准。

`python3 tools/bot_supply.py restock dev/NAME` 直接执行（`--dry-run` 才预览），默认总上限为 `--max-cost 5000000 --max-count 20000`。预算、金币、总数量或消费栏空间不足时，先把所有核心缺口乘以同一个完成比例后取整；无法让每个缺货品至少买到 1 件时不发送交易。核心批次确认后，才用剩余预算、数量和消费栏空间尽量把通用回城卷补到 10 个，回城卷不会反向挤占 HP、MP 或弹药。现场没有唯一受支持的回城卷商品时只跳过该储备，不使核心补给失败。每批最多购买 1000 件，逐批确认库存和金币变化。四组是每类核心补足目标；确认库存达到该类目标的 5% 才算安全。不同类别即使用同一物品，也各自核对安全水位；购买仍按物品合并缺口。回城卷不足不阻止恢复。

执行前须确认脚本已停止、角色处于安全位置、商店及路线可用。跨图使用独立的 `route.supply.json` 和公共 Bot 的 `supply_travel.lua`，不覆盖 hunt 路线；公共辅助脚本随当前客户端镜像更新。公共 Bot 的 `shop_approach.lua` 从宿主写入的 `bot/shop_target.conf` 读取精确地图和 NPC 模板 ID，用 `lib.target.step`、稳定 NPC object 锁和 `drop_policy=conservative` 接近；地图、场景、对象或安全路径变化即停手。脚本只移动，不打开窗口。宿主随后重新读取场景中的唯一 object/template 身份，通过原生 `shop open --npc-object-id ... --npc-template-id ...` 打开商店；关店同样走游戏线程原版商店处理函数。自动闭环不使用 `talk`、桌面鼠标、窗口焦点、图形坐标或快捷键。

可重复指定 `--sell-etc 物品ID` 出售人工确认的 ETC。resident 换装后的自动出售只消费其单件证明，不从 `junk`、模板价格或普通 fingerprint 数量推导可卖数量。宿主把 `equipment-sales/ready/PROOF.json` 原子领取到 `pending`，重新读取当前正槽中的内容等价 subject 与负槽中的 dominator，再调用带 `subject_fingerprint`、`dominator_slot`、`dominator_fingerprint` 的原生 guarded sell；游戏线程发包前再次重读双方。一个 proof 只出售一个内容等价实例；相同 fingerprint 的其他副本不扩大数量。确认成交进入 `done`，resident 后续删除持久 proof；现场重验拒绝或交易结果未知进入 `unknown`，绝不自动回到 `ready` 或重放。进程崩溃遗留的 `pending` 与任何 `unknown` 都会冻结后续自动交易，必须先人工核对和处置。未来可用、属性未知、需求未知、非严格支配或未经 resident 证明的装备不走该出售路径。

### 策略清包

店铺是否收购物品取决于来源明确的收购规则和现场报价，不要求该店也出售待售品。启用清包的补货在路线相近时优先选择能收购杂物的兼容店铺；到店在同一窗口只出售已知收购类别中符合保护规则的槽位。自动闭环确认达到安全低水位后才恢复回图。

策略清包属于不可逆交易，但不再要求逐物品授权：不手工指定物品时，工具按源码保护规则自动挑选普通 ETC 和 `200` 至 `202` 类别中确认没有恢复或移动效果的普通消耗品，出售上限默认 100 件、100000 金币。`--sell-etc`/`--equipment-slot` 是可选的收窄筛选，不是执行前置。保护名单、任务类别、静态资料标记的特殊物品、日常 HP/MP 药、移动卷轴和弹药始终不出售；`--dry-run` 可先预览。

装备必须在正槽、静态用途和穿戴需求与实际实例一致，当前可穿，且被身上同槽的普通装备严格支配。比较用原生实例属性，不用模板攻击力或模板价格推断。等价、更优、属性取舍、已装备、已升级、未知或未来可用的装备保留；resident 证明覆盖的内容仍走独立的单件 proof 流程。每个自动选中的整槽只提交一次，原生在发包前重验装备指纹、已装备支配者和实际报价。默认上限 100 件、100000 金币；不拆堆超量，原生报价超金额时保留该槽。两项上限只作用于策略清包，不改变购买预算或 resident proof 的契约。执行不需要额外开关，回执核对整槽腾出和按实际报价收到的金币。

```bash
python3 tools/bot_supply.py junk dev/NAME --dry-run
python3 tools/bot_supply.py junk dev/NAME
```

默认 `junk` 使用已经打开的商店。`junk dev/NAME --find-shop` 用同一保护策略按本轮待售库存类别选店，确认没有动作和窗口冲突后才旅行、开店；不恢复狩猎。加 `--dry-run` 可只预览候选和路线。成交结果不明时停止，不关店或继续购买，保留角色 `bot/cleanup-pending.json` 中的目标和已确认回执。核对现场后由操作者归档该记录，工具不自动重放。成功批次最近一次回执在 `bot/cleanup-last-receipt.json`；自动周期也记录在该会话的补给回执中。

不带策略选项时，`junk` 仍支持人工确认 `--sell-etc 物品ID` 和 `--equipment-slot 槽位`。这个模式的预览不评估装备是否淘汰；保护名单不是完整任务或收藏目录。人工和策略模式不能混用。例如：

```bash
python3 tools/bot_supply.py junk dev/NAME --dry-run --include-equipment
python3 tools/bot_supply.py junk dev/NAME --sell-etc 4000999 --equipment-slot 3 --max-count 10
```

## 自动路线补给与装备交易编排

自动补给读取 `bot/plan.conf` 的 `hunt_map`/`safe_map` 和 `bot/supply.conf` 中该角色的逐项计划。先设安全图，再运行 `tools/botctl plan dev/NAME --hunt-map MAP_ID` 生成首份计划；已确认的补货会刷新它。计划不匹配当前角色、最大 HP/MP、地图绑定或武器类别时不会用旧数值判断对应低水位。旧 `*_low` 不迁移成目标量。

安全目的地由 `safe_map` 推导；补给商店从共用索引按可达性与供应需求筛选。撤退、到店和回图复用原生 `world-map route` 的普通门户路线，船、出租车等脚本交通不纳入。必要路线上没有可用结果时，在移动或交易前停手；计划恢复狩猎时，还要先确认回 `hunt_map` 的路线。已判定不能恢复（如补充式弹药不支持）时，只执行可确认的补药并留在安全商店。不可达的可选装备店会从候选中跳过。`bot/supply_host.json` 不再必需，也不读取旧的 `safe_towns` 白名单。

`bot/supply_host.json` 现在只表达使用者必须决定的可选差异：预算、清包上限和是否购买装备。缺失时使用默认 500 万金币/2 万件、按保护规则清包、不买装备。启用装备购买时，仍需显式在 `equipment_shops` 授权地图、NPC 和具体商品。每项授权只在共用索引确认该店是唯一普通入口且销售相关装备时成立；例如可反查 `1322007` 再授权射手村武器店 `100000101` 的卡尔 `1011000`。索引不会自动授予购买权限，运行时仍核对实际 NPC、商品和报价。

有效计划下，独立观察者持续检查安全水位。确认低库存和安全抵达共用同一次交接 ID，原生放键后，容器编排器主动接管补货；主控停驻，生存会话持续运行。每次交接最多派发一轮，未确认结果保留租约及持久回执，不另行重试。`python3 tools/bot_supply.py supervise dev/NAME` 观察新版交接和回执；仅独立的旧式已终止会话继续由原宿主入口接管。

游戏内 `#补给`、Web 快捷补给或 `quick supply` 都可以显式触发；GUI 容器的固定槽编排器同时处理主动交接和显式请求。角色已在其计划的 `safe_map`，且尚未生成有效计划或库存已达安全水位时，Bot 仍可对显式请求放键并交接，编排按真实装备与库存决定是否购买。野外缺配置时不为首次补给猜路线或改变 Bot 模式。角色自动撤退并放键后，Web 或 `quick supply` 可显式接续同一次运行的自动撤退；已有显式请求的撤退不被接管，仍由原请求的编排器完成。同一角色使用其中一种编排方式，不在主动补给请求仍运行时另行启动宿主监听或手动执行 `cycle`。显式命令入口见 [CLI 补给](../docs/CLI.md#机器人补给)。

补给达到安全低水位后，装备购买只在这次既有维护窗口中机会型执行，不额外打断战斗。每个周期最多购买一件，而且必须同时满足：

- 当前角色、装备实例、要求、普通属性、剩余升级槽、武器速度和期限事实完整；目标槽已经有装备，不自动填空槽。
- 同目的槽；上衣/套服类别不混换；武器类别相同、攻击速度不变慢、期限按原生 FILETIME 十进制值不提前、剩余升级槽不减少。V17 普通永久装备使用实测哨兵 `150842304000000000`，静态候选与 resident 使用相同语义，不把 `0` 特判为永久。
- 候选在全部 resident 比较属性上不下降且至少一项严格提升；当前仍可穿，换下旧装备后也满足 STR/DEX/INT/LUK、等级和职业要求。
- 背包中没有已经可穿、同槽且等价或支配商店候选的升级；全部合格商品中只有一个 Pareto 最大候选。
- 装备栏至少一个空槽；现场单价不超过 `equipment_max_cost`，购买后金币不少于 `equipment_mesos_reserve`。

购买前先在 `equipment-purchases/pending/` 持久化 fence，记录地图/场景、商店窗口、NPC、商品、报价、钱包和当前装备 fingerprint。成交须确认钱包与库存增量，并定位唯一新增的实际装备 object/fingerprint，随后 fence 进入 `done`。宿主只启动 resident，不由 Python 强制换装；resident 必须把该新增实例装入计划负槽。宿主同时核对 item ID、目标槽、fingerprint、同一 run/scene 内的原生对象指针身份，以及原正槽引用已经消失，不能用内容相同的另一副本冒充，之后才把 fence 标记为 `resident_equipped` 并发送 hunt。`pending`、`unknown` 或尚未由 resident 确认的 `done` 会阻断后续自动购买。任何可能已经派发但无法确认的购买或换装进入 `unknown`，不重放。

每次应用补货方案都会把实际选择同步到角色 `bot/config.conf` 的 `hp_item`、`mp_item` 和适用的 `ammo_item_id`，并重写 `bot/supply.conf` 的监控 ID。已达到安全低水位后，通过 `botctl plan` 按当前地图和绑定的 `hunt_map` 重新生成回图路线；路线身份、起点与非空性有效且购买实例换装确认后才启动机器人并发送 hunt。部分补给低于任一安全低水位时返回 `partial_stopped`，保留已确认交易和配置，不启动回图。

每个会话的 `supply-cycle-SESSION_ID.json` 在执行开始时建立防重放记录。进程崩溃、部分交易、原生调用后验未知或 resident 换装超时都可能已经改变现场，须核对对应 proof/fence/回执，不可直接重放。一次 cycle 只处理一个会话；`supervise` 可监听后续新会话，但不会恢复旧事务。

## 实测与剩余边界

隔离 dev 原版 GUI 已核对过低补给自动撤退、卢娜商店开店与药水/回城卷成交、返回绑定图并进入 `hunt`（[#585](https://github.com/Diluka/beidou-pilot/pull/585)）；按原生世界地图规划射手村跨图交易和回图见 [#572](https://github.com/Diluka/beidou-pilot/pull/572)。这些证据只覆盖各自版本和路线。预算不足而未达到安全低水位时不会恢复狩猎；`resume_requested` 也不等于已回图，应以实际地图和 Bot 模式为准。

自动周期不推断未知 ETC 可卖。保护规则和实例比较只作用于策略清包，resident 的换装证明仍单独执行。山姆所在位置没有已核验的 conservative 接近路线，因此未注册。飞镖/子弹、空槽自动填装、跨区域特殊交通和未注册商店不在当前自动范围。
