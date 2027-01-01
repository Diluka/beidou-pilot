import { nativeSampleStale, type BotReadiness } from "./bot-readiness.ts";
import { readBotLogs } from "./bot-state.ts";
import { parseWorkbenchListResponse } from "./contracts.ts";
import type { ActionRequest, WorkbenchRole, WorkbenchSummary } from "./contracts.ts";
import { runBinary, runText, workbenchProgram } from "./processes.ts";
import { callClient, type ClientAction } from "./client-service.ts";
import { activity as activityFact, location as locationFact } from "./tools/facts.ts";
import { gachaPools, parseMoveTargets, parseParty, parseQuestChoices, quickContext } from "./quick-actions.ts";

export type ProcessStep = {
  program: string;
  arguments: string[];
  display: string;
  timeoutMs: number;
} | {
  role: WorkbenchRole;
  request: ClientAction;
  timeoutMs: number;
};

export async function listWorkbenches(): Promise<WorkbenchSummary[]> {
  const result = await runText(workbenchProgram(), ["list", "--status-json"], 15_000);
  if (result.code !== 0) throw new Error(result.stderr || result.stdout || "无法列出工作台。");
  let payload: unknown;
  try {
    payload = JSON.parse(result.stdout);
  } catch {
    throw new Error("工作台列表没有返回有效 JSON。");
  }
  return parseWorkbenchListResponse(payload);
}

export async function workbenchStatus(role: WorkbenchRole) {
  const result = await callClient(role.id, { action: "status" }, 20_000);
  let payload: unknown;
  let code = 0;
  let stderr = "";
  let bot: BotReadiness;
  if (!result.ok && result.error.code === "client_service_unavailable") {
    // 停机、刚启动或使用旧镜像时没有服务。仅查宿主状态，不能从历史文件推断主控就绪。
    const host = await runText(workbenchProgram(), [role.id, "status"], 20_000);
    code = host.code;
    stderr = host.stderr;
    try { payload = JSON.parse(host.stdout); }
    catch { payload = { ok: false, error: { code: "invalid_json" } }; code = 1; }
    bot = { ready: false, reason: result.error.code };
  } else if (!result.ok) {
    payload = result;
    code = 1;
    bot = { ready: false, reason: result.error.code };
  } else {
    payload = { ok: true, command: "status", data: result.data };
    bot = result.bot ?? { ready: false, reason: "native_scripts_invalid" };
  }
  if (nativeSampleStale(payload, bot)) bot = { ready: false, reason: "stale_bridge_state" };
  const quick = quickContext(payload, bot.receiver);
  const targets = result.ok && bot.ready && quick ? parseMoveTargets(result.targets) : null;
  const current = targets && quick && targets.mapId === quick.mapId && targets.characterId === quick.characterId;
  return { code, stderr, payload, bot, quick, targets: current ? targets : null };
}

// 仅控制台需要补读当前活动。不要给 MCP 状态查询或作业预检增加现场读取。
export async function dashboardStatus(role: WorkbenchRole) {
  const status = await workbenchStatus(role);
  const { bot, quick } = status;
  const scene = bot.receiver?.scene;
  if (!bot.ready || !quick || !scene || quick.mapId !== scene.mapId) return { ...status, activity: null };

  const facts = await callClient(role.id, { action: "facts", sections: ["activity", "location"] }, 4000, quick.runId);
  if (!facts.ok) {
    const changed = ["target_changed", "bridge_identity_changed", "character_changed", "chat_character_changed",
      "character_unavailable", "stale_bridge_state"].includes(facts.error.code);
    return { ...status, activity: null, targets: changed ? null : status.targets };
  }
  const { data } = facts;
  if (data.character_id !== quick.characterId || data.map_id !== quick.mapId || data.scene_generation !== scene.generation) {
    // 两次查询间已换场，不能把旧目标和新活动拼在一起。
    return { ...status, activity: null, targets: null };
  }
  const activity = activityFact.safeParse(data.activity).data;
  const place = locationFact.safeParse(data.location).data;
  if (!activity || (activity.kind === "idle") !== (activity.phase === "idle")) return { ...status, activity: null };
  return { ...status, activity: {
    ...activity, checkedAt: Date.now(), mapId: scene.mapId,
    ...(place && place.map_id === scene.mapId && { mapName: place.map_name, channel: place.channel }),
  } };
}

export type BotActivity = NonNullable<Awaited<ReturnType<typeof dashboardStatus>>["activity"]>;

export async function workbenchLogs(role: WorkbenchRole, source: "container" | "bot", lines: number) {
  const result =
    source === "container"
      ? await runText(workbenchProgram(), [role.id, "logs", "--tail", String(lines)], 15_000)
      : { code: 0, stdout: await readBotLogs(role, lines), stderr: "" };
  if (result.code !== 0) throw new Error(result.stderr || result.stdout || "日志读取失败。");
  return result.stdout;
}

export async function workbenchPreview(role: WorkbenchRole) {
  const result = await runBinary(workbenchProgram(), [role.id, "preview"], 15_000);
  if (result.code !== 0) throw new Error(result.stderr || result.stdout.toString("utf8") || "画面读取失败。");
  if (!result.stdout.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) {
    throw new Error("工作台预览没有返回 PNG 画面。");
  }
  return result.stdout;
}

export async function listParty(role: WorkbenchRole) {
  const result = await callClient(role.id, { action: "party" }, 15_000);
  if (!result.ok) throw new Error(result.error.message);
  return parseParty(result.data);
}

export async function listQuests(role: WorkbenchRole) {
  const result = await callClient(role.id, { action: "quests" }, 35_000);
  if (!result.ok) throw new Error(result.error.message);
  return parseQuestChoices(result.data);
}

// 只有宿主巡检能请求按运行号重启，Web 和 MCP 的 ActionRequest 不开放这个参数。
type WorkflowRestart = { action: "rebuild"; reuseImage: true; ifRun: string; ref?: never; skipCi?: never };

export function actionSteps(role: WorkbenchRole, request: ActionRequest | WorkflowRestart, targetRequestId?: string, sessionId?: string): { label: string; steps: ProcessStep[] } {
  const workbench = workbenchProgram();
  if (request.action === "open" || request.action === "build" || request.action === "rebuild") {
    const args = [role.id, request.action];
    if (request.ref !== undefined) args.push("--ref", request.ref);
    if (request.skipCi) args.push("--skip-ci");
    const reuseImage = request.action !== "build" && request.reuseImage;
    if (reuseImage) args.push("--reuse-image");
    if ("ifRun" in request) args.push("--if-run", request.ifRun);
    const operation = request.action === "open" ? "启动" : request.action === "build" ? "构建" : "重启";
    const label = `${operation} ${role.id}${request.action === "open" || reuseImage ? "" : `@${request.ref}`}`;
    const timeoutMs = (request.action === "open" ? 30 : 60) * 60_000;
    return { label, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs }] };
  }
  if (request.action === "close") {
    const args = [role.id, "close"];
    return { label: `退出 ${role.id}`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 60_000 }] };
  }
  if (request.action === "cli") {
    const args = [role.id, ...request.arguments];
    return { label: `${role.id} CLI`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 15 * 60_000 }] };
  }
  if (request.action === "click") {
    const args = [role.id, "click", String(request.x), String(request.y), ...(request.double ? ["--double"] : [])];
    return { label: `${role.id} 画面点击`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 15_000 }] };
  }
  if (request.action === "bot") {
    if (!sessionId) throw new Error("未确认指令收件会话。");
    return { label: `${role.id} 机器人 ${request.kind}`, steps: [{ role, request: { ...request, sessionId }, timeoutMs: 10_000 }] };
  }
  if (request.action === "gacha") {
    return { label: `抽奖 ${gachaPools[request.pool - 1]} ${request.count} 次 · ${role.id}`,
      steps: [{ role, request, timeoutMs: 30 * 60_000 }] };
  }
  const labels = {
    hunt: "狩猎 当前地图", idle: "待命", supply: "补给", revive: "复活", "bot-start": "启动主控",
    "party-invite": "邀请", "party-leave": "退队", "party-disband": "解散队伍",
  };
  const mode = { objects: "指定目标", area_single: "区域锁定", area_continuous: "区域连续" };
  const label = request.action === "move"
    ? `前往 ${request.target}${request.avoidDamage ? "（尽量不受伤害）" : ""} · ${role.id}`
    : request.action === "combat" ? `战斗 ${mode[request.mode]} · ${role.id}` : `${labels[request.action]} · ${role.id}`;
  const timeoutMs = request.action === "supply" ? 65 * 60_000 : request.action === "move" || request.action === "combat"
    ? 11 * 60_000 : 35_000;
  const operation = request.action === "idle" && targetRequestId ? { ...request, ifRequestId: targetRequestId } : request;
  return { label, steps: [{ role, request: operation, timeoutMs }] };
}
