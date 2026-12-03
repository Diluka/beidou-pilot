# beidou-pilot 开发约定

本仓库维护北斗原版 GUI 客户端工具和隔离开发服。操作者通过统一 CLI 观察游戏、提交 tick Lua 并核对结果；服务端实现、存档和数据库不在本仓库。

方向是“客户端自动化工具 + 伴游机器人应用层”，设计与阶段见 [伴游机器人设计与路线](docs/COMPANION_BOT.md)，当前能力与缺口见 [客户端能力边界](docs/CLIENT_LIMITATIONS.md)。旧 Issue/PR 是当时记录，不是当前路线图。

## 技术栈

| 层 | 事实 |
| --- | --- |
| Python CLI | 3.14（CI 基线）；测试只用标准库 |
| Lua | 5.4；tick 运行时承载全部实时判断 |
| C++ 桥 | MSVC x86 / VS2022，构建 `beidou-ijl15/` 的 `ijl15.dll` |
| Web 控制台 | Node 24、pnpm 11.29.0、Next 16、React 19、TypeScript |
| 格式 | Ruff（行宽 120）、clang-format、StyLua（4 空格、行宽 120） |

## 目录

| 路径 | 职责 |
| --- | --- |
| `cli/` | 容器内 CLI `beidou-pilot`；离线合同测试在 `cli/test/` |
| `shared/lua-runtime/`、`shared/scripts/` | tick 运行时；随镜像固定的示例与运动校准探针 |
| `shared/img/` | 只读 IMG 解析库，使用前先本地构建 |
| `bot/` | 机器人应用层 Lua 与宿主辅助；回归入口 `bot/test/run.sh` |
| `tools/` | 宿主侧 Python 工具：补给、路线、商店索引、格式检查 |
| `workbenches/` | 宿主统一入口 `workbenches/workbench` |
| `docker/`、`web/` | 客户端镜像与隔离开发服；Web 控制台 |
| `beidou-ijl15/`、`third_party/` | 桥 DLL 工程；固定上游依赖 |

完整职责表见 [架构与支持范围](docs/ARCHITECTURE.md#代码职责)。

## 常用命令

从仓库根执行，先初始化依赖：`git submodule update --init --recursive`。

```bash
make -C shared/img build/libbeidou-img.so
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest discover -s cli/test -t cli -v
python3 docker/dev-server/test_cli.py
bash bot/test/run.sh
python3 tools/format.py --check
```

Web 控制台在 `web/` 下执行 `corepack pnpm test|lint|typecheck|build`。客户端的构建、启动与结果观察走 `workbenches/workbench`。各项检查的含义、复现与结果查看见 [CI 与合并验收](docs/CI.md)。

## 硬边界

- **无人值守优先。** 运行链路不依赖人工审核或外部回复；失败、超时和未知状态由脚本降级到安全状态并继续。外部只决定大方向、准备非实时资源并验收。
- **外部决策入口只有 CLI、Web 快捷指令和游戏内对话**，三源同权、只保留最新一条并强制切换。当前阶段不引入 LLM 大脑或自然语言控制。
- **策略写在用户 tick Lua 里。** Python 只做参数、静态资料、脚本装载/取消和结果投影；不增加宏 DSL、JSON 动作预设、逐帧反馈或直接按键/技能桥入口。桌面模块只承担原版 GUI 必需原语。
- **开发服 `dev` 随任务使用，常驻服 `live` 独立授权。** 交办开发、复现或验收任务即授权使用隔离开发服；开发任务不延伸到常驻服，不为开发准备角色条件，不写正式数据库或复制常驻数据。
- **不提交**原客户端资源（7z、EXE/DLL、IMG/WZ、NX）、安装器、账号、运行状态、`private/` 与 `tmp/`。资源转换必须显式给出 `--client-root`，输出位于资源目录之外。
- **拆单归维护者。** 执行会话只交付指定的一项任务；范围过大或受阻时说明缺口并交回，不自行拆单、改层级或接手下一项。
- **新增自动化门槛要交代依据**：它防的具体故障、现有保护为何不够、失败后如何恢复，并配回归测试。

第三方依赖、许可与构建接线见 [依赖管理](docs/DEPENDENCIES.md)；格式与文件组织见 [格式规范](docs/FORMATTING.md)；补给、清包与装备交易见 [补给工具与闭环](tools/BOT_SUPPLY.md)。

## 交付与验收

需要改动仓库的任务，助手自主完成开发、提交、PR、验收和合并。完整约定见 [交付流程](docs/DELIVERY.md)。

- 纯文档修改直接在 `main` 提交并推送，不建 Issue、分支或 PR。
- 其他改动从对齐后的远端基线开独立分支，按 [PR 模板](.github/pull_request_template.md) 提交，在 PR 记录对应提交、CI 结果与适用证据。
- 代码或构建输入有改动时，验收取对应提交的 CI 加匹配场景的真实客户端试用。服务端 CLI 成功只证明准备动作，不能替代入图、移动、战斗、取消或放键证据。
- 已通过且组件与场景未变的证据可引用复用。不改变运行行为的改动在 PR 说明试用不适用及理由。
- 必要验收未完成时 PR 保持待验收，不合并。

## 扩展点

- 局部约定：[web/AGENTS.md](web/AGENTS.md)（Next.js 版本差异）、[shared/scripts/AGENTS.md](shared/scripts/AGENTS.md)（示例与校准探针）、[workbenches/README.md](workbenches/README.md)（角色目录与生命周期）。
- Lua 公共接口只有 tick：[Tick Lua API](docs/LUA_TICK_API.md)，导航见 [Lua API](docs/LUA_API.md)，控制与取消见 [控制协议](docs/CONTROL.md)。绑定或语义变化时同步更新 tick 文档。
- 登录角色、执行与取消 Lua：[客户端技能](.agents/skills/beidou-pilot-client/SKILL.md)。开发服状态与角色条件：[开发服 CLI 技能](.agents/skills/beidou-cli/SKILL.md)。
- 讨论新能力或拆批排期时加载[需求共创](.agents/skills/beidou-pilot-requirements/SKILL.md)与 [Issue 规划](.agents/skills/beidou-pilot-issue-planning/SKILL.md)技能。
- 文档按 [文档索引](docs/README.md) 的类别写；`tmp/` 清理后不得留下失效路径。
