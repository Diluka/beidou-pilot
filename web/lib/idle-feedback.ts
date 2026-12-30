import type { JobSnapshot } from "./jobs.ts";
import { sameQuickRun, type QuickContext } from "./quick-actions.ts";

export type IdleFeedback = { role: string; quick: QuickContext } & (
  | { kind: "submitting" }
  | { kind: "error"; message: string }
  | { kind: "interrupt"; result: JobSnapshot }
  | { kind: "poll"; jobId: string; error?: string }
);

// 打断直接返回停止回执，普通停止则从自己的作业轮询取结果；两者都不能沿用上一个实例的反馈。
export function idleNotice(attempt: IdleFeedback | undefined, role: string, quick: QuickContext | null,
  currentJob: JobSnapshot | null, ready: boolean | null) {
  if (!attempt || attempt.role !== role || !sameQuickRun(attempt.quick, quick)) return null;
  if (attempt.kind === "submitting") return { tone: "pending", message: "正在请求停止当前动作…" };
  if (attempt.kind === "error") return { tone: "failed", message: `未确认停止：${attempt.message}` };
  const job = attempt.kind === "interrupt" ? attempt.result : currentJob;
  if (job?.role !== role || job.action !== "idle" || (attempt.kind === "poll" && job.id !== attempt.jobId)) return null;
  if (job.status === "queued" || job.status === "running") {
    if (attempt.kind === "poll" && attempt.error) return { tone: "failed", message: `停止结果查询失败：${attempt.error}` };
    return { tone: "pending", message: "正在等待机器人确认停止…" };
  }
  if (job.status === "deferred") return { tone: "pending", message: `停止请求已排队，尚未确认停止。${job.resultMessage}` };
  const confirmed = job.status === "succeeded";
  // 可能在领奖交接间隙停止。状态刷新后保留当次停止结果，不能仍提示主控未运行。
  if (job.noActiveManager && ready === true) {
    return confirmed
      ? { tone: "succeeded", message: "停止回执：当时已确认待命。机器人现已就绪。" }
      : { tone: "failed", message: "当时未确认停止。机器人现已就绪，请核对当前动作。" };
  }
  const message = job.resultMessage || "请核对当前任务和作业输出。";
  return {
    tone: confirmed ? "succeeded" : "failed",
    message: `${confirmed ? "停止回执" : "未确认停止"}：${message}`,
    recovery: job.noActiveManager,
  };
}
