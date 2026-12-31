# Web 协作缓存

按 [Web 手册](../../README.md) 启动整套 Compose，服务 `redis` 同时启动。Web 不等待 Redis 就绪；无需为角色设置地址、端口或密码。开发时只启动 Node，未挂载套接字即按离线运行。

[Compose](../../compose.yaml) 使用 `redis:8-alpine` 镜像，采用 [Redis 8 提供的 AGPLv3 许可](https://redis.io/legal/licenses/#1)。Node 客户端 `redis` 按 [锁文件](../../pnpm-lock.yaml) 安装，许可 MIT。Redis 使用 `network_mode: none`、`port 0`，不加入任一游戏或协作网络。项目私有卷 `redis-socket` 只有 Redis 和 Web 挂载，Web 只读挂载；套接字允许不同 UID 连接，访问边界是卷的挂载权限。不要把卷共享给 GUI、其他项目或不可信进程。后端通过 `BEIDOU_REDIS_SOCKET` 读取路径，默认 `/run/beidou-redis/redis.sock`，不回退到宿主 TCP 服务。

## 故障判定

`CoopStore.health()` 只读最近状态，`probe()` 在后台检查连接与内存。登录、会话、管理、叫停、本地日志查询与分区文件锁不依赖此探测。

| 状态 | 含义和处理 |
| --- | --- |
| `offline` | 尚未连接、断连或超时。每次操作从建连到回复最多等待 750 ms，超时断开，后续探测或请求重新连接。离线不排队，不自动重发未知结果。 |
| `full` | 实例总数据预算 512 MiB，`noeviction` 不为新遥测淘汰活跃计划。写满时拒写，保留本地数据并标记缺口；等待过期回收或排查写入量，再通过探测确认恢复。此预算不是进程 RSS 上限。 |
| `ready` | 最近连接正常，不能据此认定旧任务、租约或角色状态有效。未启用 RDB 自动快照或 AOF，重启按空库处理。 |

[存储接口](store.ts) 的读取只有在 Redis 成功返回缺键时才返回 `null`。失败抛 `StoreError`，`reason` 为 `offline`、`full` 或命令被拒绝的 `rejected`，不向调用方转发原始连接错误。缓存只保存可重建投影，任务检查点以持久记录为准；超时可能发生在写入之后，不代表操作没有执行。恢复需复核身份、动作结果与业务截止，不能用缓存缺失重置提交意图。

业务层传入已验证的环境和键后缀，统一前缀 `bd:v1:<environment>:`。`set` 接受毫秒 TTL。`eval` 只用于后端固定脚本，所有键从 `KEYS` 传入，数据放在 `ARGV`；禁止拼接外部脚本或直接转发客户端指令。

## 验证

在 Web 目录运行 `node --test test/coop-store.test.ts`，不访问真实服务。现场仅在专用隔离 Compose 项目使用独立卷、网络、管理令牌和测试角色：先只启动 Web 检查登录与实例列表，再启动 `redis` 验证恢复；中断该项目的 `redis` 后刷新角色、通过该项目专用 MCP 执行 `pilot client idle dev/NAME`，用 `pilot job get JOB_ID` 查停止作业并核对放键，最后恢复缓存，确认会话仍在、旧分配未恢复。容量测试只在可销毁实例临时调低 `maxmemory`，验证拒写且已存计划未被淘汰。不要对已有部署执行故障注入。
