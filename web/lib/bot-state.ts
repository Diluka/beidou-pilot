import { spawn } from "node:child_process";
import { chmod, lstat, mkdir, readFile, realpath, rename } from "node:fs/promises";
import path from "node:path";
import type { WorkbenchRole } from "./contracts.ts";
import { mainCheckout, runText, workbenchProgram } from "./processes.ts";
import { workbenchConfig } from "./workbench-config.ts";

type JsonObject = Record<string, unknown>;

async function acquireLifecycleLock(directory: string): Promise<() => Promise<void>> {
  const lock = path.join(directory, "runtime", "default", "lifecycle.lock");
  await mkdir(path.dirname(lock), { recursive: true, mode: 0o700 });
  if (await realpath(path.dirname(lock)) !== path.dirname(lock)) throw new Error("运行目录不能是符号链接。");
  const child = spawn("flock", ["-n", lock, "-c", "printf acquired; cat"], { stdio: ["pipe", "pipe", "ignore"] });
  const closed = new Promise<void>(resolve => child.once("close", () => resolve()));
  return new Promise((resolve, reject) => {
    let settled = false;
    child.once("error", error => { if (!settled) { settled = true; reject(error); } });
    child.stdout.once("data", () => {
      if (settled) return;
      settled = true;
      resolve(async () => { child.stdin.end(); await closed; });
    });
    child.once("close", () => {
      if (!settled) { settled = true; reject(new Error("该工作台正在启停或维护，请稍后重试。")); }
    });
  });
}

async function checkedRoleDirectory(role: WorkbenchRole): Promise<string> {
  let current = path.join(mainCheckout(), "private", "workbenches");
  for (const segment of [role.environment, role.name]) {
    current = path.join(current, segment);
    const info = await lstat(current);
    if (!info.isDirectory() || await realpath(/* turbopackIgnore: true */ current) !== current) throw new Error("工作台路径必须是所属分区内的普通目录。");
  }
  return current;
}

async function checkedFile(file: string): Promise<void> {
  const info = await lstat(file);
  if (!info.isFile() || path.resolve(file) !== file) throw new Error("机器人数据文件不能是符号链接。");
}

async function checkedBotDirectory(role: WorkbenchRole): Promise<string> {
  const directory = await checkedRoleDirectory(role);
  const bot = path.join(directory, "bot");
  const info = await lstat(bot);
  if (!info.isDirectory() || path.resolve(bot) !== bot) throw new Error("机器人目录不能是符号链接。");
  return bot;
}

function object(value: unknown): JsonObject | null {
  return typeof value === "object" && value !== null && !Array.isArray(value) ? value as JsonObject : null;
}

export async function prepareDirectories(directory: string) {
  const changes: string[] = [];
  for (const name of ["scripts", "bot", "bot/maps", "bot/queue", "bot/queue/done", "bot/queue/rejected", "bot/queue/move-results"]) {
    const target = path.join(/* turbopackIgnore: true */ directory, name);
    if (await mkdir(target, { recursive: true, mode: 0o700 })) changes.push(`补齐目录 ${name}`);
    if (!(await lstat(target)).isDirectory()) throw new Error("工作台子目录不能是符号链接。");
  }
  return changes;
}

export async function managementSettings(role: WorkbenchRole, save?: unknown) {
  const directory = await checkedRoleDirectory(role);
  if (save === undefined) return workbenchConfig("show", directory);
  const release = await acquireLifecycleLock(directory);
  try {
    return await workbenchConfig("save", directory, save);
  } finally {
    await release();
  }
}

export async function readBotLogs(role: WorkbenchRole, lines: number): Promise<string> {
  if (!Number.isInteger(lines) || lines < 0) throw new Error("日志行数必须是不小于 0 的整数。");
  if (lines === 0) return "";
  const file = path.join(await checkedBotDirectory(role), "events.jsonl");
  await checkedFile(file);
  const text = await readFile(file, "utf8");
  return text.split("\n").slice(text.endsWith("\n") ? -(lines + 1) : -lines).join("\n");
}

export async function maintainWorkbench(role: WorkbenchRole, action: "archive" | "repair") {
  const directory = await checkedRoleDirectory(role);
  const release = await acquireLifecycleLock(directory);
  try {
    const list = await runText(workbenchProgram(), ["list", role.environment, "--status-json"], 15_000);
    if (list.code !== 0) throw new Error("无法确认工作台已停止，请核对容器状态后重试。");
    let payload: unknown;
    try { payload = JSON.parse(list.stdout); } catch { throw new Error("无法确认工作台已停止，请核对容器状态后重试。"); }
    const rows = object(payload)?.data && object(object(payload)?.data)?.workbenches;
    const row = Array.isArray(rows) ? rows.find(item => object(item)?.id === role.id) : undefined;
    const status = object(row);
    if (!status || status.environment !== role.environment || status.name !== role.name ||
        status.status === "running" || status.running === true) throw new Error("客户端仍在运行，请先退出客户端。");
    if (status.status !== "stopped" || status.running !== false || (status.error !== undefined && status.error !== null)) {
      throw new Error("无法确认工作台已停止，请核对容器状态后重试。");
    }
    const containerId = status.container_id ?? null;
    const dockerState = status.docker_state ?? null;
    if (containerId !== null || dockerState !== null) {
      if (typeof containerId !== "string" || !containerId || dockerState !== "exited") {
        throw new Error("无法确认工作台已停止，请核对容器状态后重试。");
      }
      if (action === "archive") throw new Error("工作台仍有关联容器，请先用 workbench 的 close 命令清理后再删除。");
    }
    const config = path.join(directory, "config.yml");
    const info = await lstat(config);
    if (!info.isFile() || info.nlink !== 1) throw new Error("工作台配置必须是普通文件，不能是链接。");
    if (action === "repair") {
      const changes: string[] = [];
      if ((info.mode & 0o7777) !== 0o600) {
        await chmod(config, 0o600);
        changes.push("修正 config.yml 权限为 0600");
      }
      await workbenchConfig("show", directory);
      changes.push(...await prepareDirectories(directory));
      return { backup: null, changes };
    }
    const root = path.join(mainCheckout(), "private", "workbenches", ".trash");
    await mkdir(root, { recursive: true, mode: 0o700 });
    const batch = path.join(root, `${new Date().toISOString().replaceAll(/[-:.TZ]/g, "")}Z`);
    const destination = path.join(batch, role.environment, role.name);
    await mkdir(path.dirname(destination), { recursive: true, mode: 0o700 });
    await rename(directory, destination);
    return { backup: path.relative(path.join(mainCheckout(), "private", "workbenches"), destination), changes: ["已归档整个工作台，可从归档目录手动恢复"] };
  } finally {
    await release();
  }
}
