import { spawn } from "node:child_process";
import crypto from "node:crypto";
import path from "node:path";
import type { ActionRequest } from "./contracts.ts";
import { repositoryRoot, signalProcessGroup } from "./processes.ts";
import type { ProcessStep } from "./workbenches.ts";
import { quickJobReceipt, type SupplyStatus } from "./quick-actions.ts";
import { openHistory, publicJob } from "./job-history.ts";

export { publicJob };
export class JobBusy extends Error {}
export type JobSource = "web" | "agent" | "director";
export type JobStatus = "queued" | "running" | "accepted" | "succeeded" | "partial" | "failed" | "cancelled" | "unknown" | "superseded";

export interface JobSnapshot {
  id: string;
  role: string;
  source: JobSource;
  runId?: string;
  targetJobId?: string;
  requestId?: string;
  label: string;
  action: ActionRequest["action"];
  status: JobStatus;
  output: string;
  exitCode: number | null;
  resultMessage?: string;
  noActiveManager?: true;
  huntRequestId?: string;
  supplyStatus?: SupplyStatus;
  errorCode?: string;
  moveAccepted?: boolean;
  createdAt: string;
  startedAt: string | null;
  finishedAt: string | null;
}

type JobStore = ReturnType<typeof openHistory> & {
  activeByRole: Map<string, string>;
  idleInterrupts: Set<string>;
};

const globalJobs = globalThis as typeof globalThis & { __beidouWorkbenchJobs?: JobStore };
function jobStore(): JobStore {
  return globalJobs.__beidouWorkbenchJobs ??= { ...openHistory(), activeByRole: new Map(), idleInterrupts: new Set() };
}
const maximumJobOutput = 256 * 1024;
const INTERRUPTIBLE_ACTIONS = new Set<ActionRequest["action"]>([
  "move", "combat", "hunt", "supply", "revive", "idle",
]);

function append(job: JobSnapshot, text: string): void {
  job.output += text;
  if (job.output.length > maximumJobOutput) {
    job.output = `[较早输出已截断]\n${job.output.slice(-maximumJobOutput)}`;
  }
}

function publicCommand(step: ProcessStep): string {
  return `${path.basename(step.program)} ${step.display}`;
}

function runStep(job: JobSnapshot, step: ProcessStep): Promise<{ code: number; stdout: string; timedOut: boolean }> {
  if (step.run) return step.run().then(result => {
    append(job, result.stderr);
    return { code: result.code, stdout: result.stdout, timedOut: false };
  });
  return new Promise((resolve, reject) => {
    append(job, `\n$ ${publicCommand(step)}\n`);
    const child = spawn(step.program, step.arguments, {
      cwd: repositoryRoot(),
      env: process.env,
      shell: false,
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let timedOut = false;
    let settled = false;
    let killTimeout: ReturnType<typeof setTimeout> | null = null;
    const timeout = setTimeout(() => {
      timedOut = true;
      signalProcessGroup(child, "SIGTERM");
      killTimeout = setTimeout(() => signalProcessGroup(child, "SIGKILL"), 5_000);
      killTimeout.unref();
    }, step.timeoutMs);

    let stdout = "";
    let pending = "";
    child.stdout.setEncoding("utf8").on("data", (text: string) => {
      append(job, text);
      if (stdout.length <= maximumJobOutput) stdout += text;
    });
    child.stderr.setEncoding("utf8").on("data", (text: string) => {
      append(job, text);
      if (job.action !== "move" && job.action !== "combat" && job.action !== "hunt") return;
      const lines = (pending + text).split(/\r?\n/);
      pending = lines.pop()!.slice(0, 128);
      for (const line of lines) {
        const match = /^BEIDOU_REQUEST_ID=([a-f0-9]{32})$/.exec(line);
        if (match) job.requestId = match[1];
        if (job.action === "move" && line === "移动请求已受理，正在等待到达确认。") job.moveAccepted = true;
      }
    });
    child.once("error", (error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      if (killTimeout) clearTimeout(killTimeout);
      reject(error);
    });
    child.once("close", (code, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      if (killTimeout) clearTimeout(killTimeout);
      if (timedOut) append(job, `\n命令等待超过 ${step.timeoutMs}ms，已请求停止。\n`);
      resolve({ code: timedOut ? 124 : code ?? (signal ? 128 : 1), timedOut,
        stdout: stdout.length <= maximumJobOutput ? stdout : "" });
    });
  });
}

async function runJob(job: JobSnapshot, steps: ProcessStep[], target?: JobSnapshot): Promise<void> {
  job.status = "running";
  job.startedAt = new Date().toISOString();
  try {
    for (const step of steps) {
      const { code, stdout, timedOut } = await runStep(job, step);
      job.exitCode = code;
      if (timedOut || code === 124 || (job.action === "bot" && code !== 0 && job.output.includes("回执等待超时"))) {
        job.status = "unknown";
        job.errorCode = "timeout";
        job.resultMessage = "未确认游戏结果，请先核对角色状态，不要直接重发。";
        return;
      }
      if (job.action === "cli" || job.action === "click") {
        if (code === 0) continue;
        job.status = "failed";
        return;
      }
      let receipt = null;
      try {
        const expectedId = target ? target.requestId ?? target.huntRequestId : job.requestId;
        receipt = quickJobReceipt(JSON.parse(stdout), job.action, expectedId);
      } catch (error) {
        if (!(error instanceof SyntaxError)) throw error;
      }
      if (!receipt || (receipt.confirmed && code !== 0)) {
        job.resultMessage = "未收到可确认的操作结果，请检查完整输出和角色状态。";
        job.status = code === 0 || target ? "unknown" : "failed";
        job.errorCode = job.status === "unknown" ? "unconfirmed" : "command_failed";
        return;
      }
      job.resultMessage = receipt.message;
      job.noActiveManager = receipt.noActiveManager;
      if (!receipt.confirmed) {
        const reason = receipt.errorCode;
        job.errorCode = reason;
        if (reason === "cancelled" || reason === "superseded") job.status = reason;
        else if (!receipt.noActiveManager && /(?:^|_)(timeout|unknown|not_confirmed|unconfirmed|interrupted)$/.test(reason ?? "")) {
          job.status = "unknown";
        } else job.status = "failed";
        return;
      }
      job.huntRequestId = receipt.huntRequestId;
      job.supplyStatus = receipt.supplyStatus;
    }
    job.status = !steps.length ? "unknown" : job.huntRequestId || job.action === "bot" ? "accepted" :
      job.supplyStatus === "partial" ? "partial" : "succeeded";
  } catch (error) {
    append(job, `\n${error instanceof Error ? error.message : "后台作业失败。"}\n`);
    job.exitCode = 1;
    job.status = "failed";
  } finally {
    job.finishedAt = new Date().toISOString();
    const cancelled = job.status === "succeeded" && target?.status === "accepted" && target.action === "hunt";
    if (cancelled) {
      target.status = "cancelled";
      target.resultMessage = "已确认停止狩猎。";
      target.finishedAt = job.finishedAt;
    }
    const store = jobStore();
    try {
      store.save?.([...store.jobs.values()]);
    } catch {
      // 作业可能已生效，不能让存盘异常变成重新执行的理由。磁盘上的待执行记录重启后同样为未知。
      job.status = "unknown";
      job.errorCode = "history_write_failed";
      job.resultMessage = "作业结果保存失败，请核对角色状态，不要直接重发。";
      if (cancelled) {
        target.status = "unknown";
        target.errorCode = job.errorCode;
        target.resultMessage = job.resultMessage;
      }
    }
  }
}

export async function startJob(role: string, action: ActionRequest["action"], label: string, steps: ProcessStep[],
  options: { source?: JobSource; targetJobId?: string; runId?: string } = {}):
    Promise<{ job: JobSnapshot; interrupt: boolean }> {
  const store = jobStore();
  const active = store.activeByRole.get(role);
  const main = activeJob(role);
  const target = options.targetJobId !== undefined ? store.jobs.get(options.targetJobId) : undefined;
  if (options.targetJobId !== undefined && (action !== "idle" || !target || target.role !== role ||
      !(target.requestId ?? target.huntRequestId) || (active ? target.id !== main?.id :
        target.action !== "hunt" || target.status !== "accepted"))) {
    throw new JobBusy("目标作业已变化，无法定向停止，请刷新后核对。");
  }
  // 停止随时可用：只要当前是快捷游戏作业就允许打断，不再要求移动已被受理。
  const interrupt = action === "idle" && main !== null && INTERRUPTIBLE_ACTIONS.has(main.action);
  if (store.idleInterrupts.has(role) || (active && !interrupt)) {
    throw new JobBusy("该工作台已有运行中的 Web 作业。");
  }
  if (!interrupt && store.activeByRole.size + store.idleInterrupts.size >= 32) {
    throw new JobBusy("Web 控制台已有过多运行中的作业，请等待现有作业结束。");
  }
  const job: JobSnapshot = {
    id: crypto.randomUUID(),
    role,
    source: options.source ?? "web",
    targetJobId: options.targetJobId ?? (interrupt ? active : undefined),
    runId: options.runId,
    label,
    action,
    status: "queued",
    output: "",
    exitCode: null,
    createdAt: new Date().toISOString(),
    startedAt: null,
    finishedAt: null,
  };
  // 先记账再启动；写入失败时不占用角色，也不会执行子进程。
  const entries = [...store.jobs.values(), job];
  if (entries.length > 100) {
    const oldest = entries.findIndex(candidate => candidate !== target &&
      candidate.status !== "queued" && candidate.status !== "running");
    if (oldest >= 0) entries.splice(oldest, 1);
  }
  store.save?.(entries);
  store.jobs = new Map(entries.map(entry => [entry.id, entry]));
  if (interrupt) {
    store.idleInterrupts.add(role);
    try {
      await runJob(job, steps, target);
      return { job: { ...job }, interrupt: true };
    } finally {
      store.idleInterrupts.delete(role);
    }
  }
  store.activeByRole.set(role, job.id);
  queueMicrotask(() => void runJob(job, steps, target).finally(() => store.activeByRole.delete(role)));
  return { job: { ...job }, interrupt: false };
}

export function getJob(id: string): JobSnapshot | null {
  const job = jobStore().jobs.get(id);
  return job ? { ...job } : null;
}

export function listJobs(role: string): JobSnapshot[] {
  return [...jobStore().jobs.values()].reverse().filter(job => job.role === role).map(job => ({ ...job }));
}

export function activeJob(role: string): JobSnapshot | null {
  const id = jobStore().activeByRole.get(role);
  const job = id && getJob(id);
  return job && (job.status === "queued" || job.status === "running") ? job : null;
}

// 维护直接返回结果，不进作业历史；使用同一角色占用表，避免与启动、构建等并行。
export async function withMaintenance<T>(role: string, operation: () => Promise<T>): Promise<T> {
  const store = jobStore();
  if (store.activeByRole.has(role) || store.idleInterrupts.has(role)) {
    throw new JobBusy("该工作台已有运行中的作业，请等待结束。");
  }
  store.activeByRole.set(role, "maintenance");
  try {
    return await operation();
  } finally {
    store.activeByRole.delete(role);
  }
}
