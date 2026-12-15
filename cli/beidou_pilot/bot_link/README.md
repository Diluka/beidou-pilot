# 角色通信进程

GUI 启动游戏后，在协作网络规则就绪时以同一普通用户运行 `python3 -P -m beidou_pilot.bot_link`。不需要打开浏览器或填写地址。它只列入关机清理，不列入 GUI 必需进程；进程停止、Web 不在或 Redis 拒写时，主控、采样、快捷停止和离线 `tools/hunt-stats` 不依赖它。账号模式没有角色绑定，不能代替角色上线。

工作台自动准备只读的 `/run/beidou-coop/client.json`。进程等待机器凭据，以 WebSocket 连接 `/bots`；初连失败按 1、2、4、8 秒封顶退避，意外断线由 Socket.IO 重连，明确认证拒绝等凭据更新。日志在本次运行的 `bot-link.log`，不打印认证参数。GUI 镜像单独安装 python-socketio 5.16.0、python-engineio 4.15.3 和 aiohttp 3.14.5；CLI 与离线测试不导入它们。

- 握手先核对运行身份。仅当登记角色、当前桥、正在运行的主控脚本、地图和场景与主控发布相符时上报现场。只发送地图、站位、分区观察及核验过的回执；原文件修改时间和 `sample_seq` 决定有效性，2.5 秒后失效。连接心跳不延长现场。`coordination=off` 仍能统计，不能接受新分工。
- 主控按 `metrics_enabled` 决定是否写样本。本进程不生成样本，从 `hunt.1.jsonl`、`hunt.jsonl` 增量读取本角色记录。每次最多一个待确认批次，最多 64 点、64 KiB 原文，同轮同场；缺换行留待下次。仅使用按工作台隔离、键为 `run:character_id:map_id:scene_generation` 的连续游标，以及本批 ACK 单独确认的 `committed` 序号。没收到确认就退避重发，优先送新状态。重连未提供游标时重读两代，由接收端幂等处理；超出本地轮转的缺口不能凭空恢复。旧主控与过时样本不带当前现场身份。
- 分区下行只交给 `AssignmentWriter` 核对写权、身份、上下文和租期；文件成功不证明动作已执行。执行结果来自之后的主控 `applied`。网络层没有 CLI、按键或脚本执行入口。

在仓库根执行：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest test.test_bot_link -v
# 已安装 Web 依赖时，另用 GUI 对应依赖验证真实 Python 与 Node 握手。
BEIDOU_LINK_INTEROP=1 PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli \
  uv run --no-project --with 'python-socketio[asyncio_client]==5.16.0' \
  --with 'python-engineio==4.15.3' --with 'aiohttp==3.14.5' python -m unittest test.test_bot_link -v
```

互通测试只读临时角色夹具，网关只监听回环地址，接收器返回测试游标；不接触工作台、真实游戏或 Redis，不作为持久化证明。实际试用另需在获授权开发工作台验证无 Web 开猎、Web 晚到、断网和通信进程退出/重启；按本地原请求、采样序号与终态对照，再检查停手放键。
