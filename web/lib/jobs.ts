import { spawn } from "node:child_process";
import crypto from "node:crypto";
import path from "node:path";
import type { ActionRequest } from "./contracts.ts";
import { repositoryRoot, signalProcessGroup } from "./processes.ts";
import type { ProcessStep } from "./workbenches.ts";
import { quickJobReceipt, type SupplyStatus } from "./quick-actions.ts";

export type JobStatus = "queued" | "running" | "accepted" | "succeeded" | "partial" | "failed" | "cancelled";

export interface JobSnapshot {
  id: string;
  role: string;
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

interface JobStore {
  jobs: Map<string, JobSnapshot>;
  activeByRole: Map<string, string>;
  idleInterrupts: Set<string>;
}

const globalJobs = globalThis as typeof globalThis & { __beidouWorkbenchJobs?: JobStore };
const store = (globalJobs.__beidouWorkbenchJobs ??= {
  jobs: new Map(), activeByRole: new Map(), idleInterrupts: new Set(),
});
const maximumJobOutput = 256 * 1024;
const INTERRUPTIBLE_ACTIONS = new Set<ActionRequest["action"]>([
  "move", "combat", "hunt", "supply", "revive", "quest", "idle",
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

function runStep(job: JobSnapshot, step: ProcessStep): Promise<number> {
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

    let receiptText = "";
    child.stdout.setEncoding("utf8").on("data", (text: string) => {
      append(job, text);
      if (step.quickReceipt) receiptText = (receiptText + text).slice(-maximumJobOutput);
    });
    child.stderr.setEncoding("utf8").on("data", (text: string) => {
      append(job, text);
      if (job.action === "move" && job.output.includes("移动请求已受理，正在等待到达确认。\n")) {
        job.moveAccepted = true;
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
      if (timedOut) {
        append(job, `\n命令等待超过 ${step.timeoutMs}ms，已请求停止。\n`);
        if (step.quickReceipt) job.resultMessage = "未确认游戏结果，请先核对角色状态，不要直接重发。";
        resolve(124);
        return;
      }
      if (step.quickReceipt) {
        let receipt = null;
        try {
          receipt = quickJobReceipt(JSON.parse(receiptText), job.action);
        } catch (error) {
          if (!(error instanceof SyntaxError)) throw error;
        }
        job.errorCode = receipt?.errorCode;
        if (receipt?.noActiveManager && (!receipt.confirmed || code === 0)) job.noActiveManager = true;
        if (code === 0 && receipt?.huntRequestId) job.huntRequestId = receipt.huntRequestId;
        if (code === 0 && receipt?.supplyStatus) job.supplyStatus = receipt.supplyStatus;
        job.resultMessage = receipt && (code === 0 || !receipt.confirmed)
          ? receipt.message : "未收到可确认的操作结果，请检查完整输出和角色状态。";
        if (code === 0 && !receipt?.confirmed) {
          resolve(1);
          return;
        }
      }
      resolve(code ?? (signal ? 128 : 1));
    });
  });
}

async function runJob(job: JobSnapshot, steps: ProcessStep[]): Promise<void> {
  job.status = "running";
  job.startedAt = new Date().toISOString();
  try {
    for (const step of steps) {
      const code = await runStep(job, step);
      job.exitCode = code;
      if (code !== 0) {
        const cancellable = job.action === "combat" || job.action === "move" || job.action === "hunt";
        job.status = cancellable && job.errorCode === "cancelled" ? "cancelled" : "failed";
        return;
      }
    }
    job.status = job.huntRequestId ? "accepted" : job.supplyStatus === "partial" ? "partial" : "succeeded";
  } catch (error) {
    append(job, `\n${error instanceof Error ? error.message : "后台作业失败。"}\n`);
    job.exitCode = 1;
    job.status = "failed";
  } finally {
    job.finishedAt = new Date().toISOString();
  }
}

export async function startJob(role: string, action: ActionRequest["action"], label: string, steps: ProcessStep[]):
    Promise<{ job: JobSnapshot; interrupt: boolean }> {
  const active = store.activeByRole.get(role);
  const activeJob = active !== undefined ? store.jobs.get(active) : undefined;
  // 停止随时可用：只要当前是快捷游戏作业就允许打断，不再要求移动已被受理。
  const interrupt = action === "idle" && activeJob !== undefined && INTERRUPTIBLE_ACTIONS.has(activeJob.action);
  if (store.idleInterrupts.has(role) || (active && !interrupt)) {
    throw new Error("该工作台已有运行中的 Web 作业。");
  }
  if (!interrupt && store.activeByRole.size + store.idleInterrupts.size >= 32) {
    throw new Error("Web 控制台已有过多运行中的作业，请等待现有作业结束。");
  }
  const job: JobSnapshot = {
    id: crypto.randomUUID(),
    role,
    label,
    action,
    status: "queued",
    output: "",
    exitCode: null,
    createdAt: new Date().toISOString(),
    startedAt: null,
    finishedAt: null,
  };
  if (interrupt) {
    // Keep the move job visible. Only the Bot's confirmed idle receipt ends this request.
    store.idleInterrupts.add(role);
    try {
      await runJob(job, steps);
      return { job, interrupt: true };
    } finally {
      store.idleInterrupts.delete(role);
    }
  }
  store.jobs.set(job.id, job);
  store.activeByRole.set(role, job.id);
  while (store.jobs.size > 100) {
    const completed = [...store.jobs].find(
      ([id, candidate]) => id !== job.id && candidate.status !== "queued" && candidate.status !== "running",
    )?.[0];
    if (!completed) break;
    store.jobs.delete(completed);
  }
  queueMicrotask(() => void runJob(job, steps).finally(() => store.activeByRole.delete(role)));
  return { job: { ...job }, interrupt: false };
}

export function getJob(id: string): JobSnapshot | null {
  const job = store.jobs.get(id);
  return job ? { ...job } : null;
}

// 维护直接返回结果，不进作业历史；使用同一角色占用表，避免与启动、构建等并行。
export async function withMaintenance<T>(role: string, operation: () => Promise<T>): Promise<T> {
  if (store.activeByRole.has(role) || store.idleInterrupts.has(role)) {
    throw new Error("该工作台已有运行中的作业，请等待结束。");
  }
  store.activeByRole.set(role, "maintenance");
  try {
    return await operation();
  } finally {
    store.activeByRole.delete(role);
  }
}
