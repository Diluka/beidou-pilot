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

function validHeat(value: unknown, elapsed: number) {
  if (!value || typeof value !== "object" || Object.keys(value).length !== 6) return false;
  const { from_ms: from, to_ms: to, other_players, party_relation, exp_sharing, cells } = value as Record<string, unknown>;
  if (!natural(from) || !natural(to) || to < from || to > elapsed || to - from > 300_000 ||
      typeof other_players !== "string" || !["none", "seen", "incomplete"].includes(other_players) ||
      typeof party_relation !== "string" || !["teammate", "non_teammate", "mixed", "unknown"].includes(party_relation) ||
      exp_sharing !== "unknown" || !Array.isArray(cells) || cells.length > 32) return false;
  const distinct = new Set<string>();
  for (const row of cells) {
    if (!Array.isArray(row) || row.length !== 14 || !row.every(Number.isSafeInteger)) return false;
    const [platform, left, right, expMs, exp, hpMs, loss, mobMs, countMs, lastExp, lastHp, lastMob, recentMs, recentCount] = row;
    const key = `${platform}:${left}:${right}`;
    if (distinct.has(key) || platform < 1 || platform > 256 || !coordinate(left) || !coordinate(right) || left >= right ||
        row.slice(3).some(n => n < 0) || recentMs > Math.min(60_000, mobMs) || recentCount > countMs ||
        recentCount > recentMs * 512 || countMs > mobMs * 512) return false;
    distinct.add(key);
    for (const [ms, amount, last] of [[expMs, exp, lastExp], [hpMs, loss, lastHp], [mobMs, countMs, lastMob]]) {
      if (ms > to - from || (ms ? last < from || last > to : amount !== 0 || last !== 0)) return false;
    }
  }
  return true;
}

const assistCounts = ["hp_before", "hp_after", "missing_hp", "before_seq", "after_seq", "before_ms", "after_ms",
  "mp_cost", "target_scene", "target_party_generation"];
const assistKeys = new Set([...assistCounts, "elapsed_ms", "cast", "skill", "target", "kind", "status", "dispatched", "target_session",
  "hunting_before", "hunting_after", "rejected"]);
const candidateKeys = ["to", "to_left", "new_covered", "new_remaining", "new_support", "new_out_ms", "new_back_ms", "gain_ms"];
const verdictKeys = new Set([...candidateKeys, "elapsed_ms", "version", "reason", "mode", "platform", "left", "covered", "remaining",
  "support", "out_ms", "back_ms"]);

function validEvidence(s: Record<string, unknown>, elapsed: number) {
  if ([s.max_hp, s.max_mp, s.assist_dropped, s.order_version].some(n => n !== undefined && !natural(n))) return false;
  if (s.buff_stats !== undefined && (!Array.isArray(s.buff_stats) || s.buff_stats.length > 64 ||
      !s.buff_stats.every(k => typeof k === "string" && /^[A-Za-z0-9_]{1,48}$/.test(k)) ||
      new Set(s.buff_stats).size !== s.buff_stats.length)) return false;
  if (s.assists !== undefined && (!Array.isArray(s.assists) || s.assists.length > 16 || !s.assists.every(a =>
    a && typeof a === "object" && Object.keys(a).every(k => assistKeys.has(k)) && natural(a.cast, 1) &&
    natural(a.skill, 1) && natural(a.target, 1) && natural(a.elapsed_ms) && a.elapsed_ms <= elapsed &&
    ["submitted", "observed", "unchanged", "unknown"].includes(a.status) &&
    ["restore_hp", "attribute", "cleanse"].includes(a.kind) &&
    [a.dispatched, a.hunting_before, a.hunting_after].every(v => v === undefined || typeof v === "boolean") &&
    (a.rejected === undefined || typeof a.rejected === "string" && /^[\w:.-]{1,96}$/.test(a.rejected)) &&
    (a.target_session === undefined || typeof a.target_session === "string" && /^[\w:.-]{1,96}$/.test(a.target_session)) &&
    assistCounts.every(k => a[k] === undefined || natural(a[k]))))) return false;
  if (s.verdict === undefined) return true;
  const v = s.verdict as Record<string, unknown>;
  return v && typeof v === "object" && Object.keys(v).every(k => verdictKeys.has(k)) &&
    (v.mode === "select" || v.mode === "travel" || v.mode === "fight") &&
    natural(v.elapsed_ms) && v.elapsed_ms <= elapsed && natural(v.version, 1) && natural(v.platform, 1) && coordinate(v.left) &&
    typeof v.reason === "string" && ["keep_work", "support_here", "keep_cost", "confirm_backlog", "redistribute"].includes(v.reason) &&
    [v.covered, v.remaining, v.support, v.out_ms, v.back_ms].every(n => natural(n)) &&
    (v.to === undefined ? v.reason !== "redistribute" && candidateKeys.every(k => v[k] === undefined) :
      natural(v.to, 1) && coordinate(v.to_left) && Number.isSafeInteger(v.gain_ms) &&
      [v.new_covered, v.new_remaining, v.new_support, v.new_out_ms, v.new_back_ms].every(n => natural(n)));
}

function validCombat(value: unknown) {
  if (!value || typeof value !== "object" || Object.keys(value).length !== 4) return false;
  const { at_ms, after_seq, last_seq, events } = value as Record<string, unknown>;
  if (!natural(at_ms, 1) || at_ms > 8640000000000000 || !natural(after_seq) || !natural(last_seq) ||
      !Array.isArray(events) || events.length > 32 || last_seq - after_seq !== events.length) return false;
  return events.every((row, index) => {
    if (!Array.isArray(row) || row.length !== 8 || !row.every(Number.isSafeInteger)) return false;
    const [seq, time, skill, damage, hits, misses, targets, unknown] = row;
    if (seq !== after_seq + index + 1 || time < 1 || time > at_ms || (index && time < events[index - 1][1]) ||
        skill < -1 || hits < 0 || misses < 0 || unknown < 0 || targets < -1 || targets > 15 ||
        damage < hits || damage > hits * 2147483647) return false;
    const segments = hits + misses + unknown;
    return targets <= 0 ? segments === 0 : segments >= targets && segments <= targets * 15;
  });
}

export function isHuntSample(value: unknown): value is HuntSample {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const s = value as Record<string, unknown>;
  if (s.schema !== 1 || typeof s.run !== "string" || !/^[a-fA-F0-9]{32}:[1-9]\d{0,12}$/.test(s.run) ||
      !natural(s.character_id, 1) || !natural(s.map_id) || !natural(s.scene_generation, 1) || !natural(s.seq, 1) ||
      !natural(s.ts_ms, 1) || s.ts_ms > 8640000000000000 || !natural(s.elapsed_ms) ||
      (s.wall_precision_ms !== undefined && s.wall_precision_ms !== 1000)) return false;
  if (s.party_members !== undefined && ((s.mode !== "party" && s.mode !== "coordinated") ||
      !Array.isArray(s.party_members) || s.party_members.length > 6 || !s.party_members.includes(s.character_id) ||
      !s.party_members.every((id, i, list) => natural(id, 1) && (!i || id > list[i - 1])))) return false;
  if (s.combat !== undefined && !validCombat(s.combat)) return false;
  if (s.channel !== undefined && (!natural(s.channel, 1) || s.channel > 20)) return false;
  if ([s.map_name, s.skill_name].some(n => n !== undefined && (typeof n !== "string" || n.length > 160))) return false;
  if (s.end_reason !== undefined) return typeof s.end_reason === "string" && /^[a-z0-9_:.-]{1,96}$/.test(s.end_reason);
  if (!validEvidence(s, s.elapsed_ms)) return false;
  if (s.hp_margin !== undefined && (!natural(s.hp_margin) || !natural(s.hp) || s.hp_margin > s.hp)) return false;
  if (s.heat !== undefined && (!s.terrain_version || !validHeat(s.heat, s.elapsed_ms))) return false;
  if (typeof s.phase !== "string" || !["fight", "travel", "wait", "paused", "unknown"].includes(s.phase) ||
      typeof s.mode !== "string" || !["solo", "party", "coordinated", "unknown"].includes(s.mode) ||
      (s.mode === "coordinated" && !s.scope) || ((s.mode === "party" || s.mode === "coordinated") && !s.party_id) ||
      (s.gap !== undefined && typeof s.gap !== "boolean") || (s.rope !== undefined && typeof s.rope !== "boolean") ||
      (s.x !== undefined && !coordinate(s.x)) || (s.y !== undefined && !coordinate(s.y)) ||
      counts.some(k => s[k] !== undefined && !natural(s[k])) || ids.some(k => s[k] !== undefined && !natural(s[k], 1))) return false;
  for (const key of [s.combat_task, s.scope]) {
    if (key !== undefined && (typeof key !== "string" || !/^[\w:.-]{1,96}$/.test(key))) return false;
  }
  for (const tag of [s.terrain_version, s.equipment, s.skill_profile, s.roster]) {
    if (tag !== undefined && (typeof tag !== "string" || !/^[\w:.-]{1,32}$/.test(tag))) return false;
  }
  if ((s.policy !== undefined && (typeof s.policy !== "string" || !["free", "fixed", "experience"].includes(s.policy))) ||
      (s.participant_count !== undefined && (s.mode !== "coordinated" || !natural(s.participant_count, 2) || s.participant_count > 6)) ||
      (s.positioning !== undefined && typeof s.positioning !== "boolean") ||
      (s.zone !== undefined && (typeof s.zone !== "string" || !/^[0-9:.,-]{1,1024}$/.test(s.zone))) ||
      (s.edges !== undefined && (!Array.isArray(s.edges) || s.edges.length > 512 ||
        !s.edges.every(e => Array.isArray(e) && e.length === 2 && e.every(id => natural(id, 1) && id <= 256))))) return false;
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

export function huntRound(point: HuntSample): string {
  return `${point.run}:${point.character_id}:${point.map_id}:${point.scene_generation}`;
}

export async function readHuntAnalysis(root: string, environment: string, name: string, nowMs = Date.now(),
  telemetry?: { samples: readonly HuntSample[]; live: ReadonlySet<string> }): Promise<HuntAnalysis> {
  return (await readHuntHistory(root, environment, name, nowMs, telemetry)).analysis;
}

// Keep raw identities local. Only the analysis DTO may be returned to the browser.
export async function readHuntHistory(root: string, environment: string, name: string, nowMs = Date.now(),
  telemetry?: { samples: readonly HuntSample[]; live: ReadonlySet<string> }) {
  const role = parseRole(environment, name);
  const result: HuntAnalysis = { role: role.id, validForMs: 0, runs: [], skipped: 0, truncated: false };
  const folder = path.join(await realpath(root), "private/workbenches", role.id, "bot");
  const actual = await realpath(folder).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (actual && actual !== folder) throw new Error("角色目录不能指向其他工作台。");

  // Read newest first and keep only a bounded number of runs. Group by identity, not
  // by wall clock: os.time() is second-granularity and may move backwards.
  const rounds = new Map<string, HuntSample[]>();
  for (const file of actual ? ["hunt.jsonl", "hunt.1.jsonl"] : []) {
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
      if (!isHuntSample(point)) { result.skipped++; continue; }
      const key = huntRound(point);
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

  // File order is authoritative across rounds, even after a clock adjustment.
  // Recovered points fill holes inside a round, never append a second copy of it.
  const received = new Map<string, Set<number>>();
  if (telemetry) {
    result.source = "redis";
    for (const point of telemetry.samples) {
      const key = huntRound(point);
      let round = rounds.get(key);
      if (!round) {
        if (rounds.size === HISTORY) { result.truncated = true; continue; }
        round = [];
        rounds.set(key, round);
      }
      const ids = received.get(key) ?? new Set<number>();
      ids.add(point.seq);
      received.set(key, ids);
      round.push(point);
    }
    for (const [key, points] of rounds) {
      const ids = received.get(key);
      if (!ids) continue;
      if (points.some(p => !ids.has(p.seq))) result.gap = true;
    }
  }
  let latest = true;
  let samples: HuntSample[] = [];
  const byId = new Map<string, HuntSample[]>();
  for (const [key, rows] of rounds) {
    // Stable sort preserves local observations ahead of telemetry replays.
    const points: HuntSample[] = [];
    for (const point of rows.sort((a, b) => a.seq - b.seq)) {
      if (point.seq === points.at(-1)?.seq) continue;
      points.push(point);
      if (point.end_reason) break;
    }
    const report = summarizeHunt(points, nowMs);
    report.id = createHash("sha256").update(`${role.id}:${key}`).digest("hex").slice(0, 24);
    if (telemetry && latest) {
      const last = points.at(-1)!;
      if (!received.get(key)?.has(last.seq)) result.source = "file";
      else if (report.status === "recent" && !telemetry.live.has(`${key}:${last.seq}`)) report.status = "stale";
    }
    if (!latest && report.status === "recent") report.status = "stale";
    latest = false;
    if (!report.samples) { result.truncated = true; continue; }
    if (!samples.length) samples = points;
    byId.set(report.id, points);
    if (report.status === "recent") result.validForMs = Math.max(0, report.lastMs + 5000 - nowMs);
    if (report.partial) result.truncated = true;
    result.runs.push(report);
  }
  if (telemetry) result.gap ||= result.source === "file" || result.skipped > 0 || result.runs.some(r => r.partial || r.gaps > 0);
  return { analysis: result, samples, rounds: byId };
}
