# 北斗工作台 Web 控制台

该 Next.js 应用把宿主 [`workbenches/workbench`](../workbenches/workbench) 和 [`tools/botctl`](../tools/botctl) 暴露为经过认证的本机管理界面。它用于列出角色工作台及运行状态、启动/退出、构建或重建指定提交、发送机器人邮箱快捷指令、执行角色 CLI、读取日志，以及通过 noVNC 实时查看并控制 Xvfb 桌面。

## 安全边界

- 浏览器不接触 Docker socket、账号文件或角色目录；服务端只通过固定的宿主入口执行参数数组，不使用 shell 拼接。
- 所有 API 和远程控制 WebSocket 都要求 `BEIDOU_WEB_TOKEN` 或 `BEIDOU_WEB_TOKEN_FILE`。登录后使用可撤销的随机服务端会话和 HttpOnly、SameSite=Strict cookie；变更请求和 WebSocket 握手另校验 `Origin`。会话、Web 作业和远程控制租约只保存在单个服务进程内，控制台重启后需重新登录，运行中的工作台状态仍以容器为准。
- Docker 部署默认发布到宿主全部网络接口。请用宿主防火墙限制来源，只在可信局域网或 VPN 内开放；跨不可信网络时应在前面使用 TLS 反向代理。代理须保留外部 `Host`、覆盖客户端传入的 `X-Forwarded-Proto`，并允许同一 3000 端口的 WebSocket `Upgrade`。
- 该服务能控制宿主 Docker，属于高权限管理服务。只部署在 beidou-pilot 工作台宿主上。
- “快捷指令”是伴游机器人的文件邮箱 `follow/hunt/stay/status/stop`，不是游戏聊天发送接口。
- noVNC 默认内嵌在当前工作台页面，切换工作台会释放该内嵌连接；按“弹出”会把当前连接迁移到独立窗口，主页面随后可继续选择其他工作台。不同工作台的独立窗口可同时保持控制，关闭单个窗口只释放对应工作台。
- 控制租约按工作台隔离，同一工作台的输入仍由既有输入锁串行化。GUI 容器按连接启动 `x11vnc -inetd`，RFB 只经过 `docker exec` 的标准流，不监听或发布 5900/6080 端口，也不开放剪贴板。
- 远程会话持有现有 `maple-input.lock`，活动 Lua 或残留按键会阻止接管；清洁断线会先按 RFB 顺序补发键鼠释放，再让单次 x11vnc 按 socket EOF 自然退出并复核输入状态。宿主意外消失或 RFB 输入残缺时保留进程和锁，直到重启工作台，避免持键断线关闭 X 显示。接管期间其他 CLI 输入命令返回 `input_busy`。

## Docker 部署

容器中的工作台脚本会把绝对路径传给宿主 Docker daemon。因此主检出、原客户端目录和 Data 目录必须以**与宿主相同的绝对路径**挂载进 Web 容器。以下变量应与主检出 `private/workbenches/config/resources.json` 一致。

先创建至少 6 字符的控制台令牌，并准备只读 GitHub Actions 令牌。控制台可使用便于本地输入的短令牌，但监听非回环地址时应改用高强度随机值。GitHub 令牌用于指定提交没有本地桥工件时调用 `gh run list/download`，至少需要读取本仓库 Actions 工件：

```bash
mkdir -p private/workbenches/web
openssl rand -base64 32 > private/workbenches/web/token
gh auth token > private/workbenches/web/github-token
chmod 600 private/workbenches/web/token private/workbenches/web/github-token
```

准备环境变量。示例中的资源路径需替换为本机真实绝对路径：

```bash
export BEIDOU_REPOSITORY_ROOT="$(git rev-parse --show-toplevel)"
export BEIDOU_GUI_CLIENT_ROOT=/absolute/path/to/original-client
export BEIDOU_GAME_DATA_ROOT=/absolute/path/to/Data
export BEIDOU_WEB_TOKEN_FILE="$BEIDOU_REPOSITORY_ROOT/private/workbenches/web/token"
export BEIDOU_GITHUB_TOKEN_FILE="$BEIDOU_REPOSITORY_ROOT/private/workbenches/web/github-token"
export BEIDOU_UID="$(id -u)"
export BEIDOU_GID="$(id -g)"
export DOCKER_GID="$(stat -c %g /var/run/docker.sock)"
export BEIDOU_WEB_PORT=3000
```

构建并启动：

```bash
docker compose --file web/compose.yaml up --build -d
```

打开 `http://127.0.0.1:3000`，输入令牌文件内容。查看状态和日志：

```bash
docker compose --file web/compose.yaml ps
docker compose --file web/compose.yaml logs --tail 200 web
```

停止控制台不会停止任何角色客户端：

```bash
docker compose --file web/compose.yaml down
```

### Docker 部署要求

- 宿主已有 Docker Engine、Compose 插件、Git 工作树和 `/dev/dri/renderD128`。
- `BEIDOU_UID:BEIDOU_GID` 能读写主检出的 `private/workbenches/` 与 `tmp/`。
- `DOCKER_GID` 对应 `/var/run/docker.sock` 的宿主组。
- 原客户端和 Data 路径只读挂载；角色工作台和构建缓存仍位于主检出。
- Web 控制台保持单容器、单 Node 进程运行，不使用 cluster 或多个副本；内存会话与每工作台控制租约依赖这一边界。
- 远程控制要求角色客户端使用包含 `x11vnc` 与 `/opt/beidou/vnc-tunnel.py` 的当前 GUI 镜像；旧实例需要通过控制台或工作台重新构建。
- 指定分支或提交只解析本地 Git ref，不自动 fetch。需要远端新提交时先在宿主安全地获取；没有匹配的本地桥缓存时，控制台使用 GitHub 令牌只读下载该提交的成功 CI 工件。

## 本地开发

```bash
cd web
corepack pnpm install --frozen-lockfile
BEIDOU_REPOSITORY_ROOT="$(git rev-parse --show-toplevel)" \
BEIDOU_WEB_TOKEN='123456' \
corepack pnpm dev
```

开发服务默认监听 `http://localhost:3000`，适合调试 Next.js 页面和 API；生产自定义服务器才提供认证 RFB WebSocket。需要在宿主本地调试完整远程控制时，先执行 `pnpm build`，再用同样的环境变量执行 `pnpm start`。不要将开发模式直接暴露到不可信网络。

## 验证

```bash
cd web
corepack pnpm test
corepack pnpm lint
corepack pnpm typecheck
corepack pnpm build
docker build --file Dockerfile --tag local/beidou-pilot-web:test .
```

Next.js 固定为 16.4.6，Node.js 使用 24，pnpm 固定为 11.29.0。
