# 狩猎双图复盘

在仓库根目录用 Node 24 执行。只读取明确点名的工作台，不登录客户端、不写工作台，也不依赖 Web 服务。把 `NAME` 换成工作台名。开发服用 `dev/NAME`；常驻服需单独授权，获授权后才可换成 `live/NAME`。若要让人和脚本看到**完全相同的一拍**，先留一份 JSON，再离线生成 HTML：

```bash
umask 077
mkdir -p tmp
capture=$(mktemp -d tmp/hunt-maps.XXXXXX)
tools/hunt-maps dev/NAME > "$capture/maps.json" &&
  tools/hunt-maps --replay "$capture/maps.json" --html > "$capture/maps.html"
```

用浏览器打开生成的 HTML，无须联网。只看最新快照可直接运行 `tools/hunt-maps dev/NAME --html` 并重定向输出。命令只写标准输出；请勿重定向到工作台文件，避免覆盖采样。地图、位置和时间仍属运行数据，请勿提交或公开发送。

## 判断数据是否可用

- 根目录取 Git 公共目录的父目录，与 `tools/hunt-stats` 一致。只打开 `private/workbenches/环境/NAME/bot/` 下的 `hunt-heat.json` 和 `hunt-trends.json`。缺图时相应分支为 `null`。检查是否开启指标、是否已有可用地形与有效狩猎采样；热力首发约需 5 秒。文件损坏、超限或链接越界会报错退出，请核对工作台或稍后重试。
- 默认输出 `beidou-hunt-maps-view/v1`。`heat.heatmap` 是热力层与连续桶；`trend.trends` 是目标与场景短窗；`trend.ranking` 来自同一份趋势文件，时间不匹配时为 `null`。页面只读这些投影，不重排、不回算逐帧记录。比率由表中的原量和有效分母计算，展示时取五位有效数字。
- `aligned` 为 `true` 表示运行轮次、请求、角色、地图、场景代次和地形一致，不表示同时采样、同一队伍或收益可比。`scene.id` 为上述身份的摘要，不输出原始角色、请求、运行或队伍 ID。`false` 时两份均只作历史；`null` 表示缺图。对象号只在本次连续观察段内有效。
- `ts_ms` 为发布墙钟（Unix 毫秒，秒级精度），`read_ms` 为本次读取时刻。热力发布不足 10 秒、趋势不足 2 秒才可标 `recent`；未来时间、缺时间、超期或离线回放均标 `history`。这只是文件新鲜度，不是在线状态或执行许可。各图的窗口、桶和 `last_sample_ms` 使用本轮起点后的毫秒，不能与墙钟直接相减。

## 看图与核对

- 每个玩家在场、队伍关系、共享条件分别成图。纵向按平台分行，横向按 X 左闭右开；同 X 不同平台不合并。各层独立着色：怪物为按有效时长加权的均数；实收经验、HP 下降、药食库存下降等按各自有效秒数计算；远端交战为有出手的桶数除以有效交战桶数。库存下降不证明服下 HP 药，HP 下降也不是实际总承伤。交战多不等于实收经验多。
- 无覆盖或无法确认显示为 `—`，有证据的零保留。低于 5 秒或 5 个交战桶标黄，不参与色阶。用连续 30 秒桶核对热点迁移，末桶可能未满；漏采不能证明平台已清空。
- 交战窗口按桶起点对齐角色、周围怪数和目标距离。只连接相邻且有样本的数值；方向、档位及理由照录生产端。相对距离变小也可能来自自己移动。短窗与同格近期背景分别展示；承压和收益属于场景，不能按对象分摊。

## 合成回放

`tools/hunt-maps --replay FILE` 接受上面导出的 JSON，也接受生产端 `beidou-hunt-maps/v1` 单图或同场合成文件。合成文件顶层需有 `scene`（`run_id`、`request_id`、`character_id`、`map_id`、`generation`、`terrain_version`），并至少带 `heatmap` 或 `trends` 之一；`ranking` 与 `trends` 平级。用 `web/test/hunt-maps.test.ts` 中的合成样例核对字段，或运行：

```bash
node --test web/test/hunt-maps.test.ts
```
