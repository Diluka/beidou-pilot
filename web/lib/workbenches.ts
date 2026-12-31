import { nativeSampleStale, type BotReadiness } from "./bot-readiness.ts";
import { botReadiness as readBotReadiness, readBotLogs, readTargets } from "./bot-state.ts";
import { parseWorkbenchListResponse } from "./contracts.ts";
import type { ActionRequest, WorkbenchRole, WorkbenchSummary } from "./contracts.ts";
import { runBinary, runText, workbenchProgram } from "./processes.ts";
import { sendBotCommand, type BotMailboxKind } from "./bot-mailbox.ts";
import { parseParty, parseQuestChoices, quickContext, quickJobReceipt } from "./quick-actions.ts";

export interface ProcessStep {
  program: string;
  arguments: string[];
  display: string;
  timeoutMs: number;
  quickReceipt?: boolean;
  run?: () => Promise<{ code: number; stdout: string; stderr: string }>;
}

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

async function botReadinessFromPayload(role: WorkbenchRole, payload: unknown): Promise<BotReadiness> {
  try { return await readBotReadiness(role, payload); }
  catch (error) { return { ready: false, reason: error instanceof Error ? error.message : "机器人状态读取失败" }; }
}

async function moveTargets(role: WorkbenchRole) {
  try { return await readTargets(role); } catch { return null; }
}

export async function workbenchStatus(role: WorkbenchRole) {
  const result = await runText(workbenchProgram(), [role.id, "status"], 20_000);
  let payload: unknown = null;
  try {
    payload = JSON.parse(result.stdout);
  } catch {
    if (result.stdout.trim()) payload = { ok: false, error: { code: "invalid_json", message: result.stdout.trim() } };
  }
  let readinessPayload = payload;
  const statusData = payload && typeof payload === "object" && payload !== null && "data" in payload &&
    typeof payload.data === "object" && payload.data !== null ? payload.data as Record<string, unknown> : null;
  if (result.code === 0 && statusData && !Array.isArray(statusData.scripts) && !statusData.script) {
    const scriptsResult = await runText(workbenchProgram(), [role.id, "script", "status"], 20_000);
    let scriptPayload: unknown = null;
    try { scriptPayload = JSON.parse(scriptsResult.stdout); } catch { /* readiness below reports invalid script status */ }
    const scriptData = scriptPayload && typeof scriptPayload === "object" && scriptPayload !== null && "data" in scriptPayload &&
      typeof scriptPayload.data === "object" && scriptPayload.data !== null ? scriptPayload.data as Record<string, unknown> :
      scriptPayload && typeof scriptPayload === "object" && scriptPayload !== null ? scriptPayload as Record<string, unknown> : null;
    if (scriptsResult.code === 0 && scriptData &&
        (Array.isArray(scriptData.scripts) || (scriptData.script && typeof scriptData.script === "object"))) {
      // 过场时 status 不提供 instance_id；仅绑定角色已核对的同一轮 script status 可以补足它。
      const instanceId = statusData.stage !== "IN_GAME" && statusData.instance_id == null && scriptData.command_session_id
        ? scriptData.instance_id : statusData.instance_id;
      const sameInstance = scriptData.instance_id === instanceId && scriptData.run_id === statusData.run_id;
      readinessPayload = sameInstance
        ? { ...(payload as Record<string, unknown>), data: { ...statusData, instance_id: instanceId,
          scripts: scriptData.scripts, script: scriptData.script,
          ...("command_session_id" in scriptData && { command_session_id: scriptData.command_session_id,
            character_id: scriptData.character_id, command_ready: scriptData.ready, command_map_id: scriptData.map_id,
            scene_generation: scriptData.scene_generation }) } }
        : { ok: false, error: { code: "session_mismatch" } };
    }
  }
  const [bot, targets] = await Promise.all([
    result.code === 0 ? botReadinessFromPayload(role, readinessPayload) : Promise.resolve({ ready: false, reason: "workbench_status_failed" } as BotReadiness),
    moveTargets(role),
  ]);
  const readiness: BotReadiness = nativeSampleStale(payload, bot) ? { ready: false, reason: "stale_bridge_state" } : bot;
  const quick = quickContext(readiness.receiver ? readinessPayload : payload, readiness.receiver);
  // targets 只来自工作台缓存；不能在缺少本次入图身份或机器人心跳时把旧进度当成当前任务。
  const current = readiness.ready && quick && targets && targets.mapId === quick.mapId &&
    (targets.characterId === quick.characterId || (targets.characterId === undefined && !targets.huntSupported));
  return { code: result.code, stderr: result.stderr, payload, bot: readiness, quick, targets: current ? targets : null };
}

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
  const result = await runText(workbenchProgram(), [role.id, "quick", "party", "list"], 15_000);
  let output: unknown;
  try {
    output = JSON.parse(result.stdout);
  } catch {
    throw new Error("无法读取队伍，请确认已入图且客户端版本支持组队。");
  }
  if (result.code !== 0 || !output || typeof output !== "object" || !("ok" in output) || output.ok !== true || !("data" in output)) {
    throw new Error(quickJobReceipt(output)?.message ?? "队伍读取失败，请确认客户端版本支持组队。");
  }
  return parseParty(output.data);
}

export async function listQuests(role: WorkbenchRole) {
  const result = await runText(workbenchProgram(), [role.id, "quick", "quests"], 35_000);
  const output: unknown = JSON.parse(result.stdout);
  if (result.code !== 0) throw new Error(quickJobReceipt(output)?.message ?? "当前角色的任务列表读取失败。");
  if (typeof output !== "object" || output === null || !("data" in output) || !("ok" in output) || output.ok !== true) {
    throw new Error("任务列表返回格式无效。");
  }
  return parseQuestChoices(output.data);
}

export function actionSteps(role: WorkbenchRole, request: ActionRequest, targetRequestId?: string, bot?: BotReadiness): { label: string; steps: ProcessStep[] } {
  const workbench = workbenchProgram();
  if (request.action === "open" || request.action === "build" || request.action === "rebuild") {
    const args = [role.id, request.action];
    if (request.ref !== undefined) args.push("--ref", request.ref);
    if (request.skipCi) args.push("--skip-ci");
    const reuseImage = request.action !== "build" && request.reuseImage;
    if (reuseImage) args.push("--reuse-image");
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
  if (request.action === "bot") {
    return {
      label: `${role.id} 机器人 ${request.kind}`,
      steps: [{ program: "internal bot mailbox", arguments: [], display: `bot mailbox ${request.kind}`, timeoutMs: 10_000,
        run: async () => {
          try {
            if (!bot?.receiver) throw new Error("无法确认机器人收件会话，命令未发布。");
            const receipt = await sendBotCommand(role, request.kind as BotMailboxKind, request.target, request.ttl,
              bot.receiver, bot.ready === true);
            return { code: "receipt" in receipt && receipt.receipt === "rejected" ? 1 : 0, stdout: JSON.stringify(receipt), stderr: "" };
          } catch (error) {
            return { code: 1, stdout: "", stderr: error instanceof Error ? error.message : "机器人命令未完成。" };
          }
        } }],
    };
  }
  if (request.action === "move") {
    const args = [role.id, "quick", "move", request.kind, request.target];
    if (request.avoidDamage) args.push("--avoid-damage");
    if (request.skillId !== undefined) args.push("--skill-id", String(request.skillId));
    if (request.proximityRange !== undefined) args.push("--proximity-range", String(request.proximityRange));
    const label = `前往 ${request.target}${request.avoidDamage ? "（尽量不受伤害）" : ""} · ${role.id}`;
    return { label, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs: 11 * 60_000, quickReceipt: true }] };
  }
  if (request.action === "combat") {
    const args = [role.id, "quick", "combat", "--mode", request.mode,
      "--half-width", String(request.halfWidth), "--half-height", String(request.halfHeight)];
    if (request.objectIds !== undefined) args.push("--object-ids", request.objectIds);
    if (request.mobIds) args.push("--mob-ids", request.mobIds, "--target-map-id", String(request.mapId));
    if (request.skillId !== undefined) args.push("--skill-id", String(request.skillId));
    if (request.proximityRange !== undefined) args.push("--proximity-range", String(request.proximityRange));
    if (request.hpFloor !== undefined) args.push("--hp-floor", String(request.hpFloor));
    const modeLabel = request.mode === "objects" ? "指定目标" : request.mode === "area_single" ? "区域锁定" : "区域连续";
    return { label: `战斗 ${modeLabel} · ${role.id}`, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs: 11 * 60_000, quickReceipt: true }] };
  }
  if (request.action === "hunt") {
    const args = [role.id, "quick", "hunt"];
    if (request.mobIds) args.push("--mob-ids", request.mobIds);
    if (request.mapId !== undefined) args.push("--target-map-id", String(request.mapId));
    if (request.skillId !== undefined) args.push("--skill-id", String(request.skillId));
    if (request.areaSkillId !== undefined) args.push("--area-skill-id", String(request.areaSkillId));
    if (request.hpFloor !== undefined) args.push("--hp-floor", String(request.hpFloor));
    if (request.avoidDamage === false) args.push("--no-avoid-damage");
    return { label: `狩猎 当前地图 · ${role.id}`, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs: 35_000, quickReceipt: true }] };
  }
  if (request.action === "party-invite" || request.action === "party-leave" || request.action === "party-disband") {
    const [verb, label] = {
      "party-invite": ["invite", "邀请"], "party-leave": ["leave", "退队"], "party-disband": ["disband", "解散队伍"],
    }[request.action];
    const args = [role.id, "quick", "party", verb,
      "--scene-generation", String(request.sceneGeneration), "--party-generation", String(request.partyGeneration)];
    if (request.action === "party-invite") args.push("--target-id", String(request.targetId));
    return { label: `${label} · ${role.id}`, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs: 35_000, quickReceipt: true }] };
  }
  if (request.action === "idle") {
    const args = [role.id, "quick", "idle"];
    if (targetRequestId) args.push("--if-request-id", targetRequestId);
    return { label: `待命 · ${role.id}`, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs: 35_000, quickReceipt: true }] };
  }
  if (request.action === "supply" || request.action === "revive") {
    const args = [role.id, "quick", request.action];
    const label = request.action === "supply" ? "补给" : "复活";
    // 补给最多等待主控 60 分钟，另留 5 分钟收尾。
    const timeoutMs = request.action === "revive" ? 35_000 : 65 * 60_000;
    return { label: `${label} · ${role.id}`, steps: [{ program: workbench, arguments: args,
      display: args.join(" "), timeoutMs, quickReceipt: true }] };
  }
  const args = [role.id, "click", String(request.x), String(request.y), ...(request.double ? ["--double"] : [])];
  return { label: `${role.id} 画面点击`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 15_000 }] };
}
