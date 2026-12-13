import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { open, realpath } from "node:fs/promises";
import path from "node:path";
import { parseRole } from "./contracts.ts";
import type { HuntAnalysis, HuntSample } from "./hunt-analysis.ts";
import { summarizeHunt } from "./hunt-statistics.ts";

const FILE_LIMIT = 2 * 1024 * 1024;
const HISTORY = 12;
const counts = ["job", "skill", "hp", "mp", "exp", "mesos", "ammo", "potions", "attacks", "reward_seq", "reward_exp"];
const ids = ["level", "weapon", "party_id", "party_generation", "platform"];

function natural(value: unknown, min = 0): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= min;
}

function coordinate(value: unknown) {
  return typeof value === "number" && Number.isFinite(value) && Math.abs(value) <= 2147483648;
}

function valid(value: unknown): value is HuntSample {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const s = value as Record<string, unknown>;
  if (s.schema !== 1 || typeof s.run !== "string" || !/^[a-fA-F0-9]{32}:[1-9]\d{0,12}$/.test(s.run) ||
      !natural(s.character_id, 1) || !natural(s.map_id) || !natural(s.scene_generation, 1) || !natural(s.seq, 1) ||
      !natural(s.ts_ms, 1) || s.ts_ms > 8640000000000000 || !natural(s.elapsed_ms)) return false;
  if (s.end_reason !== undefined) return typeof s.end_reason === "string" && /^[a-z0-9_:.-]{1,96}$/.test(s.end_reason);
  if (typeof s.phase !== "string" || !["fight", "travel", "wait", "paused", "unknown"].includes(s.phase) ||
      typeof s.mode !== "string" || !["solo", "party", "coordinated", "unknown"].includes(s.mode) ||
      (s.mode === "coordinated" && !s.scope) || ((s.mode === "party" || s.mode === "coordinated") && !s.party_id) ||
      (s.gap !== undefined && typeof s.gap !== "boolean") || (s.rope !== undefined && typeof s.rope !== "boolean") ||
      (s.x !== undefined && !coordinate(s.x)) || (s.y !== undefined && !coordinate(s.y)) ||
      counts.some(k => s[k] !== undefined && !natural(s[k])) || ids.some(k => s[k] !== undefined && !natural(s[k], 1))) return false;
  for (const key of [s.combat_task, s.scope]) {
    if (key !== undefined && (typeof key !== "string" || !/^[\w:.-]{1,96}$/.test(key))) return false;
  }
  if (s.platforms !== undefined && (!Array.isArray(s.platforms) || s.platforms.length > 256 ||
      !s.platforms.every(p => Array.isArray(p) && p.length === 5 && natural(p[0], 1) &&
        coordinate(p[1]) && coordinate(p[2]) && p[1] <= p[2] && coordinate(p[3]) && natural(p[4])))) return false;
  if (s.mobs !== undefined && (!Array.isArray(s.mobs) || s.mobs.length > 256 ||
      !s.mobs.every(m => Array.isArray(m) && m.length === 3 && natural(m[0]) && natural(m[1], 1) && natural(m[2], 1)) ||
      s.mobs.reduce((sum, m) => sum + m[2], 0) > 512)) return false;
  return true;
}

// Open only the two files owned by the collector. Never follow a link into another workbench.
async function readLog(file: string) {
  const handle = await open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (!handle) return "";
  try {
    const stat = await handle.stat();
    if (!stat.isFile() || stat.size > FILE_LIMIT) throw new Error("狩猎记录不是有效的采样文件。");
    const buffer = Buffer.alloc(stat.size);
    let offset = 0;
    while (offset < buffer.length) {
      const { bytesRead } = await handle.read(buffer, offset, buffer.length - offset, offset);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    return buffer.toString("utf8", 0, offset);
  } finally {
    await handle.close();
  }
}

export async function readHuntAnalysis(root: string, environment: string, name: string, nowMs = Date.now()): Promise<HuntAnalysis> {
  const role = parseRole(environment, name);
  const result: HuntAnalysis = { role: role.id, validForMs: 0, runs: [], skipped: 0, truncated: false };
  const folder = path.join(await realpath(root), "private/workbenches", role.id, "bot");
  const actual = await realpath(folder).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (!actual) return result;
  if (actual !== folder) throw new Error("角色目录不能指向其他工作台。");

  // Read newest first and keep only a bounded number of runs. Group by identity, not
  // by wall clock: os.time() is second-granularity and may move backwards.
  const rounds = new Map<string, HuntSample[]>();
  for (const file of ["hunt.jsonl", "hunt.1.jsonl"]) {
    const log = await readLog(path.join(folder, file));
    if (!log) continue;
    const lines = log.split("\n");
    if (lines.pop()) result.skipped++; // No newline: writer may still be appending.
    for (let i = lines.length - 1; i >= 0; i--) {
      const line = lines[i];
      if (line.length > 32768 || !line.startsWith("{")) { result.skipped++; continue; }
      let point: unknown;
      try {
        point = JSON.parse(line);
      } catch {
        result.skipped++;
        continue;
      }
      if (!valid(point)) { result.skipped++; continue; }
      const key = `${point.run}:${point.character_id}:${point.map_id}:${point.scene_generation}`;
      let round = rounds.get(key);
      if (!round) {
        if (rounds.size === HISTORY) { result.truncated = true; break; }
        round = [];
        rounds.set(key, round);
      }
      round.push(point);
    }
    if (result.truncated) break;
  }

  let latest = true;
  for (const [key, points] of rounds) {
    const report = summarizeHunt(points.reverse(), nowMs);
    report.id = createHash("sha256").update(`${role.id}:${key}`).digest("hex").slice(0, 24);
    if (!latest && report.status === "recent") report.status = "stale";
    latest = false;
    if (!report.samples) { result.truncated = true; continue; }
    if (report.status === "recent") result.validForMs = Math.max(0, report.lastMs + 5000 - nowMs);
    if (report.partial) result.truncated = true;
    result.runs.push(report);
  }
  return result;
}
