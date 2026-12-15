# 同宿主协作网关

通过[工作台启动器](../../../workbenches/workbench)启动角色，按 [Web 手册](../../README.md)启动控制台，两者先后不限。无需填网关地址或角色名单。旧容器没有本次凭据和协作网卡，更新镜像后需按正常流程重建该角色；打开已运行实例不会换版本或签发新凭据。

## 网络与冷启动

[Web Compose](../../compose.yaml) 的 `coop-dev`、`coop-live` 分别是独立的内部桥接网络。Web 在各网段固定使用 `.2:3000`；动态地址仅分配 `.128/25`，Web 晚起或重建不改变目标。GUI 先起时，[启动器网络模块](../../../workbenches/coop-network)按相同参数预建本区网络，检查内部桥接、分区标签、子网和动态地址池。Redis 不接入这两张网，详见[缓存边界](STORE.md)。

[GUI Compose](../../../docker/compose.yaml) 仍用原游戏 `network_mode`。启动器在容器运行后才以 `--gw-priority -1` 加入本区网络，指定接口名 `coop0`；[GUI 出站规则](../../../docker/gui/network/coop.sh)只增加 `coop0` 到本区固定 IP 的 TCP 3000，不发布 GUI 端口，不改游戏 DNAT 和允许端口。网络不可用、地址冲突或 Docker 不支持该接线时，本次保留单机模式；修复网络后重建实例。已接入但 Web 尚未启动时，由 `bot-link` 在后台重试，不用重开游戏。

仅支持同一可信 Docker 宿主及其受控内部桥接网络。不要让不受信任的容器加入网络或占用预留地址，不向公网转发机器连接，不把内部 HTTP 地址换成外部服务。跨宿主或不可信链路必须先部署加密与服务身份验证，本实现不提供此模式。浏览器外部访问应使用 HTTPS，代理需保留 Host、正确的 `X-Forwarded-Proto` 和 WebSocket 升级。

## 独立验收栈

正常部署使用默认值。若同一宿主并存多套控制台，验收栈应使用独立检出、私有状态、管理令牌、端口、项目名、网络名及未使用的两个 `10.x.y.0/24` 网段。示例仅设置隔离参数，实际值应按本机路由选择：

```bash
export BEIDOU_COOP_PROJECT=pilot-check
export BEIDOU_COOP_PREFIX=pilot-check-coop
export BEIDOU_COOP_DEV_NET=10.251.242
export BEIDOU_COOP_LIVE_NET=10.251.243
```

同一组变量用于宿主启动器与 Web Compose；自定义项目使用 `docker compose -p "$BEIDOU_COOP_PROJECT" -f web/compose.yaml ...`。默认项目名 `beidou-pilot-web`，网络前缀 `beidou-coop`，两区网段前三段分别为 `10.251.240`、`10.251.241`。合成异区检查只用独立夹具，禁止接入常驻角色。回收前先关闭本次测试角色，避免移除仍有端点的网络。

## 凭据、会话和路由

- 启动器核对游戏网络和新增端点，再生成本次随机机器凭据。角色只读挂载自己的 `/run/beidou-coop/client.json`。服务端在主检出 `private/coop-bindings/<分区>/<工作台>/registration.json` 读取摘要、端点地址、运行 ID、容器 ID 和角色 ID，并与工作台的 `runtime/default/host.json` 对照。关闭和重建撤销旧登记；不复制凭据，不以 URL、命令行参数、日志或界面传递令牌。
- [自定义服务器](../../server.mjs)共用一个监听端口。`/socket.io/` 只接收 WebSocket；原 noVNC 路由独立处理。机器网络不能访问普通 HTTP、控制台订阅或 noVNC。`/bots` 要求 Socket.IO `auth` 中的 `environment`、`workbench`、`runId`、`token` 与登记和实际连接地址匹配。拒绝时检查分区、端点及是否仍是同一运行，不把凭据打印出来排障。
- `session.hello` 携带三项机器身份时只协商连接和能力。完整身份需与新鲜原生桥和主控快照中的角色、实例、运行脚本一致。握手成功先发 `sync.snapshot` 再给 ACK。仅对完整身份下发逐端分配；身份丢失时退回机器握手。补传必须先在本次连接核实过角色，只接收该角色样本。重复连接先通知旧端断开，再登记新端；各次收发都复核登记，空闲端也定期复核。
- `/console` 复用已有登录和精确 Origin 校验；单连接一次订阅一个 `hunt` 工作台或 `fleet` 分区视图。推送前再次核对会话与授权；退出登录、切换或 `view.unsubscribe` 后不再推旧内容。浏览器不持有机器凭据，也不能加入 Bot 房间。

## 回归

仓库根运行 `PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest test.test_coop_network`；在 Web 目录运行 `node --test test/coop-gateway.test.ts`。前者替代 Docker 边界验证冷启动、轮换、撤销、错误网络和出站规则；后者在回环地址用真实 Socket.IO 客户端验证 `dev/A → session.hello → sync.snapshot`、冒称 `dev/B` 或异区得到 `identity_mismatch`、主控更换、旧连接替换、订阅和登录撤销，并检查 HTTP 与模拟 RFB 升级不重复处理。真实入图、路由、Web 晚起及已登录 noVNC 画面另在隔离开发服验收，不能由回环测试推断。
