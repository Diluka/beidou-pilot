# 本轮 Hunt 战术

在工作台展开「协调器」，确认队号、地图和成员，查看「战术预演」。只读预演不发分工；共同有效时间满 60 秒才显示队伍实收 EXP/分，未测不作零收益。换台、在绳、等待和入区时间可能重叠，不能相加当总时间。实际到位看各成员回执，不看受理结果或候选平台。

登录后可从 `GET /api/fleet/dev/tactics` 取当前 `teams`，同源提交以下请求（替换为返回的队伍引用与名册版本）：

```http
POST /api/fleet/dev/tactics
Content-Type: application/json

{"partyRef":"p1","rosterVersion":3,"policy":"experience"}
```

返回 `202 {"ok":true,"policy":"experience","status":"accepted"}`。`409` 表示该区已无法确认该名册，重新查看当前队伍后再选，不按队号重发。默认 `fixed` 等宽分区；`free` 释放分区，继续本地原任务，不重发 Hunt。

`experience` 由后台按共同窗口计算。等宽基线、地形和全员能力核实后，允许首次限时试行平台分工。最短保持 60 秒，计入交接与入区后要求改善至少 10%；自由行动可胜出。覆盖暂不足不反复清退；120 秒仍未证实改善、现场拒绝或证据过期会回退。回退后本轮不自动重新试行。撤旧、放键、入区和续租仍由同一协调器处理。单端停止优先。

每区单独使用仓库私有目录 `private/botfleet/<environment>/tactics.sqlite`。工作线程写入确认的身份与选用方案；后台只为匹配该名册、偏好版本和方案起点的记录附加预演。重启仅允许同一主控、任务、场景与名册重新确认偏好，旧控件和平台签发失效。Redis 不可用时不依赖缓存建议，仍可选择等宽或自由行动。定向测试在 `web/` 运行 `node --test test/coop-tactics.test.ts test/tactics-panel.test.mjs test/coop-preview.test.ts`。
