import type { Assignment, Environment, Platform } from "../../fleet/protocol.ts";
import type { CoopStore } from "../store.ts";
import { partition } from "./platforms.ts";
import { autoPlan, currentRisk, type AutoInput, type AutoEvidence } from "./auto.ts";
import { emptyReport, measure, track, improves, reliable, HOLD_MS, TRIAL_MS,
  type Member, type Participant, type Policy, type Report, type Track } from "./windows.ts";

export { HOLD_MS, TRIAL_MS, IMPROVEMENT } from "./windows.ts";
export type { AutoInput, AutoEvidence, AutoMember } from "./auto.ts";
export type EvidenceWindow = { since: number; next?: Pick<Assignment, "epoch" | "generation"> };
export type HuntPreview = {
  mapId: number | null; terrainVersion: string | null; platforms: Record<string, Platform>;
  auto?: AutoEvidence;
  reports: Report[]; recommended: Policy; decision: "hold" | "trial" | "adopt" | "rollback"; reason: string;
};

export async function readPreview(store: Pick<CoopStore, "eval">, environment: Environment,
  members: readonly Participant[], nowMs: number, current: Policy, sinceMs: number, isTrial = true, auto?: AutoInput,
  window?: EvidenceWindow): Promise<HuntPreview> {
  const { readTelemetryWindow } = await import("../analytics/index.ts");
  const { huntRound } = await import("../../hunt-log.ts");
  const input = await Promise.all(members.map(async m => {
    const { samples: history, live, heatLive } = await readTelemetryWindow(store, environment, m.name, nowMs);
    // A retiring lease can still publish after the preference changed. Filter
    // before computing any report, reachability or historical heat, not just EXP.
    const samples = history.filter(p => {
      if (p.run !== history[0].run || (window && p.ts_ms < window.since)) return false;
      if (!window?.next || p.mode !== "coordinated") return true;
      const generation = Number(p.scope!.slice(window.next.epoch.length + 1));
      return Number.isSafeInteger(generation) && generation >= window.next.generation &&
        p.scope === `${window.next.epoch}:${generation}`;
    });
    const last = samples.at(-1);
    const heat = auto && samples.findLast(p => p.heat);
    return { ...m, samples, live: !!last && live.has(`${huntRound(last)}:${last.seq}`),
      heatLive: !!heat && heatLive.has(`${huntRound(heat)}:${heat.seq}`) };
  }));
  return previewHunt(input, nowMs, current, sinceMs, isTrial, auto);
}

export function previewHunt(members: readonly Member[], nowMs: number, current: Policy, sinceMs: number, isTrial = true,
  auto?: AutoInput): HuntPreview {
  const fixed = emptyReport("fixed", members), free = emptyReport("free", members), trial = emptyReport("experience", members);
  const age = nowMs - sinceMs;
  const result: HuntPreview = { mapId: null, terrainVersion: null, platforms: {}, reports: [free, fixed, trial],
    recommended: current, decision: "hold", reason: "" };
  const insufficient = (reason: string): HuntPreview => isTrial && current === "experience" && age >= TRIAL_MS
    ? { ...result, decision: "rollback", recommended: "fixed", reason: `试行到期，退回等宽：${reason}` }
    : { ...result, reason };
  const tracks = members.map(m => track(m, members.length)).filter((t): t is Track => !!t);
  // Another actor may be on a rope, paused or missing data. None of those
  // conditions cancels a confirmed hazard in an already assigned zone.
  if (auto && current === "experience") {
    const risk = currentRisk(tracks, auto, nowMs);
    if (risk) return { ...result, decision: "rollback", recommended: "fixed", reason: risk,
      auto: { key: "", profile: "", changed: [], members: [], unsafe: true } };
  }
  if (tracks.length < 2 || tracks.length > 6 || tracks.length !== members.length || new Set(members.map(m => m.characterId)).size !== members.length ||
      new Set(members.map(m => m.name)).size !== members.length) return insufficient("角色、同轮样本或技能装备画像不完整");
  const first = tracks[0].last;
  if (tracks.some(({ last }) => last.party_id !== first.party_id || last.roster !== first.roster || last.map_id !== first.map_id)) {
    return insufficient("队伍、名册或地图不一致");
  }
  result.mapId = first.map_id;
  const version = first.terrain_version;
  if (!version || !/^t1-[a-f0-9]{8}$/.test(version) || tracks.some(t => t.last.terrain_version !== version)) {
    return insufficient("地形版本缺失或不一致");
  }
  result.terrainVersion = version;
  if (auto) {
    // Sparse publications describe only their own actor. A change in anyone's
    // observed context starts a new common baseline, even on the same terrain.
    for (const t of tracks) {
      const heat = t.heat;
      if (!heat) continue;
      const changed = t.points.findLastIndex(p => p.heat && (p.heat.other_players !== heat.other_players ||
        p.heat.party_relation !== heat.party_relation || p.heat.exp_sharing !== heat.exp_sharing));
      if (changed >= 0) {
        const first = t.points.find((p, i) => i > changed && p.heat)!;
        t.profileSince = Math.max(t.profileSince, first.ts_ms);
      }
    }
  }
  // A long successful run must not hide a recent stall. Keep a full trial window
  // for auto comparisons; manual previews retain their original lifetime reports.
  const start = auto ? Math.max(sinceMs, nowMs - TRIAL_MS) : sinceMs;
  for (const report of result.reports) measure(tracks, report, report.policy === current ? start : undefined);
  const aligned = tracks.every(({ last, at }, j) => members[j].live !== false && at.has(last.ts_ms) && last.policy === current &&
    last.scope === first.scope && last.phase !== "paused" &&
    nowMs >= last.ts_ms && nowMs - last.ts_ms <= 5000);
  if (!aligned) return insufficient("等待同一分配代次的全员新鲜样本");
  if (auto) {
    if (members.some(m => m.heatLive === false)) return insufficient("等待各端实时热力，补传不能触发换区");
    return autoPlan(result, tracks, auto, version, age, isTrial && current === "experience");
  }
  const candidate = partition(tracks, version);
  result.platforms = candidate.platforms;
  if (current === "experience" && tracks.every(t => t.last.zone && t.last.scope)) {
    // The real issued plan remains authoritative during the trial, even on a rope.
    result.platforms = Object.fromEntries(tracks.map(t => [t.name, { terrain_version: version, platforms: t.last.zone! }]));
  }
  if (age < HOLD_MS) return insufficient(`最短保持期 60 秒，暂不切换。${candidate.reason}`);
  if (!reliable(fixed)) return insufficient(`等宽基线缺少 60 秒共同到位观察或覆盖不足。${candidate.reason}`);
  const baseline = reliable(free) && improves(free, fixed) ? free : fixed;
  if (current === "experience") {
    if (!reliable(trial)) return insufficient("等待平台方案满 60 秒共同到位且覆盖达到 80%");
    if (improves(trial, baseline)) return { ...result, decision: "adopt", reason: "计入交接与入区后，实收经验改善至少 10%" };
    return { ...result, decision: "rollback", recommended: baseline.policy, reason: "计入交接与入区后，改善不足 10%，退回已测基线" };
  }
  if (baseline === free) {
    return { ...result, decision: "adopt", recommended: "free", reason: "自由行动实测优于等宽至少 10%" };
  }
  if (current === "free" && (!reliable(free) || (baseline === fixed && !improves(fixed, free)))) {
    return insufficient("自由行动观察不足或与等宽差异未达 10%，保留原方案");
  }
  if (current === "free" && baseline === fixed) {
    return { ...result, decision: "adopt", recommended: "fixed", reason: "等宽实测优于自由行动至少 10%" };
  }
  if (tracks.some(t => t.last.positioning)) return insufficient("等待当前分配全员到位");
  if (!Object.keys(result.platforms).length) return insufficient(candidate.reason);
  if (trial.coveredMs) return insufficient("本轮已有平台试行记录，保留原方案，避免自动重复试行");
  return { ...result, decision: "trial", recommended: "experience", reason: `${candidate.reason}。平台收益未测，仅建议限时试行 120 秒` };
}
