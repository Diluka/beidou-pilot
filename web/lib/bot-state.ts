import { randomBytes } from "node:crypto";
import { lstat, mkdir, readFile, rename, writeFile } from "node:fs/promises";
import path from "node:path";
import type { WorkbenchRole } from "./contracts.ts";
import { parseMoveTargets } from "./quick-actions.ts";
import { repositoryRoot } from "./processes.ts";

const modules = [
  "hunt", "potions", "buffs", "refuge", "restock", "sell_items", "sell_equipment", "buy_equipment", "equip",
  "ap", "sp", "advance", "revive", "return_trip", "pet", "pet_buy", "cash", "rewards", "travel", "paid_travel",
  "scroll", "party", "coordination", "chat", "quest", "metrics", "map_heat", "buff_items", "manuals", "expand",
] as const;
const targets = new Set([112, 122, 132, 212, 222, 232, 312, 322, 412, 422, 512, 522]);
const legacy: Record<string, string> = {
  ap: "resident_ap_enabled", sp: "resident_sp_enabled", rewards: "resident_rewards_enabled",
  equip: "resident_equipment_enabled", sell_equipment: "resident_equipment_enabled",
  potions: "resident_condition_enabled", buffs: "resident_condition_enabled", revive: "resident_condition_enabled",
  buff_items: "resident_condition_enabled", metrics: "metrics_enabled", map_heat: "map_heat_enabled", refuge: "idle_refuge_delay",
};
const imageBot = "/opt/beidou-pilot/bot";
const executors = new Set(["lib.agent.scheduler", "lib.movement.executor", "lib.combat.executor", "lib.kpq.run"]);
const terminal = new Set(["completed", "cancelled", "failed", "rejected"]);

type JsonObject = Record<string, unknown>;

async function checkedRoleDirectory(role: WorkbenchRole, create = false): Promise<string> {
  let current = path.join(repositoryRoot(), "private", "workbenches");
  for (const segment of [role.environment, role.name]) {
    current = path.join(current, segment);
    if (create) await mkdir(current, { recursive: true, mode: 0o700 });
    const info = await lstat(current);
    if (!info.isDirectory() || path.resolve(current) !== current) throw new Error("工作台路径必须是所属分区内的普通目录。");
  }
  return current;
}

async function checkedFile(file: string): Promise<void> {
  const info = await lstat(file);
  if (!info.isFile() || path.resolve(file) !== file) throw new Error("机器人数据文件不能是符号链接。");
}

async function checkedBotDirectory(role: WorkbenchRole, create = false): Promise<string> {
  const directory = await checkedRoleDirectory(role);
  const bot = path.join(directory, "bot");
  if (create) await mkdir(bot, { recursive: true, mode: 0o700 });
  const info = await lstat(bot);
  if (!info.isDirectory() || path.resolve(bot) !== bot) throw new Error("机器人目录不能是符号链接。");
  return bot;
}

function object(value: unknown): JsonObject | null {
  return typeof value === "object" && value !== null && !Array.isArray(value) ? value as JsonObject : null;
}

function scriptsFromStatus(data: JsonObject): JsonObject[] {
  const raw = data.scripts ?? (object(data.script) ? [data.script] : undefined);
  if (!Array.isArray(raw) || raw.some(item => !object(item))) throw new Error("native_scripts_invalid");
  return raw as JsonObject[];
}

function activeSessions(scripts: JsonObject[]): { manager: string | null; sessions: string[] } {
  let manager: string | null = null;
  const workers: string[] = [];
  for (const script of scripts) {
    if (terminal.has(String(script.status)) && script.control_released === true) continue;
    const root = typeof script.module_root === "string" ? script.module_root.replaceAll("\\", "/").replace(/^Z:/, "").replace(/\/+$/, "") : "";
    const listed = Array.isArray(script.modules) ? script.modules : null;
    if (script.status !== "running" || !listed) throw new Error("unknown_script_running");
    const names = new Set(listed.flatMap(item => {
      const value = object(item)?.name;
      return typeof value === "string" ? [value] : [];
    }));
    const id = script.id;
    if (root !== imageBot || typeof id !== "string" || !id) throw new Error("unknown_script_running");
    if (names.has("lib.agent.manager")) {
      if (manager) throw new Error("native_script_ambiguous");
      manager = id;
    } else if ([...executors].some(name => names.has(name))) workers.push(id);
    else throw new Error("unknown_script_running");
  }
  const sessions = manager ? [manager, ...workers] : workers;
  if (new Set(sessions).size !== sessions.length) throw new Error("native_script_ambiguous");
  return { manager, sessions };
}

function scope(snapshot: unknown): [string, number, number] | null {
  const value = object(snapshot);
  if (!value || typeof value.session_id !== "string" || !value.session_id ||
      typeof value.map_id !== "number" || typeof value.scene_generation !== "number") return null;
  return [value.session_id, value.map_id, value.scene_generation];
}

export async function installBot(role: WorkbenchRole): Promise<void> {
  const bot = await checkedBotDirectory(role, true);
  for (const name of ["maps", "queue/done", "queue/rejected"]) {
    const target = path.join(bot, name);
    await mkdir(target, { recursive: true, mode: 0o700 });
    const info = await lstat(target);
    if (!info.isDirectory() || path.resolve(target) !== target) throw new Error("机器人邮箱目录不能是符号链接。");
  }
}

function settingsResult(values: Record<string, string>) {
  const generation = values.management_generation ?? "";
  const target = [...targets].find(job => String(job) === values.target_job) ?? null;
  const enabled = modules.filter(key => {
    const raw = values[`manage_${key}`];
    if (raw !== undefined) return raw === "1";
    if (key === "coordination") return (values.coordination ?? "auto") === "auto";
    return (values[legacy[key] ?? ""] ?? "1").trim() !== "0";
  });
  let revision = `${enabled.join(",")}:${target ?? 0}`;
  if (/^[0-9a-f]{16}$/.test(generation)) revision += `:${generation}`;
  return { enabled, targetJob: target, revision };
}

export async function managementSettings(role: WorkbenchRole, save?: unknown) {
  const bot = await checkedBotDirectory(role, true);
  const config = path.join(bot, "config.conf");
  let text = "";
  try { await checkedFile(config); text = await readFile(config, "utf8"); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  let lines = text.split(/\r?\n/).filter(Boolean);
  const values = Object.fromEntries(lines.map(line => line.split("=", 2) as [string, string]).filter(pair => pair.length === 2));
  if (save !== undefined) {
    const input = object(save);
    const selected = input?.enabled;
    const targetJob = input?.targetJob;
    if (!input || Object.keys(input).some(key => key !== "enabled" && key !== "targetJob") ||
        !Array.isArray(selected) || selected.some(key => !modules.includes(key as typeof modules[number])) ||
        (targetJob !== null && (typeof targetJob !== "number" || !targets.has(targetJob))) ||
        (!targetJob && (selected.includes("sp") || selected.includes("advance")))) {
      throw new Error("托管设置无效，请选择合法模块和四转目标。");
    }
    const generation = randomBytes(8).toString("hex");
    const updates: Record<string, string> = Object.fromEntries(modules.map(key => [`manage_${key}`, String(Number(selected.includes(key)))]));
    updates.management_generation = generation;
    const replaced = new Set([...Object.keys(updates), "target_job"]);
    lines = lines.filter(line => !replaced.has(line.split("=", 1)[0]));
    if (targetJob) lines.push(`target_job=${targetJob}`);
    lines.push(...Object.entries(updates).map(([key, value]) => `${key}=${value}`));
    const temporary = path.join(bot, `.config-${randomBytes(8).toString("hex")}.tmp`);
    await writeFile(temporary, `${lines.join("\n")}\n`, { encoding: "utf8", mode: 0o600, flag: "wx" });
    await rename(temporary, config);
    Object.assign(values, Object.fromEntries(lines.map(line => line.split("=", 2) as [string, string]).filter(pair => pair.length === 2)));
  }
  return settingsResult(values);
}

export async function botReadiness(role: WorkbenchRole, data: unknown, now = Date.now()) {
  const payload = object(data);
  if (!payload) return { ready: false, reason: "workbench_status_invalid" } as const;
  if (payload.ok === false) {
    const error = object(payload.error);
    return { ready: false, reason: error?.code === "stale_bridge_state" ? "stale_bridge_state" : "workbench_status_failed" } as const;
  }
  const status = object(payload.data) ?? payload;
  if (typeof status.instance_id !== "string" || !status.instance_id || typeof status.run_id !== "string" || !status.run_id) {
    return { ready: false, reason: "native_identity_missing" } as const;
  }
  let scripts: JsonObject[], active: { manager: string | null; sessions: string[] };
  try { scripts = scriptsFromStatus(status); active = activeSessions(scripts); }
  catch (error) { return { ready: false, reason: error instanceof Error ? error.message : "native_scripts_invalid" } as const; }
  if (active.sessions.length && !active.manager) return { ready: false, reason: "unknown_script_running" } as const;
  const state = path.join(await checkedRoleDirectory(role), "bot", "state.json");
  const queue = path.join(path.dirname(state), "queue");
  try {
    for (const name of ["done", "rejected"]) { const info = await lstat(path.join(queue, name)); if (!info.isDirectory()) throw new Error(); }
  } catch { return { ready: false, reason: "mailbox_missing" } as const; }
  let snapshot: JsonObject;
  try { snapshot = object(JSON.parse(await readFile(state, "utf8"))) ?? {}; }
  catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    return { ready: false, reason: code === "ENOENT" ? "state_not_published" : "state_invalid" } as const;
  }
  if (typeof snapshot.session_id !== "string") return { ready: false, reason: "session_mismatch" } as const;
  if (typeof snapshot.ts_ms !== "number" || !Number.isInteger(snapshot.ts_ms) || now - snapshot.ts_ms < 0 || now - snapshot.ts_ms > 5_000) {
    return { ready: false, reason: "state_stale" } as const;
  }
  if (snapshot.mode !== "agent") return { ready: false, reason: "state_invalid" } as const;
  const matches = scripts.filter(script => script.id === snapshot.session_id);
  if (matches.length !== 1) return { ready: false, reason: matches.length ? "native_script_ambiguous" : "session_mismatch" } as const;
  const script = matches[0];
  if (script.status !== "running") return { ready: false, reason: active.manager ? "session_mismatch" : (typeof script.reason === "string" ? script.reason : "script_not_running") } as const;
  if (snapshot.session_id !== active.manager) return { ready: false, reason: "session_mismatch" } as const;
  if (script.error !== undefined && script.error !== null) return { ready: false, reason: typeof script.error === "string" && script.error ? script.error : "script_error" } as const;
  return { ready: true, reason: null, ...(typeof snapshot.management === "string" ? { management: snapshot.management } : {}) } as const;
}

export async function readTargets(role: WorkbenchRole) {
  const bot = await checkedBotDirectory(role);
  const file = path.join(bot, "targets.json");
  await checkedFile(file);
  const raw = await readFile(file, "utf8");
  const parsed = JSON.parse(raw) as unknown;
  const current = scope(parsed);
  if (current && object(parsed)?.hunt_supported === true && object(parsed)?.hunt && scope(JSON.parse(await readFile(path.join(bot, "state.json"), "utf8")))?.some((value, index) => value !== current[index])) {
    throw new Error("狩猎目标与当前主控会话或场景不符，请等待更新。");
  }
  return parseMoveTargets(parsed);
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
  if (action === "repair") {
    await installBot(role);
    const scripts = path.join(directory, "scripts");
    await mkdir(scripts, { recursive: true, mode: 0o700 });
    return { backup: null, changes: ["补齐机器人邮箱和脚本目录"] };
  }
  const root = path.join(repositoryRoot(), "private", ".trash");
  await mkdir(root, { recursive: true, mode: 0o700 });
  const batch = path.join(root, `${new Date().toISOString().replaceAll(/[-:.TZ]/g, "")}Z`);
  const destination = path.join(batch, role.environment, role.name);
  await mkdir(path.dirname(destination), { recursive: true, mode: 0o700 });
  await rename(directory, destination);
  return { backup: path.relative(path.join(repositoryRoot(), "private"), destination), changes: ["已归档整个工作台，可从归档目录手动恢复"] };
}
