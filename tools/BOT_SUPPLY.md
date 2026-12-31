# 补给工具与闭环

## 发起与核对补给

在[托管设置](../bot/README.md#按角色设置托管)开启 `restock`，确认当前角色的主控或其正常交接可收件后，使用 `pilot action submit dev/NAME --json '{"action":"supply"}'`、Web「开始补给」或游戏内 `#补给`（还需开启 `chat`）。不传自己的角色、实例或会话号，不需要为补给手写库存快照或绑定固定地图。无法核实收件身份时，先核实 `script status` 和 `pilot client status dev/NAME`，不要根据上一次运行的状态发起交易。

**吃药、补货、出售杂物、出售装备、购装、换装分别控制。** 想让角色补药但不卖东西，关闭 `sell_items` 和 `sell_equipment`。这样即使背包紧张或手动发起补给，也不会出售。只关 `restock` 仍可能因允许出售的物品占满背包而出发清包。要保留原图战斗且不外出，直接保存「仅狩猎」。

- 主控按当下的角色属性、装备、库存和金币盘点，自动补给与手动请求共用选店、交易和验收。新的显式补给取代旧请求，进店后接手同一轮交易，不重复下单，也不沿用自动补给的旧目标或返程计划。药品按当前上限选择，普通消费品的堆叠容量优先用 `info.slotMax`，缺省按 100。弹药按当前武器判断，充值类物资按各自原槽和可用上限核对。
- **人物和宠物分别判断缺药，先换书再考虑购买。** `manuals` 另行授权[兑换指导书](../bot/README.md#闲时补药与扩格)。有自动药挂件的出战宠物缺兑换药时，普通药充足也可开书。跟随中仅为宠物换药时不进店。一轮补给至多换一批；野外不能开书时到安全店图再查。确认扣书和到账后重算；无书、不能兑换或奖励药不够自保时才按缺口购药。补给请求本身不授权开书或扩格。交接结果不明时保留收据，停止本轮，不接着买或恢复旧任务。
- 白色药水和活力神水各恢复 300 点，奖励品 `2000016`、`2000018` 与店售品 `2000002`、`2000006` 不能合堆，容量和成交按实物编号核对。宠物优先绑定已有的奖励药；人物自保按缺口选药，同效才优先用奖励药。新购药单瓶至少恢复对应上限一半，现有奖励药与同效药能补满日常用药触发时的缺口也可沿用（默认 HP 取 40%，MP 仍取 50%）。例如上限 616 HP 时，现有 300 点白药够日常使用。有书或兑换药、授权兑换且对应储备安全时，不因补箭顺带买满四组药。小药达不到安全要求时，不能用宠物栏代替应急库存。
- 自动补给打断任务时保留出发地图。开启 `return_trip` 后，出发前按去程剩余资源反查商店到原图的路线，不够返回就跳过该店。到店后复核返程预算，普通采购、整组购买、充值和购装都不能动用这笔钱。目录价用于规划，传送仍按原版菜单核实。`paid_travel`、`scroll` 分别控制付费传送和用卷。核心库存不足时只允许直达原城镇，不恢复旧任务。恢复 Hunt 还须核对狩猎权限、原角色、原图及生命值。手动新开补给不会重启历史任务。用 `pilot job get JOB_ID` 查询提交时返回的 `job.id`，`job.supplyStatus` 为 `completed` 表示本轮目标已满足，`partial` 表示仍有缺口，均不代替对实际地图和任务恢复情况的确认。
- Web 与 MCP 通过客户端服务按请求号核对 `agent/supply` 终态，游戏内聊天由容器监听器传回对应结果。正常交接时仍可发送 `pilot client idle dev/NAME`。客户端回执 `queued` 对应作业 `deferred`，只表示已投递，按 `job.requestId` 核对后续回执与放键。交易在途时先核实库存和余额，停止或切换目标后只关闭原店，不再发下一单。明确取消和替换分别返回 `cancelled`、`superseded`。操作结果不明时先查 `pilot client status dev/NAME`、`script status`、`inspect inventory` 以及角色 `bot/events.jsonl` 中的 `agent/supply`、`agent/trade`，不要直接重发。

## 共用店铺索引

补药、自动装备购买和策略清包共用主检出的 `private/bot-data/shops/<服务版本>.json`，例如 `private/bot-data/shops/beidou-server-1.12.json`。同版本的 `live` 和 `dev` 共用一份 Bot 资料，无需按角色导出。新建客户端只读挂载整个目录到 `/bot-data/shops`。货单与游戏资源的发布许可未确认，原始导出和生成索引不提交 Git、不打进镜像。

用 `workbenches/workbench dev/NAME plan` 查看 `data.shop_server_version`。工作台从官方服务镜像标签识别版本；无法识别时，可在确认版本后显式设置 `BEIDOU_SHOP_SERVER_VERSION=beidou-server-1.12`。客户端从 `BEIDOU_SHOP_INDEX` 指向的挂载文件加载资料，文件内 `source_versions.shops` 必须与当前版本一致。版本未知、索引缺失或版本不符时不跨版本选店；Agent 主控仍可使用背包物品。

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

## 新版清包与购装

无限期运行的 Agent 主控直接在 Lua 盘点和决策。普通补给、手动补给 和背包预警共用选店与逐笔核实。装备、消耗、设置、其他栏中有一栏剩余不超过 3 格，且该栏有允许出售的候选时，可独立出发。优先处理紧张栏；消耗栏有新清包机会时先清包再考虑付费扩格，其他栏紧张不会阻止扩格。新拾取的淘汰装备可以触发到店复核，资料仍不足就保留。

**开启出售会检查整个背包，包括既有库存。** 不根据物品来源、名称或商店收购价判定用途。普通商店不接受某槽或该槽超过收入上限时，只有原生明确拒绝且未派发才跳过该槽。以下规则由[主控清包策略](../bot/lib/supply/cleanup.lua)和[装备判断](../bot/lib/equipment/rules.lua)执行：

| 栏位 | 出售与保留 |
| --- | --- |
| 消耗：恢复和增益 | 纯恢复杂药可在战斗中使用；对应药量安全、不是当前主力、拟购药、宠物绑定或指导书奖励药时才可整槽出售。有宠但药栏不明先留。特殊药水、超级药水各至少留一堆。普通纯属性增益至少留一堆，状态管理使用的增益药、混合药、禁售或未知效果不卖。 |
| 消耗：其他 | 已确认普通用途的 204 强化卷、废矿回城卷、五种召唤包可以卖。白医、混沌、祝福不卖；指定稀有手套卷、盾牌卷每种留一堆。通用回城卷、弹药、指导书不属于杂物。 |
| 设置 | 仅处理实测的六种椅子（3010019、3010063、3010064、3010073、3010099、3010111），每种留一把。 |
| 其他 | 普通材料可以卖；任务、组队凭证、魔法石、召回石和既有保留清单优先。 |
| 装备 | 保留点装、指定珍稀装备和未确认的实例。已转职冒险家可卖职业要求明确排除本系、未强化且强化槽完整的普通装。等级、四维、人气不够不等于职业不符。其他装备仍须当前可穿、未经强化且被身上同类实例全面超越。 |

留一堆时按同号保留数量最多的一格，同量留较小槽号。不会为了凑数拆卖部分库存。交易限制标记仍然保护，只有已实际验证 NPC 收购的 3010019、3010111 和 2044907 可按上述规则出售；任务、禁售等其他保护仍生效。没有可靠出口的物品留在原栏，不丢弃、不转存、不使用召唤包。

默认每轮策略清包不超过 2000 件和 100000 金币，普通材料一格 200 件时最多可卖十个满格。按整格计入本轮累计，剩余额度不足不拆堆。可在角色的 `bot/supply_host.json` 收窄清包范围，指定购装预算、保留金币和商店商品范围。例如下面的 `cleanup.max_count=100` 会使 200 件整格不入选：

```json
{
  "cleanup": {"item_ids": [4000000], "max_count": 100, "max_proceeds": 100000},
  "equipment_max_cost": 10000,
  "equipment_mesos_reserve": 500000,
  "equipment_shops": [{"map_id": 100000101, "npc_id": 1011000, "items": [1302007]}]
}
```

未配置或 `item_ids` 为空时，按保护规则选取全部合格槽位；清单不能解除保护。背包装备须确认静态要求与实物一致。确认换下的旧件另按单件证明执行，不占普通清包额度，不因存在相同指纹的副本扩大可卖数量。旧版已发证的内容不转入新版清包。配置无效、存在旧版未决清包或装备交易时，暂停新买卖，药品等核心补给独立判断。新版存在未决交易时不再自动打断当前目标去补给。

清包以释放槽位为目的，不比价。商店接受零价物品时也卖，确认原槽为空、同号物品总量准确减少且金币未变。开店后，同一主控先清包，再购买普通药品、箭、卷轴和食品。每笔先写 `agent-trade.receipt.lua`，按本拍的原店、原槽和真实余额确认后才能继续。`agent/trade` 记录成交或拒绝、数量、金额和同店事务计时。结果不明或未确认就被打断时保留收据，不重放、不恢复被打断的任务；须先核对角色、场景、原槽、总量、金币与事件，不能仅凭重启推断失败。

飞镖和子弹的充值、买组仍单笔交接。卖完材料后可从其他页签切入消费页。明确未点过充值行且本端操作受阻时，本轮不为它另换店；其他可补物资继续按缺口处理，未充满不报齐。交接时快照过旧只限时重读状态，不重发动作。

开启 `buy_equipment` 即授权购装，不另行确认。`equipment_max_cost` 和 `equipment_mesos_reserve` 默认都是 0；预算为 0 或 `equipment_shops` 没有候选时不会购买。旧配置中的 `equipment_enabled: false` 只在尚未设置 `manage_buy_equipment` 时生效，不用另加 `equipment_enabled: true`。

只在已有行程中、核心补给达到安全量后，按预算、保留金币、商店范围和现场报价购买至多一件明确升级。不能用购买填空槽，背包已有等价或更好升级时不买。成交后核对新增实例和余额，关店后只在开启 `equip` 时安排换装，否则留在背包。`equipment.receipt.lua` 记录未决换装，`equipment-proofs.log` 记录换下与售出。

## 既有装备与交易凭证

角色升级镜像时保留原有 `bot/` 目录，启动与续启时只读核对历史凭证：

- `equipment-sales/ready/` 和 `equipment-sales/done/` 中的 `content_signature` 继续保护相同指纹的装备，不能被新清包流程当作可卖副本。
- 存在 `cleanup-pending.json`、`equipment-sales/` 或 `equipment-purchases/` 下的 `pending/`、`unknown/` 记录，或 `equipment-purchases/done/` 中尚未确认 `resident_equipped` 的记录时，暂停清包和购装。记录异常或缺少有效证明时也不推断交易已完成。
- 升级不自动清除、重放或改写这些记录。实际归属不明时先核对原始凭证和背包；新流程仍通过自己的交易与换装收据确认进度。
