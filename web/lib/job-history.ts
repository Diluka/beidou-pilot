import { mkdirSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import type { JobSnapshot } from "./jobs.ts";
import { gachaSummary } from "./quick-actions.ts";

const labels = {
  open: "启动", close: "退出", build: "构建", rebuild: "重启", cli: "CLI", click: "画面点击", bot: "机器人指令",
  move: "移动", combat: "战斗", hunt: "狩猎", supply: "补给", gacha: "抽奖", revive: "复活", idle: "停止", "bot-start": "启动主控",
  "party-invite": "邀请入队", "party-leave": "退队", "party-disband": "解散队伍",
};

const errors: Record<string, string> = {
  input_busy: "主控会话已变化或输入被占用，请核对主控状态。",
  target_changed: "目标已变化，没有停止其他请求。", target_not_found: "未找到目标，请刷新后重选。",
  map_changed: "当前地图已变化，请刷新后重选。", map_unavailable: "当前地图无法确认。",
  party_changed: "队伍或场景已变化，请刷新。", party_blocked: "当前不满足队伍操作条件。",
  party_rejected: "客户端拒绝队伍操作。", hunt_disabled: "托管设置已关闭狩猎。",
  lifecycle_busy: "工作台正在启停。", client_not_running: "客户端尚未运行。",
  client_service_unavailable: "未连接到本轮客户端服务，请核对运行状态及镜像版本。",
  skill_range_unverified: "未能核实当前技能的攻击范围。",
  build_command_failed: "镜像准备失败。", bot_autostart_failed: "角色已入图，机器人自动启动未确认。",
  command_failed: "命令执行失败，请检查工作台状态。", history_write_failed: "结果保存失败，请核对当前状态，不要重发。",
  timeout: "等待超时，请核对当前状态，不要直接重发。", console_restarted: "控制台重启，结果未确认，请勿重发。",
};
const requestPattern = /^[a-f0-9]{32}$/;

// 日志、命令行、自由文本标签和 CLI 的诊断信息只供当前进程的 Web 详情查看。
export function publicJob(job: JobSnapshot): Omit<JobSnapshot, "output"> {
  const { id, role, source, action, status, exitCode, createdAt, startedAt, finishedAt, targetJobId,
    requestId, huntRequestId, runId, supplyStatus, gacha, noActiveManager, moveAccepted } = job;
  const category = action === "bot" && job.label.match(/机器人 (follow|status|kpq)$/)?.[1];
  const label = category ? `机器人 ${category}` : labels[action];
  const errorCode = job.errorCode && (Object.hasOwn(errors, job.errorCode) ||
    /^(?:(move|idle|combat|hunt|revive|supply|bot)_not_confirmed|action_unknown|party_unknown|open_timeout|superseded|cancelled)$/.test(job.errorCode))
    ? job.errorCode : status === "unknown" ? "unconfirmed" : status === "failed" ? "command_failed" : undefined;
  const resultMessage = gacha && (status === "succeeded" || status === "partial") ? gachaSummary(gacha) : (errorCode && errors[errorCode]) || {
    queued: undefined, running: undefined, deferred: "指令已排队，尚未确认执行，请勿重复提交。",
    accepted: "已受理，请查看实时状态。", partial: "补给部分完成，请核对库存。",
    cancelled: "已取消。", superseded: "已被更新的指令替换。", failed: "操作失败，请核对角色状态。",
    unknown: "结果未确认，请核对角色状态，不要直接重发。",
    succeeded: action === "party-invite" ? "邀请已发出，是否加入以队伍成员为准。" :
      action === "cli" || action === "click" ? "命令已执行，请另行确认游戏效果。" : "操作已完成。",
  }[status];
  return { id, role, source, action, status, label, exitCode, createdAt, startedAt, finishedAt, targetJobId,
    requestId: requestId && requestPattern.test(requestId) ? requestId : undefined,
    huntRequestId: huntRequestId && requestPattern.test(huntRequestId) ? huntRequestId : undefined,
    runId: runId && /^[A-Za-z0-9][\w.-]{0,127}$/.test(runId) ? runId : undefined,
    supplyStatus, gacha, noActiveManager, moveAccepted, errorCode, resultMessage };
}

export function openHistory() {
  const jobs = new Map<string, JobSnapshot>();
  const session = process.env.BEIDOU_WEB_SESSION_FILE?.trim();
  if (!session) return { jobs };
  const directory = path.dirname(session);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(path.join(directory, "jobs.sqlite"), { timeout: 500 });
  // 单进程、至多 100 项：一次替换整个摘要，停止回执和被取消的作业一起提交。
  db.exec("CREATE TABLE IF NOT EXISTS history (id INTEGER PRIMARY KEY CHECK(id=1), body TEXT NOT NULL)");
  const row = db.prepare("SELECT body FROM history WHERE id=1").get();
  if (row) {
    const summaries: Omit<JobSnapshot, "output">[] = JSON.parse(String(row.body));
    for (const summary of summaries) {
      if (summary.status === "queued" || summary.status === "running") {
        summary.status = "unknown";
        summary.errorCode = "console_restarted";
        summary.resultMessage = errors.console_restarted;
      }
      jobs.set(summary.id, { ...summary, output: "" });
    }
  }
  const update = db.prepare("INSERT OR REPLACE INTO history VALUES (1, ?)");
  return { jobs, save: (entries: JobSnapshot[]) => update.run(JSON.stringify(entries.map(publicJob))) };
}
