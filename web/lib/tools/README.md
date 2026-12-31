# 导演与 MCP 工具开发指南

同一能力用一个 `lowerCamelCase` 工具名、同一份业务参数和执行函数。先确定谁能指定目标，再决定把工具放在哪一组。**提供工具即授权**，查询结果的 `scope` 描述游戏角色知道什么，不是接口访问许可。

## 从一个背包查询看三层职责

| 层 | 职责 | `getInventory` 示例 |
|---|---|---|
| 接入 | [AI SDK](../coop/chat-director.ts) 组织对话与工具回合；[MCP](../mcp.ts) 处理协议声明、响应与公开错误 | 导演传 `{"actor":"小白","query":"蓝色药水"}`；已认证的 MCP 调用传 `{"role":"dev/NAME","query":"蓝色药水"}` |
| 工具 | [共享注册表 `factTools`](facts.ts) 定义名称、描述、输入、数据范围与执行函数。[导演工具集](director.ts) 和[工作台工具集](workbench.ts) 从同一对象绑定目标，并各自添加专属工具 | 两端共用 `query` 规则、按物品编号筛选、截断及合计；不将工作台路径、原生引用或诊断传给模型 |
| 服务 | [现场观察](../catalog/observe.ts) 通过[客户端连接](../client-service.ts) 读取当前运行；档案查询、写操作和作业分别走[档案](../catalog/query.ts)和[统一操作服务](../operations.ts) | 单次背包查询中客户端只收到 `{"action":"facts","sections":["inventory"]}` 这一业务请求；[客户端投影](../../../cli/beidou_pilot/chat_facts.py) 核验角色和场景，搜索文本留在 Web |

共享的是定义和行为，不跨请求共享角色、观察或授权。导演直接调用本地能力，不连接自己的 MCP 地址，不持有管理令牌。浏览器继续通过会话 API 访问业务服务。

## 添加一个工具

1. **先看数据来源与权限。** 两端读取同一种现场事实，放入 `factTools`。只属于工作台的管理能力在 `workbenchTools` 显式注册；依赖原聊天收件的工具只加入 `directorTools`。不要把所有工具注册完再依赖提示词限制使用。
2. **为共享查询定义一次业务契约。** 参照 `getInventory: fact("inventory", "…")`，键就是两端公开名。`fact` 组合严格的 `inputSchema`、`section`、`scope` 和 `execute`。业务参数不要包含 `role`、`actor`、会话号或来源。新数据域先补客户端读取和 `FactSection`，在 `select` 明确允许返回的字段、缺失和不完整语义；不是列表的领域须明确自己的输入、投影和测试，不能套用列表默认行为。
3. **在入口绑定上下文。** 工作台只接受已认证请求中的 `role`，按当前登记核对角色和运行。导演用本轮实际收件人生成 `actor` 枚举，[整批校验](../coop/chat-facts.ts) 在任何读取之前完成。两端遍历同一注册表，新增共享查询无需另写两份声明。需要命令行语法时，在 [pilot](../../../.agents/skills/beidou-pilot-client/scripts/pilot) 只映射命令和参数，不实现查询或回退。
4. **保留调度和结果边界。** 不将 `execute` 直接交给模型自动调用：首轮最多 12 个查询，不能混入发言。同角色合并为一次观察，不同角色并行，按原调用 ID 返回；读取前后复核收件资格，第二轮只提供 `sendMessage`。MCP 每次只查一个工具，返回 `role`、`characterId` 和 `fact`。不可确认时导演得到 `status=unavailable`，MCP 返回 `observation_unavailable`；不读历史档案补缺。写操作只走统一作业服务，不绕过定向取消或重试未知结果。
5. **核对实际调用方。** 在 [导演测试](../../test/chat-director.test.ts) 检查模型真实收到的声明，在[读数测试](../../test/chat-facts.test.ts) 检查分组、身份变化和取消，在 [MCP 测试](../../test/catalog-mcp.test.ts) 通过 SDK 检查发现、严格参数、结果、脱敏和错误。若增加命令，同步 [pilot 测试](../../../cli/test/test_catalog_skill.py)、[技能](../../../.agents/skills/beidou-pilot-client/SKILL.md)与[命令手册](../../../docs/CLI.md)。业务变化同步[业务图](../../../docs/business-map/web-console.yaml)。

从仓库根快速回归（依赖与完整验收见 [CI](../../../docs/CI.md)）：

```bash
(cd web && node --test test/chat-director.test.ts test/chat-facts.test.ts test/catalog-mcp.test.ts)
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest test.test_catalog_skill test.test_client_service test.test_inspect_chat
```

## 共享范围与升级

两端同名：`getLocation`、`getAppearance`、`getCharacterStats`、`getSkills`、`getEquipment`、`getInventory`。前两项可观察，后四项为本人读数。MCP 六项均通过客户端 `facts` 采样。导演的位置已有本轮复核过的心跳，不再请求 `location`，也不以其他来源补缺；其余五项合并请求。参数和结果示例见 [Web 手册](../../README.md#现场查询)。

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
