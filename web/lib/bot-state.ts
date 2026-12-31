import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { chmod, copyFile, lstat, mkdir, readFile, rename, unlink, writeFile } from "node:fs/promises";
import path from "node:path";
import type { WorkbenchRole } from "./contracts.ts";
import { parseMoveTargets, positiveInt32, validGeneration } from "./quick-actions.ts";
import type { BotReadiness } from "./bot-readiness.ts";
import { mainCheckout, repositoryRoot, runText, workbenchProgram } from "./processes.ts";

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

async function storageRoot() {
  return process.env.BEIDOU_REPOSITORY_ROOT ? repositoryRoot() : mainCheckout();
}

async function acquireLifecycleLock(directory: string): Promise<() => Promise<void>> {
  const lock = path.join(directory, "runtime", "default", "lifecycle.lock");
  await mkdir(path.dirname(lock), { recursive: true, mode: 0o700 });
  if (path.resolve(path.dirname(lock)) !== path.dirname(lock)) throw new Error("运行目录不能是符号链接。");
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

async function checkedRoleDirectory(role: WorkbenchRole, create = false): Promise<string> {
  let current = path.join(await storageRoot(), "private", "workbenches");
  for (const segment of [role.environment, role.name]) {
    current = path.join(current, segment);
    if (create) await mkdir(current, { recursive: true, mode: 0o700 });
    const info = await lstat(current);
    if (!info.isDirectory() || path.resolve(/* turbopackIgnore: true */ current) !== current) throw new Error("工作台路径必须是所属分区内的普通目录。");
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
  const release = save === undefined ? null : await acquireLifecycleLock(path.dirname(bot));
  try {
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
    try {
      await installBot(role);
      await rename(temporary, config);
    } finally {
      await unlink(temporary).catch(() => undefined);
    }
    const fresh = Object.fromEntries(lines.map(line => line.split("=", 2) as [string, string]).filter(pair => pair.length === 2));
    Object.keys(values).forEach(key => delete values[key]);
    Object.assign(values, fresh);
  }
  if (values.manage_buy_equipment === undefined) {
    const supply = path.join(bot, "supply_host.json");
    try {
      await checkedFile(supply);
      const policy = object(JSON.parse(await readFile(supply, "utf8")));
      if (policy?.equipment_enabled === false) values.manage_buy_equipment = "0";
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
  }
  return settingsResult(values);
  } finally {
    await release?.();
  }
}

export async function botReadiness(role: WorkbenchRole, data: unknown, now = Date.now()): Promise<BotReadiness> {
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
  try {
    scripts = scriptsFromStatus(status);
    // CLI 只在药栏交接时准许一个无包的短脚本；它不属于主控或执行器。
    const handoff = typeof status.command_session_id === "string" && scripts.some(script =>
      script.id === status.command_session_id && script.status === "completed");
    active = activeSessions(handoff ? scripts.filter(script =>
      script.status !== "running" || "module_root" in script || "modules" in script) : scripts);
  }
  catch (error) { return { ready: false, reason: error instanceof Error ? error.message : "native_scripts_invalid" } as const; }
  if (active.sessions.length && !active.manager) return { ready: false, reason: "unknown_script_running" } as const;
  const state = path.join(await checkedRoleDirectory(role), "bot", "state.json");
  const queue = path.join(path.dirname(state), "queue");
  try {
    for (const name of ["done", "rejected"]) { const info = await lstat(path.join(queue, name)); if (!info.isDirectory()) throw new Error(); }
  } catch { return { ready: false, reason: "mailbox_missing" } as const; }
  // script status 按绑定角色与原生会话确认收件人；本地心跳只证明主控可执行。
  const intake: Pick<BotReadiness, "canReceive" | "receiver"> = {};
  if ("command_session_id" in status) {
    const sessionId = status.command_session_id;
    const characterId = status.character_id;
    const actor = object(status.character);
    if (typeof sessionId !== "string" || !/^[a-f0-9]{32}$/.test(sessionId) || !positiveInt32(characterId) ||
        status.running !== true || (actor && actor.id !== characterId)) {
      return { ready: false, reason: "command_receiver_unavailable" };
    }
    const matching = scripts.filter(script => script.id === sessionId);
    if (matching.length !== 1 || matching[0].error != null || (active.manager ? active.manager !== sessionId :
        matching[0].status !== "completed" || matching[0].control_released !== true)) {
      return { ready: false, reason: "session_mismatch" };
    }
    intake.canReceive = true;
    intake.receiver = { sessionId, characterId };
    const mapId = "command_map_id" in status ? status.command_map_id : status.map_id;
    if (status.command_ready !== true || status.stage !== "IN_GAME" || typeof mapId !== "number" ||
        !Number.isInteger(mapId) || mapId < 0 || status.map_id !== mapId || !validGeneration(status.scene_generation)) {
      return { ...intake, ready: false, reason: "map_unavailable" };
    }
    intake.receiver.scene = { mapId, generation: status.scene_generation };
    if (!active.manager) return { ...intake, ready: false, reason: "command_handoff" };
  }
  let snapshot: JsonObject;
  try { snapshot = object(JSON.parse(await readFile(state, "utf8"))) ?? {}; }
  catch (error) {
    const code = (error as NodeJS.ErrnoException).code;
    return { ...intake, ready: false, reason: code === "ENOENT" ? "state_not_published" : "state_invalid" };
  }
  if (typeof snapshot.session_id !== "string" || (intake.receiver && snapshot.session_id !== intake.receiver.sessionId)) {
    return { ...intake, ready: false, reason: "session_mismatch" };
  }
  if (typeof snapshot.ts_ms !== "number" || !Number.isInteger(snapshot.ts_ms) || now - snapshot.ts_ms < 0 || now - snapshot.ts_ms > 5_000) {
    return { ...intake, ready: false, reason: "state_stale" };
  }
  if (snapshot.mode !== "agent") return { ready: false, reason: "state_invalid" } as const;
  const matches = scripts.filter(script => script.id === snapshot.session_id);
  if (matches.length !== 1) return { ready: false, reason: matches.length ? "native_script_ambiguous" : "session_mismatch" } as const;
  const script = matches[0];
  if (script.status !== "running") return { ready: false, reason: active.manager ? "session_mismatch" : (typeof script.reason === "string" ? script.reason : "script_not_running") } as const;
  if (snapshot.session_id !== active.manager) return { ready: false, reason: "session_mismatch" } as const;
  if (script.error !== undefined && script.error !== null) return { ready: false, reason: typeof script.error === "string" && script.error ? script.error : "script_error" } as const;
  return { ...intake, ready: true, reason: null, ...(typeof snapshot.management === "string" ? { management: snapshot.management } : {}) };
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
  const account = path.join(directory, "account.json");
  const accountInfo = await lstat(account);
  if (!accountInfo.isFile() || path.resolve(account) !== account || accountInfo.nlink !== 1) {
    throw new Error("请选择已有工作台，账号文件不能是链接。");
  }
  if (action === "repair") {
    const profile = object(JSON.parse(await readFile(account, "utf8")));
    if (!profile || typeof profile.username !== "string" || !profile.username.trim() ||
        (profile.password !== undefined && (typeof profile.password !== "string" || !profile.password.trim()))) {
      throw new Error("账号配置损坏，请人工核对账号、密码和角色绑定，不会自动重置。");
    }
    const changes: string[] = [];
    const replacements: Array<{ file: string; content: string }> = [];
    const settings = path.join(directory, "workbench.json");
    try { await checkedFile(settings); } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    if (await lstat(settings).then(() => true).catch(error => {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
      throw error;
    })) {
      const raw = object(JSON.parse(await readFile(settings, "utf8")));
      const valid = raw && Object.fromEntries(Object.entries(raw).filter(([key, value]) =>
        (key === "timeout" && typeof value === "number" && value >= 5 && value <= 180) ||
        ((key === "ref" || key === "bridge_artifact" || key === "cache_dir") && typeof value === "string" &&
          value.length > 0 && !value.includes("\0") && (key !== "cache_dir" || value.startsWith("/")))));
      if (JSON.stringify(valid) !== JSON.stringify(raw)) {
        replacements.push({ file: settings, content: `${JSON.stringify(valid ?? {}, null, 2)}\n` });
        changes.push(raw ? "清理工作台的过时或无效字段" : "恢复默认工作台配置");
      }
    }
    const bot = path.join(directory, "bot");
    let botExists = false;
    try { const info = await lstat(bot); botExists = true; if (!info.isDirectory() || path.resolve(bot) !== bot) throw new Error("机器人目录不能是符号链接。"); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
    if (botExists) {
      const config = path.join(bot, "config.conf");
      let configText = "";
      try { await checkedFile(config); configText = await readFile(config, "utf8"); }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
      const values = Object.fromEntries(configText.split(/\r?\n/).filter(Boolean).map(line => line.split("=", 2) as [string, string]).filter(pair => pair.length === 2));
      const additions = Object.entries({ ...legacy, coordination: "coordination" }).flatMap(([key, source]) => {
        if (values[`manage_${key}`] !== undefined || values[source] === undefined) return [];
        const raw = values[source].trim();
        const active = key === "coordination" ? raw === "auto" : key === "refuge" && /^\d+(?:\.\d+)?$/.test(raw) ? Number(raw) > 0 : raw === "0" || raw === "1" ? raw === "1" : null;
        return active === null ? [] : [`manage_${key}=${Number(active)}`];
      });
      if (additions.length) {
        replacements.push({ file: config, content: `${configText}${configText.endsWith("\n") || !configText ? "" : "\n"}${additions.join("\n")}\n` });
        changes.push(`迁移 ${additions.length} 项旧托管开关`);
      }
      for (const relative of ["queue/done", "queue/rejected"]) {
        try { const info = await lstat(path.join(bot, relative)); if (!info.isDirectory() || path.resolve(path.join(bot, relative)) !== path.join(bot, relative)) throw new Error("机器人目录不能是符号链接。"); }
        catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
      }
      const done = await lstat(path.join(bot, "queue/done")).then(info => info.isDirectory()).catch(() => false);
      const rejected = await lstat(path.join(bot, "queue/rejected")).then(info => info.isDirectory()).catch(() => false);
      const maps = path.join(bot, "maps");
      if (done && rejected && !await lstat(maps).then(info => info.isDirectory()).catch(() => false)) {
        await mkdir(maps, { mode: 0o700 });
        changes.push("补齐已启用机器人的地图目录");
      }
    }
    if ((accountInfo.mode & 0o7777) !== 0o600) { await chmod(account, 0o600); changes.push("修正账号文件权限为 0600"); }
    const scripts = path.join(directory, "scripts");
    if (!await lstat(scripts).then(info => info.isDirectory()).catch(() => false)) { await mkdir(scripts, { mode: 0o700 }); changes.push("补齐脚本目录"); }
    let backup: string | null = null;
    const obsolete = [path.join(directory, "server.json"), path.join(directory, "resources.json")];
    const moved = (await Promise.all(obsolete.map(async file => {
      try { await lstat(file); return file; }
      catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return null; throw error; }
    }))).filter((file): file is string => file !== null);
    if (replacements.length || moved.length) {
      const root = path.join(await storageRoot(), "private", "workbenches", ".backups", `${new Date().toISOString().replaceAll(/[-:.TZ]/g, "")}Z`);
      const destination = path.join(root, role.environment, role.name);
      await mkdir(destination, { recursive: true, mode: 0o700 });
      for (const replacement of replacements) {
        const target = path.join(destination, path.relative(directory, replacement.file));
        await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
        await copyFile(replacement.file, target);
        await chmod(target, 0o600);
        const temporary = `${replacement.file}.tmp-${randomBytes(6).toString("hex")}`;
        await writeFile(temporary, replacement.content, { encoding: "utf8", mode: 0o600, flag: "wx" });
        await rename(temporary, replacement.file);
      }
      for (const file of moved) { await rename(file, path.join(destination, path.basename(file))); changes.push(`移出角色目录中已弃用的 ${path.basename(file)}`); }
      backup = path.relative(path.join(await storageRoot(), "private", "workbenches"), destination);
    }
    return { backup, changes };
  }
  const root = path.join(await storageRoot(), "private", "workbenches", ".trash");
  await mkdir(root, { recursive: true, mode: 0o700 });
  const batch = path.join(root, `${new Date().toISOString().replaceAll(/[-:.TZ]/g, "")}Z`);
  const destination = path.join(batch, role.environment, role.name);
  await mkdir(path.dirname(destination), { recursive: true, mode: 0o700 });
  await rename(directory, destination);
  return { backup: path.relative(path.join(await storageRoot(), "private", "workbenches"), destination), changes: ["已归档整个工作台，可从归档目录手动恢复"] };
  } finally {
    await release();
  }
}
