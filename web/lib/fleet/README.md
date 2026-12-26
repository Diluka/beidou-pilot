# 同图 Hunt 的写权与回执

`tools/botfleet status dev` 只读。看 `owner`（最近持锁的 `web` 或 `cli`）、`writer`（`bot-link` 或 `file`）、心跳和 `groups["队号:地图号"]`，不能只看磁盘上是否还有分配。`plan` 只预览等宽候选，不代表实际采用。操作与本地边界见[分区手册](../../../docs/BOT_COORDINATION_SERVICE.md)。

## 交接与回退

1. Web 的每区 worker 和独立 CLI 竞争同一个 `private/botfleet/<区>/.lock`。CLI 未取得锁返回 3；Web 未取得锁只收旁路观察，稍后重试。`status` 和 `plan` 不参与竞争。
2. 新持锁者先收回残留的 `bot/coord-writer.json` 授权，读取最后实际发布的 `coord.conf`，按同一身份撤销旧租。写权交接与 Python 检查授权、原子替换文件共用角色 `bot/` 目录上的短时 `flock`，避免旧连接在新写者接管后覆盖文件。不可证明已解除时等到最后租期结束；新进程用新 epoch 重新发现，不沿用旧确认。
3. Web 同时核对本地发布和网关快照。全组能力、身份、地图、边界及队伍证据匹配，至少两次不同观察相隔 1 秒，才创建本轮 Hunt 任务。各端单独授权，授权文件只有接收者、任务上下文及计划身份，没有范围或动作。分配写入任务检查点后才下发；只有本端 bot-link 能将其落入 `coord.conf`。旧端缺能力、断线或比对失败分别显示 `unsupported_capability`、`link_offline` 或 `link_mismatch`，不会自动改由 Web 写文件。
4. 如需退回文件通道，先停 Web 的该区协调器，确认原进程已释放锁，再运行 `tools/botfleet run dev`。反向切换先结束 CLI，再让 Web 持锁。不要删除锁、修改授权文件或手工重放旧分配。强停后仍按第 2 步恢复。单个角色始终用原入口停止；命令、技能和采样偏好不由协调器更改。

## 如何判读执行

- `hold` 放键与 `active` 生效均核对真实主控回执及其网络投影。写入成功、传输 ACK、单端确认均不能使全组进入 `steady`。等宽沿用 schema 2；平台仅在 `active` 使用 schema 3 的 `terrain_version` 和 `platforms`。以 `confirmed` 为准：带 `advisory:true` 表示已确认[选场建议](../coop/PROTOCOL.md#自动分工的区域建议)，不要求入区；不带则仍须实际到位。切换偏好或建议能力变化时先撤旧再全员 `hold`，自由行动只撤约，不重发 Hunt。
- `assignment.result` 只有在持锁 worker 核验并写入检查点后才确认；同一份结果重试不重复生效。清退期仍接收精确匹配的解除回执，记录 `release_result`。本地已解除但回执丢失时，仍按原截止保守等待；身份已明确变化则旧分工不再适用。停机无法继续收回执时由下次接管复核。
- 实机发现过单侧漏收续租，另一侧已采纳但整组因等待旧租期而退出。下发不等于已落盘：下次轮询仍未确认时，同一连接、同一轮且本地尚未发布该修订，最多补投一次原消息（`redelivery`）。不改版本、不延长截止、不重发游戏动作。已落盘、对端变化或无法核实文件时不补投，仍按原期限清退。
- 新鲜度 2.5 秒、租期 8 秒、剩余 4 秒续期、确认裕量 1.5 秒、连续入区上限 30 秒。断流、过期或拒绝都不能续租。长帧后的本地核验与放键仍由 Lua 负责。

定向验证：在 `web/` 执行 `node --test test/coop-dispatch.test.ts test/fleet-engine.test.ts test/fleet-runtime.test.ts`，在仓库根执行 `PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=cli python3 -m unittest test.test_coop_assignment -v`。这些夹具不能证明真实游戏进展或放键。
