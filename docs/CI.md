# CI 与合并验收

[CI 工作流](../.github/workflows/ci.yml) 在 PR 创建、重新打开或更新提交时运行，也在提交进入 `main` 后运行；两者都保留 `workflow_dispatch` 手动触发，可在 PR 事件异常时对指定分支重跑（检查结果照常关联到该分支当前提交）。每次运行包含以下独立检查：

| 检查名称 | 执行内容 |
| --- | --- |
| `Python offline tests` | Ubuntu 24.04、Python 3.14，运行 CLI 离线合同、开发服入口和 Bot Lua 回归测试 |
| `Web console` | Ubuntu 24.04、Node 24、pnpm 11.29.0、Python 3.14。编译本机 IMG 库，运行 Web 单测、ESLint、TypeScript、Next.js production build，并构建带独立 IMG 库的控制台镜像 |
| `GUI image build` | Ubuntu 24.04，使用 `docker/gui/Dockerfile` 和占位桥工件构建包含 CLI、Lua 与 GUI 运行环境的镜像 |

[代码格式检查](../.github/workflows/format.yml) 同样在 PR 更新与 `main` 推送时运行，并支持 `workflow_dispatch` 手动触发。客户端测试与镜像构建从当前提交检出源码并递归初始化固定版本子模块。CLI 测试环境安装 `PyYAML==6.0.3`；其中 tick Lua 合同使用 runner 自带的 `gcc/g++` 编译真实共享 tick Runtime 和固定 Lua 源码，适配器只模拟原生输入与释放边界。Web 检查使用锁文件冻结依赖并构建 Next.js standalone 产物和多阶段 Docker 镜像。GUI 镜像的 IMG 解析器在 builder 编译，运行层安装 Wine、VirtualGL 和客户端运行依赖。镜像安装同一份 CLI 与内置 Lua；离线测试与 CI 内部镜像构建使用当前检出的提交，构建输入固定为当前检出。CI 用占位桥工件验证镜像打包，真实桥工件由 Windows 工作流构建。

[Windows 桥工作流](../.github/workflows/agent-bridge.yml) 另在 PR、`main` 推送和手动触发时执行 `Windows bridge build`。它在 Windows 2022 / VS2022 中从固定 Detours 源码构建 x86 库及桥 DLL，并上传含来源清单、日志和许可证的 `maple-agent-bridge-win32` 工件。构建与下载说明见[桥构建文档](../beidou-ijl15/docs/agent-bridge-build.md)。

## 本地复现

Web 的图鉴集成测试使用原版格式的合成数据，先编译本机解析库。直接构建 Web 镜像需要 `imgsrc` 和 `notices` 两个额外上下文，只复制指定的源码和许可，见 [Web 验证](../web/README.md#验证)。

从仓库根执行，先初始化依赖：

```bash
git submodule update --init --recursive
```

准备 Python 3.14（安装 `PyYAML==6.0.3`）、`gcc/g++` 和 Make 后，先构建当前检出目录的共享 IMG 解析库，再运行与 CI 相同的离线测试入口：

```bash
make -C shared/img build/libbeidou-img.so
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest discover -s cli/test -t cli -v
python3 docker/dev-server/test_cli.py
PYTHONDONTWRITEBYTECODE=1 python3 docker/dev-server/test_character_fixture.py
bash bot/test/run.sh
```

Bot 入口先通过 [MockClient](MOCK_CLIENT.md) 在真实共享 Runtime 中运行正式 Lua 包，再跑独立算法和协议测试。定位首拍失败可单独运行 `bash bot/test/run.sh bot/test/client/start.lua`。这项检查能发现过去仅编译入口、直接调用内部模块漏掉的主控运行错误。若失败，按出错会话与 Lua 栈检查装载、条件和输入，修复或撤回引入问题的改动，再复跑单场景和全量。模拟观察、派发回执和游戏内实际结果须分别说明。

解析库是本地构建产物，新的 worktree 不会继承其他检出的产物；缺少它时，依赖地图、物品等静态资料的测试会返回 `img_parser_unavailable`；按该错误区分环境问题与逻辑回归。

从仓库根运行以下命令，检查待测提交的镜像和容器内 CLI（将 `NAME` 和 `REF` 换成开发角色名和提交）：

```bash
mkdir -p tmp/ci-reproduction
workbenches/workbench dev/NAME build --ref REF > tmp/ci-reproduction/build.json
image_tag=$(jq -er .data.preparation.client_image.tag tmp/ci-reproduction/build.json)
docker run --rm --pull never --entrypoint beidou-pilot "$image_tag" --help
```

镜像构建不连接游戏服。CI job 内部直接使用 `docker/gui/Dockerfile`；工作台通过 `build` 使用选定的 Git 提交。打包检查显式选择 `beidou-pilot` 帮助入口。

再次执行同一条 `build` 并保存另一份结果，可比较 `data.preparation` 中各阶段的 `outcome/duration_ms` 与实际镜像 ID。GUI 报告复用已有桥 manifest。`data.current_instance` 用于核对所属实例与准备镜像的关系；准备不改变运行中的客户端。失败时结合 `error.stage`、已完成阶段及 stderr 定位问题，本次产物以实际构建结果为准。

网络需能下载子模块、基础镜像及发行版构建包。确认网络权限并按项目网络规则选择代理后，可在启动构建前导出 `HTTP_PROXY`、`HTTPS_PROXY` 和 `NO_PROXY`；统一入口按 Docker 标准 build args 透传这些变量。代理地址须能从构建网络访问，文档不固定本机地址。

两个 Dockerfile 默认使用国内镜像源（基础镜像可用 `WINE_BASE`、`NODE_IMAGE` 指定），可用 build args 换回官方源：GUI 镜像的 `UBUNTU_ARCHIVE_MIRROR`、`UBUNTU_SECURITY_MIRROR`、`WINE_APT_MIRROR`，Web 镜像的 `ALPINE_MIRROR`、`NPM_REGISTRY`。CI 显式传官方源，检查门禁不依赖第三方镜像。apt/apk 包、corepack 与 pnpm store、Next 构建缓存以及 VirtualGL 安装包都挂成 BuildKit 构建缓存，重复构建直接复用；它们不进入镜像层，执行 `docker builder prune` 清理构建缓存后会重新下载。基础镜像与 Docker Hub 加速属于 Docker 守护进程配置，不在仓库内。

GUI 镜像拆成基础层与应用层。`docker build --target base --tag local/beidou-pilot-gui-base:latest .` 只构建 Wine 运行库、VirtualGL 与账号环境；工作台 `build` 每次先重建这个本地标签（未变化时命中缓存，只需一两秒），再用 `GUI_BASE_IMAGE` 构建只含 CLI、Lua 与桥工件的应用镜像。不传 `GUI_BASE_IMAGE` 时基础层内联构建，`docker compose build` 与 `up` 仍可从零自行完成，不需要先预构建基础镜像。基础层失效后重跑同一条 `--target base` 命令即可；构建缓存被清理时基础层仍从该标签复用，只有解析器的编译工具链需要重新安装。

用 `workbenches/workbench dev/NAME build --ref REF` 选择客户端版本。默认由 `gh` 获取所选提交成功的 Windows 桥 CI 工件；`--skip-ci` 可复用原生输入匹配的本地缓存。运行时使用当前启动器配套的 GUI Compose，挂载原客户端、只读 `Data/` 和所选角色目录。打包检查须确认容器内 CLI 可执行。

## 查看结果与合并

在 PR 的 Checks 页面查看对应提交的检查，也可从仓库 [Actions](https://github.com/Diluka/beidou-pilot/actions/workflows/ci.yml) 页面查看日志。命令行入口为：

```bash
gh pr checks PR编号 --repo Diluka/beidou-pilot
```

代码或构建改动按惯例在 PR 当前提交适用的 `Python offline tests`、`Web console` 和 `GUI image build` 均通过后合并。失败、缺失、未运行或跳过的检查如实记录并处理；远端 CI 结果作为 CI 通过的依据。探索调试可先做本地检查和有界客户端试验；正式验收使用对应提交的检查结果。

纯文档修改按 [AGENTS.md](../AGENTS.md#交付与验收) 的简易流程直接提交并推送 `main`，以内容核对与差异检查为准。推送触发的自动检查仍保留，结果按实际状态记录。

CI 验收是日常协作约定，不配置为远端强制检查门禁。主分支的 `default` 规则仅保留禁止删除和非快进更新保护。

CI 的镜像检查用占位桥工件覆盖 GUI 镜像打包；真实桥 DLL 由独立 Windows 工作流构建，完整 GUI 镜像按改动在本地用匹配工件构建验证。CI 保持离线，实际游戏效果另行验证。正式验收、回归范围和证据复用统一按[验收约定](DELIVERY.md#验收记录)执行，只补实际受影响的路径；未改变组件的有效证据可引用复用。纯文档、CI 等不改变客户端运行行为的改动，可以在 PR 说明游戏试用不适用及理由。

## 版本与实例隔离验收

客户端验收使用与需求匹配的真实角色和场景。可在 `dev` 独立准备条件，再用所选提交的 GUI 客户端执行并观察结果，作为正式证据。记录分区、版本、场景和实际结果；服务端设置或离线合同与游戏内验证分别记录。样本在 `dev` 准备，`live` 按已有计划和授权使用。

涉及两个实例时，在开发服选两个独立角色：A 以提交 X 启动，B 以提交 Y 启动，核对各自的 `source_revision/image/run_id`。A 的观察、最小动作、取消放键和关闭仍使用 X；B 使用 Y，A 关闭不影响 B 或开发服。统一入口路由与容器内真实结果分别记录；两端受影响的路径分别验证。

正式证据以 PR 提交及实际运行组件为准。由主提交导出的镜像对应已提交源码，GUI 工件需包含本次原生输入。已有实例保持启动时的版本，升级以正常关闭后新建实例完成。
