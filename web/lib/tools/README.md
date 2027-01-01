# 导演与 MCP 工具开发指南

同一能力用一个 `lowerCamelCase` 工具名、同一份业务参数和执行函数。先区分不依赖角色的游戏知识与角色当前的见闻，再决定谁能指定目标。**提供工具即授权**，查询结果的 `scope` 描述信息的归属，不是接口访问许可。

## 从一个背包查询看三层职责

| 层 | 职责 | `getInventory` 示例 |
|---|---|---|
| 接入 | [AI SDK](../coop/chat-director.ts) 组织对话与工具回合；[MCP](../mcp.ts) 处理协议声明、响应与公开错误 | 导演传 `{"actor":"小白","query":"蓝色药水"}`；已认证的 MCP 调用传 `{"role":"dev/NAME","query":"蓝色药水"}` |
| 工具 | [共享注册表 `factTools`](facts.ts) 定义名称、描述、输入、数据范围与执行函数。[导演工具集](director.ts) 和[工作台工具集](workbench.ts) 从同一对象绑定目标，并各自添加专属工具 | 两端共用 `query` 规则、按物品编号筛选、截断及合计；不将工作台路径、原生引用或诊断传给模型 |
| 服务 | [现场观察](../catalog/observe.ts) 通过[客户端连接](../client-service.ts) 读取当前运行；档案查询、写操作和作业分别走[档案](../catalog/query.ts)和[统一操作服务](../operations.ts) | 单次背包查询中客户端只收到 `{"action":"facts","sections":["inventory"]}` 这一业务请求；[客户端投影](../../../cli/beidou_pilot/chat_facts.py) 核验角色和场景，搜索文本留在 Web |

共享的是定义和行为，不跨请求共享角色、观察或授权。导演直接调用本地能力，不连接自己的 MCP 地址，不持有管理令牌。浏览器继续通过会话 API 访问业务服务。

## 添加一个工具

1. **先看数据来源与权限。** 两端共享的现场和图鉴查询都放入 `factTools`，见下方两种接法。只属于工作台的管理能力在 `workbenchTools` 显式注册；依赖原聊天收件的工具只加入 `directorTools`。不要把所有工具注册完再依赖提示词限制使用。
2. **为现场查询定义一次业务契约。** 参照 `getInventory: fact("inventory", "private", filter, "…")`，键就是两端公开名。显式选择 `observable` 或 `private`，无筛选用 `noFilter`，可按名称检索用 `filter`。业务参数不要包含 `role`、`actor`、会话号或来源。新数据域先补客户端读取、`FACT_SECTIONS` 和 `FactSection`，在 `select` 明确允许返回的字段、缺失和不完整语义；不是物品列表的领域要使用自己的投影和测试。
3. **在入口绑定上下文。** 工作台只接受已认证请求中的 `role`，按当前登记核对角色和运行。导演用本轮实际收件人生成 `actor` 枚举，[整批校验](../coop/chat-facts.ts) 在任何读取之前完成。两端遍历同一注册表，新增共享查询无需另写两份声明。需要命令行语法时，在 [pilot](../../../.agents/skills/beidou-pilot-client/scripts/pilot) 只映射命令和参数，不实现查询或回退。
4. **保留调度和结果边界。** 不将 `execute` 直接交给模型自动调用：首轮最多 12 个查询，不能混入发言。同角色合并为一次观察，不同角色并行，图鉴另合为一批。按原调用 ID 返回；读取前后复核收件资格，第二轮只提供 `sendMessage`。MCP 现场查询返回 `role`、`characterId` 和 `fact`。不可确认时导演得到 `status=unavailable`，MCP 现场查询返回 `observation_unavailable`；不读历史档案补缺。写操作只走统一作业服务，不绕过定向取消或重试未知结果。
5. **核对实际调用方。** 在 [导演测试](../../test/chat-director.test.ts) 检查模型真实收到的声明，在[读数测试](../../test/chat-facts.test.ts) 检查分组、身份变化和取消，在 [MCP 测试](../../test/catalog-mcp.test.ts) 通过 SDK 检查发现、严格参数、结果、脱敏和错误。若增加命令，同步 [pilot 测试](../../../cli/test/test_catalog_skill.py)、[技能](../../../.agents/skills/beidou-pilot-client/SKILL.md)与[命令手册](../../../docs/CLI.md)。业务变化同步[业务图](../../../docs/business-map/web-console.yaml)。

从仓库根快速回归（依赖与完整验收见 [CI](../../../docs/CI.md)）：

```bash
make -C shared/img build/libbeidou-img.so
(cd web && node --test test/chat-director.test.ts test/chat-facts.test.ts test/catalog-mcp.test.ts)
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest test.test_game_info test.test_catalog_resources test.test_catalog_skill test.test_client_service test.test_inspect_chat test.test_scene_facts test.test_quest_supervisor
```

## 无角色的图鉴工具

`getMonsterInfo`、`getItemInfo`、`getMapInfo` 都用 [reference](reference.ts) 声明。输入只有 `query`，不扩展角色参数。`scope=reference` 是公共静态知识，MCP 返回 `{ok:true,fact}`，导演仍须有本轮有效收件人才能回答。不要把模板信息标作角色观察，也不要为读图鉴启动客户端。

1. 在 [Catalog](../../../cli/beidou_pilot/catalog.py) 和[只读批处理](../../../cli/beidou_pilot/game_info.py) 复用本地资料，限定名称表、模板和允许输出的字段，不接收文件名、外部资源路径或命令。每批复用名称表与点查结果，不持久化游戏文件。
2. 在 [Web 读入边界](../game-info.ts) 声明资料类型，在 `reference` 校验对应输出、查询和种类，再将工具放进注册表。图鉴一次读取一批，现场查询和发言不通过这个进程。图鉴缺失、超时或损坏不应阻断正常角色读数；`game_info_unavailable` 不等于没有匹配。
3. 用合成 IMG 验证同名、别名、截断、缺失和源路径脱敏，用 MCP 客户端核对不需要角色，用导演测试核对混合批次及插话取消。合成评测不注入真实图鉴读取器。返回示例与限制见[游戏图鉴](../../README.md#游戏图鉴)。

## 共享范围与升级

两个入口共用三项图鉴和[十一项现场查询](../../README.md#现场查询)。`getLocation`、`getAppearance`、`getNearbyPlayers`、`getNearbyMonsters` 按观察者视角返回；`getCharacterStats`、`getSkills`、`getEquipment`、`getInventory`、`getParty`、`getQuests`、`getCurrentActivity` 为本人读数。MCP 现场查询通过客户端 `facts` 采样。导演用本轮复核过的心跳取位置，其他十项按角色合并请求。

工作台 MCP `2.1.0` 新增队伍、普通任务、同图玩家、同图怪物和活动查询。同步更新 Web 和 GUI 镜像，启动新实例后再使用；旧客户端会拒绝含未知领域的整批读取。`getParty` 和 `getQuests` 是供对话使用的简要视图，保留原有 `getWorkbenchStatus` 的组队操作参数及完整任务列表，不把操作身份发给模型。

- [队伍和场景](../../../cli/beidou_pilot/scene_facts.py) 使用本轮桥快照。未知姓名保留空值，同图玩家按本人观察，怪物按存活实例去重。对话不拿成员 ID 或对象号当名字。
- [任务](../../../cli/beidou_pilot/quest_supervisor.py) 复用同批原生任务、人物和全栏背包，不调用固定聊天槽。按名称或编号筛选后优先保留已接任务，截断标记 `incomplete` 与 `omitted`。
- [活动](../../../bot/lib/agent/activity.lua) 只读主控当拍状态和执行反馈。客户端核对心跳时效、主控、角色与场景；仅把仍能在当前活怪中确认的目标转换为模板号和名称。不从作业记录、攻击偏好或同图列表推测目标。

以下是七项单端工具及保留原因。工作台 MCP 服务版本 `2.0.0` 不注册旧别名；直连方请刷新 `tools/list`，按表迁移。`pilot` 原命令语法不变，须与 Web 一起更新。MCP 的 `getLocation` 还需重建到支持 `facts.location` 的 GUI 镜像；旧镜像不回退到通用状态查询。

| 工具 | 入口 | 旧 MCP 名称 | 为什么不向另一端开放 |
|---|---|---|---|
| `sendMessage` | 导演 | — | 只能回复仍有效的原收件。频道、私聊对象和队伍资格由收件记录决定；工作台标识不能代替该记录。 |
| `searchWorkbenches` | MCP | `search_workbenches` | 可跨角色检索分区内的历史档案，超出本轮收件名单，且历史命中不能回答现在的情况。 |
| `getWorkbenchStatus` | MCP | `get_workbench_status` | 返回运行、主控、现场快照或队伍和任务视图。导演按需读取限定字段，不直接获得操作上下文或整份快照。 |
| `listWorkbenchJobs` | MCP | `list_workbench_jobs` | 工作台历史含其他入口和对话的作业，不属于当前聊天。 |
| `getWorkbenchJob` | MCP | `get_workbench_job` | 作业号不证明该作业属于本轮收件人或本次对话。 |
| `submitWorkbenchAction` | MCP | `submit_workbench_action` | 可启停客户端、改变角色目标或执行事务。聊天导演没有此类控制权。 |
| `cancelWorkbenchJob` | MCP | `cancel_workbench_job` | 会中止正在执行的目标，要求原作业、运行和请求号匹配；聊天插话只取消未完成的应答。 |
