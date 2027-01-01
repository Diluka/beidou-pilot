import { lstatSync, readFileSync, realpathSync } from "node:fs";
import path from "node:path";
import type { WorkbenchRole, WorkbenchSummary } from "./contracts.ts";
import { publication } from "./coop/bindings.ts";
import { JobBusy, listJobs, startJob } from "./jobs.ts";
import { actionSteps } from "./workbenches.ts";

// 客户端可能已无法更新现场快照。只查运行中容器的登记和本次运行的标记，不查旧目录。
export function workflowRestartRequest(root: string, role: WorkbenchSummary) {
  if (!role.running || !role.containerId) return;
  const runtime = path.join(root, "private/workbenches", role.id, "runtime/default");
  const host = publication(path.join(runtime, "host.json"))?.data;
  const runId = host?.run_id;
  if (host?.container_id !== role.containerId || typeof runId !== "string" || !/^\d{8}T\d{6}\.\d+Z$/.test(runId)) return;
  const file = path.join(runtime, runId, "state/workflow-restart.request");
  try {
    const stat = lstatSync(file, { throwIfNoEntry: false });
    if (stat?.isFile() && stat.size === runId.length + 1 && realpathSync(file) === file &&
        readFileSync(file, "utf8") === `${runId}\n`) return { role, runId };
  } catch (error) {
    // 工作台可能刚刚消费标记；其他读取失败不阻断同批的角色采集。
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") console.error(`[${role.id}] 无法核查工作流重启请求。`);
  }
}

// 在主进程复用作业互斥和历史；忙时不接单，下次盘点再看。最终运行号由工作台在锁内复核。
export async function restartWorkflow({ role, runId }: { role: WorkbenchRole; runId: string }) {
  const now = Date.now();
  if (listJobs(role.id).some(job => job.action === "rebuild" && job.runId && job.errorCode !== "lifecycle_busy" &&
      (job.runId === runId || now - Date.parse(job.createdAt) < 60_000))) return;
  const plan = actionSteps(role, { action: "rebuild", reuseImage: true, ifRun: runId });
  try {
    return await startJob(role.id, "rebuild", `工作流中断，${plan.label}`, plan.steps, { runId });
  } catch (error) {
    if (!(error instanceof JobBusy)) throw error;
  }
}
