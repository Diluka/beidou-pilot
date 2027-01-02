import { spawn } from "node:child_process";
import crypto from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import type { ActionRequest } from "./contracts.ts";
import { mainCheckout, repositoryRoot, signalProcessGroup } from "./processes.ts";
import type { ProcessStep } from "./workbenches.ts";
import { callClient } from "./client-service.ts";
import { cliBlockage, isBotControl, quickJobReceipt, type GachaResult, type GachaWorkflow, type SupplyStatus } from "./quick-actions.ts";
import { openHistory, publicJob } from "./job-history.ts";

export { publicJob };
export class JobBusy extends Error {}
export type JobSource = "web" | "agent" | "director";
export type JobStatus = "queued" | "running" | "deferred" | "accepted" | "succeeded" | "partial" | "failed" | "cancelled" | "unknown" | "superseded";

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
  resumedHunt?: { runId: string; requestId: string };
  botStatus?: true;
  supplyStatus?: SupplyStatus;
  gacha?: GachaResult;
  gachaStop?: { pool: number; requested: number; drawn?: number; lastConfirmedTickets?: number; unidentified?: number;
    workflow?: GachaWorkflow };
  errorCode?: string;
  blockedStep?: { name: string; attempts: number };
  moveAccepted?: boolean;
  createdAt: string;
  startedAt: string | null;
  finishedAt: string | null;
}

type JobStore = ReturnType<typeof openHistory> & {
  maintenance: Set<string>;
};

const globalJobs = globalThis as typeof globalThis & { __beidouWorkbenchJobs?: JobStore };
function jobStore(): JobStore {
  return globalJobs.__beidouWorkbenchJobs ??= { ...openHistory(), maintenance: new Set() };
}
const maximumJobOutput = 256 * 1024;

function running(job: JobSnapshot) {
  return job.status === "queued" || job.status === "running";
}

function failureStatus(reason?: string): JobStatus {
  if (reason === "cancelled" || reason === "superseded") return reason;
  return /(?:^|_)(timeout|unknown|not_confirmed|unconfirmed|interrupted)$/.test(reason ?? "") ? "unknown" : "failed";
}

function append(job: JobSnapshot, text: string): void {
  job.output += text;
  if (job.output.length > maximumJobOutput) {
    job.output = `[较早输出已截断]\n${job.output.slice(-maximumJobOutput)}`;
  }
}

async function runStep(job: JobSnapshot, step: ProcessStep): Promise<{ code: number; payload: unknown; timedOut: boolean }> {
  if ("request" in step) {
    const payload = await callClient(step.role.id, step.request, step.timeoutMs, job.runId, event => {
      if ("requestId" in event) job.requestId = event.requestId;
      else if ("moveAccepted" in event) job.moveAccepted = true;
      else {
        append(job, `${event.message}\n`);
        if (job.action === "gacha") job.resultMessage = event.message;
      }
    });
    append(job, `${JSON.stringify(payload)}\n`);
    return { code: payload.ok ? 0 : 2, payload, timedOut: false };
  }
  return new Promise((resolve, reject) => {
    append(job, `\n$ ${path.basename(step.program)} ${step.display}\n`);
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
    child.stdout.setEncoding("utf8").on("data", (text: string) => {
      append(job, text);
      if (stdout.length <= maximumJobOutput) stdout += text;
    });
    child.stderr.setEncoding("utf8").on("data", (text: string) => append(job, text));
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
      let payload: unknown = null;
      if (stdout.length <= maximumJobOutput) {
        try { payload = JSON.parse(stdout); }
        catch (error) { if (!(error instanceof SyntaxError)) return reject(error); }
      }
      resolve({ code: timedOut ? 124 : code ?? (signal ? 128 : 1), timedOut, payload });
    });
  });
}

async function runJob(job: JobSnapshot, steps: ProcessStep[], target?: JobSnapshot): Promise<void> {
  job.status = "running";
  job.startedAt = new Date().toISOString();
  try {
    for (const step of steps) {
      const { code, payload, timedOut } = await runStep(job, step);
      job.exitCode = code;
      if (timedOut || code === 124) {
        job.status = "unknown";
        job.errorCode = "timeout";
        job.resultMessage = "未确认游戏结果，请先核对角色状态，不要直接重发。";
        return;
      }
      if (job.action === "cli" || job.action === "click") {
        const stop = cliBlockage(payload);
        if (code === 0 && !stop) continue;
        job.status = stop?.status ?? failureStatus(stop?.errorCode);
        job.blockedStep = stop?.step;
        job.errorCode = stop?.errorCode;
        job.resultMessage = publicJob(job).resultMessage;
        return;
      }
      const expectedId = target ? target.requestId ?? target.huntRequestId : job.requestId;
      const receipt = quickJobReceipt(payload, job.action, expectedId);
      if (!receipt || ((receipt.confirmed || receipt.queuedRequestId) && code !== 0) ||
          (receipt.gacha && "request" in step && step.request.action === "gacha" &&
            (receipt.gacha.requested !== step.request.count || receipt.gacha.pool !== step.request.pool))) {
        job.resultMessage = "未收到可确认的操作结果，请检查完整输出和角色状态。";
        job.status = code === 0 || target || job.requestId ? "unknown" : "failed";
        job.errorCode = job.status === "unknown" ? "unconfirmed" : "command_failed";
        return;
      }
      job.resultMessage = receipt.message;
      if (receipt.queuedRequestId) {
        job.requestId = receipt.queuedRequestId;
        job.status = "deferred";
        return;
      }
      job.noActiveManager = receipt.noActiveManager;
      job.requestId ??= receipt.botRequestId;
      if (!receipt.confirmed) {
        const reason = receipt.errorCode;
        job.errorCode = reason;
        job.status = receipt.noActiveManager ? "failed" : failureStatus(reason);
        if (reason === "executor_missing") job.resultMessage = publicJob(job).resultMessage;
        if ("request" in step && step.request.action === "gacha") {
          const { count, pool } = step.request;
          const drawn = receipt.drawn !== undefined && receipt.drawn <= count ? receipt.drawn : undefined;
          job.gachaStop = { pool, requested: count, drawn, workflow: receipt.workflow,
            unidentified: receipt.unidentified && drawn && receipt.unidentified <= drawn ? receipt.unidentified : undefined,
            lastConfirmedTickets: receipt.lastConfirmedTickets };
          const summary = publicJob(job);
          job.gachaStop = summary.gachaStop;
          job.resultMessage = summary.resultMessage;
        }
        return;
      }
      job.huntRequestId = receipt.huntRequestId;
      // 只有巡检发起的 --if-run 重建绑定了前驱运行。手动重建即使返回相同字段也不授权。
      if (job.action === "rebuild" && job.runId && receipt.resumedHunt && receipt.resumedHunt.runId !== job.runId) {
        job.resumedHunt = receipt.resumedHunt;
      }
      job.supplyStatus = receipt.supplyStatus;
      job.gacha = receipt.gacha;
    }
    job.status = !steps.length ? "unknown" : job.huntRequestId || job.action === "bot" ? "accepted" :
      job.supplyStatus === "partial" || (job.gacha && job.gacha.status !== "completed") ? "partial" : "succeeded";
  } catch (error) {
    append(job, `\n${error instanceof Error ? error.message : "后台作业失败。"}\n`);
    job.exitCode = 1;
    job.status = "failed";
  } finally {
    job.finishedAt = new Date().toISOString();
    const cancelled = job.status === "succeeded" && target && (target.status === "accepted" || target.status === "deferred");
    if (cancelled) {
      target.status = "cancelled";
      target.resultMessage = "已确认停止原请求。";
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
  options: { source?: JobSource; targetJobId?: string; runId?: string; respondAsync?: boolean } = {}):
    Promise<{ job: JobSnapshot; interrupt: boolean }> {
  const store = jobStore();
  const pending = [...store.jobs.values()].filter(running);
  const active = pending.filter(job => job.role === role);
  const latest = active.at(-1);
  const target = options.targetJobId !== undefined ? store.jobs.get(options.targetJobId) : undefined;
  const candidate = target && cancellationCandidate(listJobs(role));
  if (options.targetJobId !== undefined && (action !== "idle" || !target || target.role !== role ||
      target.id !== candidate?.jobId || (options.runId && options.runId !== candidate.runId))) {
    throw new JobBusy("目标作业已变化，无法定向停止，请刷新后核对。");
  }
  // 等待旧指令回执不占用控制入口。互斥按所有未结束作业计算，不能随任一回执提前解除。
  const interrupt = action === "idle" && !!latest;
  if (action === "gacha" && active.some(job => job.action === "gacha")) {
    throw new JobBusy("该角色正在抽奖，请等待本轮结束，不要重复提交。");
  }
  if (store.maintenance.has(role) || (interrupt && latest.action === "idle") ||
      !active.every(job => (isBotControl(action) && isBotControl(job.action)) || (interrupt && job.action === "revive"))) {
    throw new JobBusy("该工作台已有运行中的 Web 作业。");
  }
  if ((!interrupt || active.some(job => job.action === "idle")) && pending.length + store.maintenance.size >= 32) {
    throw new JobBusy("Web 控制台已有过多运行中的作业，请等待现有作业结束。");
  }
  const job: JobSnapshot = {
    id: crypto.randomUUID(),
    role,
    source: options.source ?? "web",
    targetJobId: options.targetJobId ?? (interrupt ? latest.id : undefined),
    runId: candidate?.runId ?? options.runId,
    botStatus: steps.some(step => "request" in step && step.request.action === "bot" && step.request.kind === "status") || undefined,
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
  if (interrupt && !options.respondAsync) {
    await runJob(job, steps, target);
    return { job: { ...job }, interrupt: true };
  }
  queueMicrotask(() => void runJob(job, steps, target));
  return { job: { ...job }, interrupt: false };
}

// 交接时客户端服务在投递后就返回，后续查询只读同一请求的原子回执，不再提交命令。
function snapshot(job: JobSnapshot): JobSnapshot {
  if (job.status !== "deferred" || !job.requestId || !/^[a-f0-9]{32}$/.test(job.requestId) ||
      !/^(dev|live)\/[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(job.role)) return { ...job };
  const queue = path.join(mainCheckout(), "private", "workbenches", job.role, "bot", "queue");
  const waitsForResult = job.action === "move" || job.action === "combat";
  for (const folder of ["rejected", waitsForResult ? "move-results" : "done"]) {
    let receipt: string;
    try { receipt = readFileSync(path.join(queue, folder, job.requestId), "utf8").trimEnd(); }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") continue;
      throw error;
    }
    if (receipt === "ok" && folder !== "rejected") {
      job.status = waitsForResult || job.action === "idle" ? "succeeded" : "accepted";
      if (job.action === "hunt") job.huntRequestId = job.requestId;
    } else if (/^rejected=[a-z0-9_]+$/.test(receipt)) {
      const reason = receipt.slice(9);
      job.errorCode = reason;
      job.status = failureStatus(reason);
    } else return { ...job };
    job.resultMessage = publicJob(job).resultMessage;
    break;
  }
  return { ...job };
}

export function getJob(id: string): JobSnapshot | null {
  const job = jobStore().jobs.get(id);
  return job ? snapshot(job) : null;
}

export function listJobs(role: string): JobSnapshot[] {
  return [...jobStore().jobs.values()].reverse().filter(job => job.role === role).map(snapshot);
}

export function activeJob(role: string): JobSnapshot | null {
  const active = listJobs(role).filter(running);
  return active.find(job => job.action !== "idle") ?? active[0] ?? null;
}

// 新目标结束后，迟到的旧回执也不能重新获得停止权。只读查询、失败的停止不改变原目标。
export function cancellationCandidate(jobs: JobSnapshot[]) {
  let handoff: { from: string; runId: string; requestId: string } | undefined;
  for (const job of jobs) {
    if (job.action === "bot" && job.botStatus) continue;
    if (job.action === "idle" && job.status === "unknown") continue;
    if (job.status === "failed" && !job.moveAccepted) continue;
    // 从最近一次交接逆查，每一跳都必须是同一猎令的直接自动后继。
    if (job.action === "rebuild") {
      const next = job.resumedHunt;
      if (job.status !== "succeeded" || !job.runId || !next ||
          (handoff && (handoff.from !== next.runId || handoff.requestId !== next.requestId))) return null;
      handoff = { from: job.runId, runId: handoff?.runId ?? next.runId, requestId: next.requestId };
      continue;
    }
    if (job.action === "move" || job.action === "combat" || job.action === "hunt") {
      const requestId = job.requestId ?? job.huntRequestId;
      if (!job.runId || !requestId || !/^[0-9a-f]{32}$/.test(requestId)) return null;
      if (handoff && (job.action !== "hunt" || handoff.from !== job.runId || handoff.requestId !== requestId)) return null;
      if (job.status !== "deferred" && job.status !== (job.action === "hunt" ? "accepted" : "running")) return null;
      return { jobId: job.id, requestId, runId: handoff?.runId ?? job.runId };
    }
    if (running(job) || isBotControl(job.action) || job.action === "close") return null;
  }
  return null;
}

// 维护直接返回结果，不进作业历史，不能与任何作业并行。
export async function withMaintenance<T>(role: string, operation: () => Promise<T>): Promise<T> {
  const store = jobStore();
  if (store.maintenance.has(role) || activeJob(role)) {
    throw new JobBusy("该工作台已有运行中的作业，请等待结束。");
  }
  store.maintenance.add(role);
  try {
    return await operation();
  } finally {
    store.maintenance.delete(role);
  }
}
