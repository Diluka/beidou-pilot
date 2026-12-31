import fs from "node:fs";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { LEASE, validAdvisory, type Assignment, type Environment, type FleetState, type Identity, type Sample } from "./protocol.ts";

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function positive(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

function mapId(value: unknown): value is number {
  return value === 0 || positive(value);
}

function text(value: unknown): value is string {
  return typeof value === "string" && /^[^\s=\0]+$/u.test(value);
}

function identity(value: Record<string, unknown>): value is Record<string, unknown> & Identity {
  return text(value.session_id) && positive(value.character_id) && text(value.request_id) && text(value.goal_id) &&
    mapId(value.map_id) && positive(value.scene_generation) && positive(value.party_id) && positive(value.party_generation);
}

// Use the actual file's mtime: a game tick can replace its directory entry while we are reading it.
function read(file: string, maxBytes = Infinity) {
  let fd: number;
  try {
    fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  try {
    const stat = fs.fstatSync(fd);
    if (!stat.isFile()) throw new Error(`不是普通文件：${file}`);
    if (stat.size > maxBytes) throw new Error("文件超过读取上限");
    return { stamp: Math.floor(stat.mtimeMs), content: fs.readFileSync(fd, "utf8") };
  } finally {
    fs.closeSync(fd);
  }
}

function replace(file: string, content: string) {
  const temporary = `${file}.${randomUUID()}.tmp`;
  try {
    fs.writeFileSync(temporary, content, { flag: "wx", mode: 0o600 });
    fs.renameSync(temporary, file);
  } finally {
    fs.rmSync(temporary, { force: true });
  }
}

function regularDirectory(folder: string) {
  const stat = fs.lstatSync(folder, { throwIfNoEntry: false });
  return stat?.isDirectory() && fs.realpathSync(folder) === folder;
}

function assignment(value: unknown, bot: string): value is Assignment {
  return record(value) && validAdvisory(value) && identity(value) && value.bot_id === bot &&
    typeof value.epoch === "string" && /^[0-9a-f]{32}$/.test(value.epoch) &&
    typeof value.participants === "string" && /^\d+(,\d+){1,5}$/.test(value.participants) &&
    positive(value.generation) && positive(value.revision) && positive(value.issued_ms) && positive(value.lease_until_ms) &&
    value.lease_until_ms > value.issued_ms && value.lease_until_ms - value.issued_ms <= LEASE &&
    ((value.schema === 2 && (value.phase === "hold" || value.phase === "active" || value.phase === "release") &&
      Number.isSafeInteger(value.x_min) && Number.isSafeInteger(value.x_max) && typeof value.x_max_inclusive === "boolean" &&
      Number.isSafeInteger(value.assist_px) && !("platforms" in value) && !("terrain_version" in value)) ||
     (value.schema === 3 && value.phase === "active" && text(value.terrain_version) && text(value.platforms) &&
      !("x_min" in value) && !("x_max" in value) && !("x_max_inclusive" in value) && !("assist_px" in value)));
}

const numeric = new Set(["schema", "character_id", "map_id", "scene_generation", "party_id", "party_generation",
  "generation", "revision", "issued_ms", "lease_until_ms", "x_min", "x_max", "assist_px"]);
const strings = new Set(["session_id", "request_id", "goal_id", "epoch", "phase", "participants", "bot_id",
  "platforms", "terrain_version"]);

export class FleetStore {
  readonly directory: string;
  readonly workbenches: string;
  readonly environment: Environment;
  readonly owner: "web" | "cli";

  constructor(root: string, environment: Environment, owner: "web" | "cli" = "cli") {
    const base = path.join(fs.realpathSync(root), "private");
    this.environment = environment;
    this.owner = owner;
    this.directory = path.join(base, "botfleet", environment);
    this.workbenches = path.join(base, "workbenches", environment);
    for (const folder of [base, path.dirname(this.directory), this.directory, path.dirname(this.workbenches), this.workbenches]) {
      if (fs.lstatSync(folder, { throwIfNoEntry: false })?.isSymbolicLink()) throw new Error(`不允许链接：${folder}`);
    }
  }

  discover(filename: "state.json" | "coord.conf" | "coord-writer.json"): string[] {
    if (!regularDirectory(this.workbenches)) return [];
    const bots: string[] = [];
    for (const entry of fs.readdirSync(this.workbenches, { withFileTypes: true })) {
      if (!entry.isDirectory() || !/^[\p{L}\p{N}][\p{L}\p{N}_.-]*$/u.test(entry.name)) continue;
      const folder = path.join(this.workbenches, entry.name, "bot");
      if (!fs.lstatSync(folder, { throwIfNoEntry: false })?.isDirectory() ||
          fs.lstatSync(path.join(folder, "coord.conf"), { throwIfNoEntry: false })?.isSymbolicLink()) continue;
      const file = path.join(folder, filename);
      const published = fs.lstatSync(file, { throwIfNoEntry: false });
      // Wine can require remove + rename. Discover the writer through that gap, but never
      // read its temporary file or refresh a sample's timestamp until observe sees the rename.
      if (published?.isFile() || (!published && filename === "state.json" &&
          (fs.lstatSync(`${file}.tmp`, { throwIfNoEntry: false })?.isFile() ||
           fs.lstatSync(file, { throwIfNoEntry: false })?.isFile()))) {
        bots.push(`${this.environment}/${entry.name}`);
      }
    }
    return bots.sort();
  }

  private folder(bot: string) {
    const name = bot.slice(this.environment.length + 1);
    if (!bot.startsWith(`${this.environment}/`) || !/^[\p{L}\p{N}][\p{L}\p{N}_.-]*$/u.test(name)) {
      throw new Error("工作台分区或名称无效");
    }
    return path.join(this.workbenches, name, "bot");
  }

  // Detail only. Independent of the heartbeat: the actor may already have stopped.
  chatTraces(bot: string) {
    const files: { source: "lua" | "native"; content: string }[] = [];
    let incomplete = false;
    const folder = this.folder(bot);
    for (const source of ["lua", "native"] as const) {
      for (const suffix of [".1", ""]) {
        try {
          if (!regularDirectory(folder)) return { files, incomplete: true };
          const file = read(path.join(folder, `director-${source}.log${suffix}`), 129 * 1024);
          if (file) files.push({ source, content: file.content });
        } catch {
          // Losing one diagnostic segment must not interrupt the worker or hide the other source.
          incomplete = true;
        }
      }
    }
    return { files, incomplete };
  }

  // Keep chat separate from coordination and action files. Never use a name supplied by a request.
  chat(bot: string) {
    const folder = this.folder(bot);
    if (!regularDirectory(folder)) return;
    const state = path.join(folder, "state.json");
    if (!fs.lstatSync(state, { throwIfNoEntry: false })?.isFile()) return;
    const config = path.join(folder, "director.conf");
    function slotBase(slot: number) {
      if (!Number.isInteger(slot) || slot < 1 || slot > 8) throw new RangeError("聊天槽位无效");
      return path.join(folder, `director${slot}`);
    }
    return {
      state: read(state),
      configure(content?: string) {
        const stat = fs.lstatSync(config, { throwIfNoEntry: false });
        if (stat && !stat.isFile()) return false;
        if (content !== undefined) replace(config, content);
        else if (stat) fs.unlinkSync(config);
        return true;
      },
      take(slot: number) {
        const file = `${slotBase(slot)}.request`;
        if (!fs.lstatSync(file, { throwIfNoEntry: false })?.isFile()) return;
        const request = read(file);
        if (request) fs.unlinkSync(file);
        return request?.content;
      },
      deliver(slot: number, content: string) {
        const base = slotBase(slot);
        if (fs.lstatSync(`${base}.request`, { throwIfNoEntry: false }) ||
            fs.lstatSync(`${base}.reply`, { throwIfNoEntry: false })) return false;
        replace(`${base}.reply`, content);
        return true;
      },
    };
  }

  observe(bot: string, previous: Sample | undefined, now: number): Sample | undefined {
    let state: unknown, stamp: number;
    try {
      const sample = read(path.join(this.folder(bot), "state.json"));
      if (!sample || sample.stamp > now) return previous;
      stamp = sample.stamp;
      state = JSON.parse(sample.content);
    } catch (error) {
      // A torn/unreadable publication does not extend the preceding observation's lifetime.
      if (error instanceof SyntaxError || (error as NodeJS.ErrnoException).code) return previous;
      throw error;
    }
    if (!record(state)) return previous;
    const c = state.coordination;
    const session = typeof state.session_id === "string" ? state.session_id : "";
    if (state.mode !== "agent" || !record(c) || c.schema !== 2) {
      return { session, seq: 0, stamp, reason: "unsupported", applied: null };
    }
    const seq = c.sample_seq;
    if (!positive(seq) || (previous?.session === session && previous.seq >= seq)) return previous;
    const ack = c.applied;
    const applied = record(ack) && validAdvisory(ack) && (!("advisory" in ack) || c.advisory_version === 1) &&
      typeof ack.result === "string" && (ack.reason == null || typeof ack.reason === "string")
      ? { ...ack, result: ack.result, reason: ack.reason ?? null } : null;
    const sample: Sample = { session, seq, stamp, reason: null, applied };
    if (c.policy !== "auto") return { ...sample, reason: "disabled" };
    if (c.eligible !== true) {
      sample.reason = text(c.reason) ? c.reason : "not_hunting";
      if (sample.reason !== "not_running" && sample.reason !== "paused") return sample;
    }
    const roster = c.party_member_ids;
    if (c.party_status !== "joined" || !positive(c.party_id) || !positive(c.party_generation) || !positive(c.character_id) ||
        !Array.isArray(roster) || roster.length > 6 || !roster.every(positive) || new Set(roster).size !== roster.length ||
        !roster.includes(c.character_id)) return { ...sample, reason: sample.reason ?? "party_unknown" };
    if (sample.reason) {
      // The goal is published only after the scheduler has reported back. The manager
      // still identifies the original request while movement/combat feedback is missing.
      if (text(session) && text(c.request_id) && mapId(state.map_id) && positive(state.scene_generation) &&
          (c.goal_id == null || text(c.goal_id))) {
        sample.interrupted = { session_id: session, character_id: c.character_id, request_id: c.request_id,
          goal_id: c.goal_id ?? undefined, map_id: state.map_id, scene_generation: state.scene_generation,
          party_id: c.party_id, party_generation: c.party_generation };
        sample.roster = roster;
      }
      return sample;
    }
    const who = { session_id: session, character_id: c.character_id, request_id: c.request_id, goal_id: c.goal_id,
      map_id: state.map_id, scene_generation: state.scene_generation, party_id: c.party_id, party_generation: c.party_generation };
    const left = c.terrain_left, right = c.terrain_right;
    if (!identity(who) || !Number.isFinite(state.x) || !Number.isFinite(state.y) || typeof left !== "number" ||
        typeof right !== "number" || !Number.isSafeInteger(Math.floor(left)) || !Number.isSafeInteger(Math.ceil(right))) return previous;
    sample.identity = who;
    if (c.advisory_version === 1) sample.advisory_version = 1;
    if (c.platform_version === 1 && text(c.terrain_version)) {
      sample.platform_version = 1;
      sample.terrain_version = c.terrain_version;
    }
    sample.roster = roster;
    sample.bounds = [Math.floor(left), Math.ceil(right)];
    if (c.players_complete === true && Array.isArray(c.visible_ids) && c.visible_ids.every(Number.isSafeInteger)) {
      sample.peers = c.visible_ids;
    }
    return sample;
  }

  residual(bot: string, now: number): Assignment | "invalid" | undefined {
    const file = read(path.join(this.folder(bot), "coord.conf"));
    if (!file) return;
    const fields: Record<string, unknown> = {};
    for (const line of file.content.trimEnd().split(/\r?\n/)) {
      const [key, raw, extra] = line.split("=");
      if (extra !== undefined || !text(raw) || Object.hasOwn(fields, key)) return "invalid";
      if (numeric.has(key) && /^-?\d+$/.test(raw)) fields[key] = Number(raw);
      else if (strings.has(key)) fields[key] = raw;
      else if (key === "advisory" && raw === "1") fields[key] = true;
      else if (key === "x_max_inclusive" && /^[01]$/.test(raw)) fields[key] = raw === "1";
      else return "invalid";
    }
    if ((fields.schema !== 2 && fields.schema !== 3) || fields.bot_id !== bot) return;
    if (!assignment(fields, bot) || fields.lease_until_ms > now + LEASE) return "invalid";
    return fields.lease_until_ms > now ? fields : undefined;
  }

  write(bot: string, msg: Assignment) {
    const folder = this.folder(bot);
    if (!regularDirectory(folder)) throw new Error("工作台目录已变化");
    if (fs.existsSync(path.join(folder, "coord-writer.json"))) throw new Error("bot-link 仍持有写权");
    const data = Object.entries(msg).map(([k, v]) => `${k}=${typeof v === "boolean" ? Number(v) : v}\n`).join("");
    replace(path.join(folder, "coord.conf"), data);
  }

  // Fence a delayed delivery across a worker crash or CLI takeover. The environment
  // lock serializes publishers; bot-link holds this shorter lock through its rename.
  transfer(bot: string, grant?: string) {
    const folder = this.folder(bot);
    if (!regularDirectory(folder)) throw new Error("工作台目录已变化");
    const file = path.join(folder, "coord-writer.json");
    const fd = fs.openSync(folder, fs.constants.O_DIRECTORY | fs.constants.O_NOFOLLOW | fs.constants.O_RDONLY);
    try {
      const result = spawnSync("flock", ["-w", "1", "3"], { stdio: ["ignore", "ignore", "inherit", fd] });
      if (result.error) throw result.error;
      if (result.status !== 0) throw new Error("工作台写权交接超时");
      if (grant) replace(file, grant);
      else fs.unlinkSync(file);
    } finally {
      fs.closeSync(fd);
    }
  }

  event(record: Record<string, unknown>) {
    const file = path.join(this.directory, "events.jsonl");
    const stat = fs.lstatSync(file, { throwIfNoEntry: false });
    if (stat && !stat.isFile()) throw new Error("协调事件路径无效");
    if (stat && stat.size >= 1024 * 1024) fs.renameSync(file, `${file}.1`);
    fs.appendFileSync(file, `${JSON.stringify(record)}\n`, { mode: 0o600 });
  }

  loadFailures(): Record<string, [number, number]> {
    const file = read(path.join(this.directory, "attach-state.json"));
    if (!file) return {};
    const failures: unknown = JSON.parse(file.content);
    if (!record(failures) || Object.entries(failures).some(([k, v]) => !/^[a-f0-9]{64}$/.test(k) || !Array.isArray(v) ||
        v.length !== 2 || !positive(v[0]) || v[0] > 3 || !Number.isSafeInteger(v[1]))) throw new Error("认领失败记录无效");
    return failures as Record<string, [number, number]>;
  }

  saveFailures(failures: Record<string, [number, number]>) {
    replace(path.join(this.directory, "attach-state.json"), JSON.stringify(failures));
  }

  saveState(state: FleetState) {
    replace(path.join(this.directory, "service-state.json"), JSON.stringify({ ...state, owner: this.owner }));
  }

  loadState(): FleetState | undefined {
    const file = read(path.join(this.directory, "service-state.json"));
    if (!file) return;
    const state: unknown = JSON.parse(file.content);
    if (!record(state) || !record(state.groups) || (state.heartbeat_ms !== undefined && !positive(state.heartbeat_ms)) ||
        !text(state.epoch) || (state.bots !== undefined && !record(state.bots))) {
      throw new Error("协调状态无效");
    }
    for (const bot of Object.values(state.bots ?? {})) {
      if (!record(bot) || (bot.sample_seq !== undefined && (!positive(bot.sample_seq) || !mapId(bot.age_ms)))) {
        throw new Error("协调角色样本无效");
      }
    }
    for (const [key, group] of Object.entries(state.groups)) {
      if (!/^\d+:\d+$/.test(key) || !record(group) || !Array.isArray(group.candidates) || !record(group.ranges) ||
          !group.candidates.every((id) => typeof id === "string" && id.startsWith(`${this.environment}/`)) ||
          (group.waiting !== undefined && !record(group.waiting)) || typeof group.phase !== "string" ||
          !["standby", "attaching", "activating", "positioning", "steady", "detaching", "unknown"].includes(group.phase)) {
        throw new Error("协调分组无效");
      }
      if (group.generation !== undefined || ["steady", "positioning", "attaching", "activating"].includes(group.phase)) {
        const candidates = group.candidates;
        if (!positive(group.generation) || !positive(group.since_ms) || !Number.isSafeInteger(group.renewals)) {
          throw new Error("协调计划无效");
        }
        for (const table of [group.sent, group.confirmed]) {
          if (!record(table) || !Object.entries(table).every(([id, msg]) => assignment(msg, id) && msg.epoch === state.epoch &&
            msg.generation === group.generation && `${msg.party_id}:${msg.map_id}` === key && candidates.includes(id))) {
            throw new Error("协调分配无效");
          }
        }
      }
    }
    return state as FleetState;
  }
}
