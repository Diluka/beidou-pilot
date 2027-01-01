import { z } from "zod";
import { parseActionRequest, parseRole, type ActionRequest, type WorkbenchRole } from "./contracts.ts";
import { activeJob, cancellationCandidate, getJob, JobBusy, listJobs, publicJob, startJob, type JobSnapshot, type JobSource } from "./jobs.ts";
import { isBotControl } from "./quick-actions.ts";
import { callClient } from "./client-service.ts";
import { actionSteps, listParty, listQuests, workbenchStatus } from "./workbenches.ts";

// The console's terminal, desktop clicks and ticket draws are not MCP controls.
export const executableActions = ["open", "build", "rebuild", "close", "bot-start", "bot", "move", "combat", "hunt",
  "idle", "supply", "revive", "party-invite", "party-leave", "party-disband"] as const satisfies readonly ActionRequest["action"][];

export class OperationError extends Error {
  readonly code: string;
  readonly status: number;
  constructor(code: string, message: string, status = 400) {
    super(message);
    this.code = code;
    this.status = status;
  }
}

export function parseOperationRole(id: string): WorkbenchRole {
  const slash = id.indexOf("/");
  try { return parseRole(id.substring(0, slash), id.slice(slash + 1)); }
  catch { throw new OperationError("invalid_role", "工作台必须是 dev/NAME 或 live/NAME。"); }
}

const clientStatus = z.object({
  stage: z.string(), running: z.boolean(), channel: z.int().nullish(), source_revision: z.string().nullish(),
  run_id: z.string().nullish(), instance_id: z.string().nullish(), map_id: z.int32().nullish(),
  character: z.object({ id: z.int32(), name: z.string().nullish(), level: z.int().nullish(), job: z.int().nullish(),
    hp: z.int().nullish(), max_hp: z.int().nullish(), mp: z.int().nullish(), max_mp: z.int().nullish() }).nullish(),
});

// Only the normal (non-debug) snapshot's game fields cross the tool boundary.
const domain = z.unknown().optional();
const snapshot = z.object({
  stage: z.string(), running: z.boolean(), channel: z.int().nullish(), dead: z.boolean().nullish(),
  revive_requestable: z.boolean().nullish(), observed_at: z.string().optional(),
  character: domain, map: domain, position: domain, facing: domain, viewport: domain,
  monsters: domain, monsters_complete: domain, drops: domain, drops_complete: domain,
  players: domain, players_complete: domain, npcs: domain, inventory: domain, equipped: domain,
  quests: domain, quest_observation: domain, interaction: domain, dialog: domain,
});

export async function readOperation(role: WorkbenchRole, view: "status" | "snapshot" | "party" | "quests" = "status") {
  try {
    if (view === "party") return { party: await listParty(role) };
    if (view === "quests") return { quests: await listQuests(role) };
    if (view === "snapshot") {
      const result = await callClient(role.id, { action: "snapshot" }, 25_000);
      if (result.ok) return { snapshot: snapshot.parse(result.data) };
    } else {
      const { code, payload, bot, quick, targets } = await workbenchStatus(role);
      const response = z.object({ ok: z.literal(true), data: clientStatus }).safeParse(payload);
      if (code === 0 && response.success) {
        const reason = bot.reason && /^[a-z0-9_]+$/.test(bot.reason) ? bot.reason : null;
        return { status: { ...response.data.data, bot: { ready: bot.ready, reason,
          canReceive: bot.canReceive ?? bot.ready === true, receiver: bot.receiver, ...(bot.lpq && { lpq: bot.lpq }) }, quick, targets } };
      }
    }
  } catch {
    // Host diagnostics can contain paths, credentials or partial process output.
    throw new OperationError("observation_unavailable", "现场查询失败，请核对客户端及工作台状态。", 409);
  }
  throw new OperationError("observation_unavailable", "未取得有效的现场读数，请核对客户端状态。", 409);
}

export type OperationJob = Omit<JobSnapshot, "output"> & { canCancel: boolean };

function cancellationId(job: JobSnapshot, candidate?: string | null) {
  const id = job.requestId ?? job.huntRequestId;
  if (!job.runId || !id || !/^[0-9a-f]{32}$/.test(id)) return;
  if ((candidate === undefined ? cancellationCandidate(listJobs(job.role)) : candidate) === job.id) return id;
}

function describe(job: JobSnapshot, candidate?: string | null): OperationJob {
  return { ...publicJob(job), canCancel: cancellationId(job, candidate) !== undefined };
}

export function listOperations(role: WorkbenchRole) {
  const jobs = listJobs(role.id);
  const candidate = cancellationCandidate(jobs);
  return { jobs: jobs.map(job => describe(job, candidate)) };
}

function lookup(id: string) {
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)) {
    throw new OperationError("invalid_job", "作业 ID 无效。");
  }
  const job = getJob(id);
  if (!job) throw new OperationError("job_not_found", "作业不存在或已过期。", 404);
  return job;
}

export function getOperation(id: string, includeOutput = false) {
  const job = lookup(id);
  return { job: includeOutput ? { ...job, canCancel: cancellationId(job) !== undefined } : describe(job) };
}

async function dispatch(role: WorkbenchRole, request: ActionRequest, source: JobSource, runId?: string,
  target?: { jobId: string; requestId: string }, sessionId?: string) {
  const plan = actionSteps(role, request, target?.requestId, sessionId);
  try {
    const { job, interrupt } = await startJob(role.id, request.action, plan.label, plan.steps,
      { source, runId, targetJobId: target?.jobId, respondAsync: true });
    return { job: source === "web" ? { ...job, canCancel: cancellationId(job) !== undefined } : describe(job), interrupt };
  } catch (error) {
    if (error instanceof JobBusy) throw new OperationError("job_conflict", error.message, 409);
    throw error;
  }
}

export async function submitOperation(role: WorkbenchRole, body: unknown, source: JobSource) {
  let request: ActionRequest;
  try { request = parseActionRequest(body); }
  catch (error) { throw new OperationError("invalid_action", error instanceof Error ? error.message : "操作参数无效。"); }
  if (request.action === "gacha" && source !== "web") throw new OperationError("invalid_action", "仅可从 Web 控制台发起抽奖。");
  switch (request.action) {
    case "build": case "open": case "rebuild": case "close": case "cli": case "click": case "idle":
      return dispatch(role, request, source);
  }
  // A stop or rebuild can arrive while the host is observing the client. Do not
  // start the older action after that newer operation has already finished.
  const previous = listJobs(role.id)[0]?.id;
  const active = activeJob(role.id);
  if (active && (!isBotControl(request.action) || !isBotControl(active.action))) {
    throw new OperationError("job_conflict", "该工作台已有运行中的作业。", 409);
  }
  const { status } = await readOperation(role);
  if (previous !== listJobs(role.id)[0]?.id) {
    throw new OperationError("job_conflict", "核对现场时工作台已收到其他操作，请刷新后再试。", 409);
  }
  const needsMap = request.action === "move" ? request.kind !== "map" : request.action === "bot"
    ? request.kind === "kpq" || request.kind === "lpq" : request.action !== "supply";
  if (!status?.quick || status.bot.reason === "stale_bridge_state" || (needsMap && status.quick.mapUnavailable)) {
    throw new OperationError("not_in_game", "无法确认当前角色已入图，请刷新现场。", 409);
  }
  if (status.bot.reason === "client_service_unavailable") {
    throw new OperationError("client_service_unavailable", "请确认当前镜像已提供客户端服务。", 409);
  }
  if (status.bot.reason === "unknown_script_running" || status.bot.reason === "native_script_ambiguous" ||
      status.bot.reason === "native_scripts_invalid") {
    throw new OperationError("script_ambiguous", "无法确认当前脚本占用情况，请先核对 script status。", 409);
  }
  const party = request.action === "party-invite" || request.action === "party-leave" || request.action === "party-disband";
  if (request.action === "revive") {
    if (status.quick.hp !== 0) throw new OperationError("not_dead", "未确认角色死亡，未提交复活。", 409);
  } else if (request.action === "gacha" && (!status.bot.ready || !status.quick.hp)) {
    throw new OperationError("bot_not_ready", "请等待角色存活、入图且主控就绪后再抽奖。", 409);
  } else if (request.action !== "bot-start" && !party && (!status.bot.canReceive || (request.action === "bot" && !status.bot.receiver))) {
    throw new OperationError("bot_not_ready", "当前机器人未就绪，请先核对主控。", 409);
  }
  if (request.action === "bot" && request.ttl === 0 && !status.bot.ready) {
    throw new OperationError("invalid_action", "交接或过场期间请设置大于 0 秒的指令有效期。");
  }
  return dispatch(role, request, source, status.quick.runId, undefined, status.bot.receiver?.sessionId);
}

export async function cancelOperation(id: string, source: JobSource) {
  const job = lookup(id);
  const requestId = cancellationId(job);
  if (!requestId) throw new OperationError("not_cancellable", "该作业已结束、尚未发布或不支持按编号取消。", 409);
  const role = parseOperationRole(job.role);
  // 传送期间地图可能不可用，只复核运行。客户端在收件时按原请求号决定能否停止。
  const result = await callClient(role.id, { action: "run" }, 20_000);
  if (!result.ok || typeof result.data.run_id !== "string" || !result.data.run_id) {
    throw new OperationError("observation_unavailable", "无法确认当前运行，未提交停止。", 409);
  }
  if (result.data.run_id !== job.runId || cancellationId(lookup(id)) !== requestId) {
    throw new OperationError("target_changed", "原作业或运行实例已变化，未提交停止。", 409);
  }
  // Only the client can check the active request atomically with stopping it. Never
  // fall back to unconditional idle, even on old clients or changed chat targets.
  return dispatch(role, { action: "idle" }, source, job.runId, { jobId: id, requestId });
}
