import { parseRole } from "./contracts.ts";
import type { ActionRequest, WorkbenchRole } from "./contracts.ts";
import { botctlProgram, runBinary, runText, workbenchProgram } from "./processes.ts";

export interface ProcessStep {
  program: string;
  arguments: string[];
  display: string;
  timeoutMs: number;
}

export async function listWorkbenches(): Promise<WorkbenchRole[]> {
  const result = await runText(workbenchProgram(), ["list"], 15_000);
  if (result.code !== 0) throw new Error(result.stderr || result.stdout || "无法列出工作台。");
  return result.stdout
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .map((line) => {
      const [environment, name, ...extra] = line.split("/");
      if (extra.length) throw new Error("工作台列表返回了无效角色标识。");
      return parseRole(environment, name);
    });
}

export async function workbenchStatus(role: WorkbenchRole) {
  const result = await runText(workbenchProgram(), [role.id, "status"], 20_000);
  let payload: unknown = null;
  try {
    payload = JSON.parse(result.stdout);
  } catch {
    if (result.stdout.trim()) payload = { ok: false, error: { code: "invalid_json", message: result.stdout.trim() } };
  }
  return { code: result.code, stderr: result.stderr, payload };
}

export async function workbenchLogs(role: WorkbenchRole, source: "container" | "bot", lines: number) {
  const result =
    source === "container"
      ? await runText(workbenchProgram(), [role.id, "logs", "--tail", String(lines)], 15_000)
      : await runText(botctlProgram(), ["logs", role.id, "--lines", String(lines)], 15_000);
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

export function actionSteps(role: WorkbenchRole, request: ActionRequest): { label: string; steps: ProcessStep[] } {
  const workbench = workbenchProgram();
  if (request.action === "open") {
    const args = [role.id, "open", ...(request.ref ? ["--ref", request.ref] : [])];
    return { label: `启动 ${role.id}`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 30 * 60_000 }] };
  }
  if (request.action === "close") {
    const args = [role.id, "close"];
    return { label: `退出 ${role.id}`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 60_000 }] };
  }
  if (request.action === "build") {
    const args = [role.id, "build", "--ref", request.ref];
    return { label: `构建 ${role.id}@${request.ref}`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 60 * 60_000 }] };
  }
  if (request.action === "rebuild") {
    const args = [role.id, "rebuild", "--ref", request.ref];
    return { label: `重建 ${role.id}@${request.ref}`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 60 * 60_000 }] };
  }
  if (request.action === "cli") {
    const args = [role.id, ...request.arguments];
    return { label: `${role.id} CLI`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 15 * 60_000 }] };
  }
  if (request.action === "bot") {
    const args = ["send", role.id, "--kind", request.kind, "--ttl", String(request.ttl)];
    if (request.target) args.push("--target", request.target);
    return {
      label: `${role.id} 机器人 ${request.kind}`,
      steps: [{ program: botctlProgram(), arguments: args, display: `botctl ${args.join(" ")}`, timeoutMs: 10_000 }],
    };
  }
  const args = [role.id, "click", String(request.x), String(request.y), ...(request.double ? ["--double"] : [])];
  return { label: `${role.id} 画面点击`, steps: [{ program: workbench, arguments: args, display: args.join(" "), timeoutMs: 15_000 }] };
}
