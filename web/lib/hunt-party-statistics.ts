import { combatTrack, summarizeHunt, type HuntWindow } from "./hunt-statistics.ts";
import type { PartyInput, PartySummary } from "./hunt-team.ts";

// Both lists are ordered, disjoint runs of observed time, not individual sampling ticks.
function intersect(a: HuntWindow[], b: HuntWindow[]): HuntWindow[] {
  const common: HuntWindow[] = [];
  let i = 0, j = 0;
  while (i < a.length && j < b.length) {
    const start = Math.max(a[i].start, b[j].start);
    const end = Math.min(a[i].end, b[j].end);
    if (start < end) common.push({ start, end });
    if (a[i].end === end) i++;
    if (b[j].end === end) j++;
  }
  return common;
}

// The caller has selected one environment, map, roster and round. Compare only members
// with an observable attack feed, never filling a missing role with zero damage.
export function summarizeParty(members: readonly PartyInput[], expected: number | null, nowMs: number): PartySummary {
  const tracks = members.map(({ samples }) => combatTrack(samples));
  const observed = tracks.filter(track => track.windows.length).map(track => track.windows);
  const windows = observed.length ? observed.reduce(intersect) : [];
  const startMs = windows[0]?.start ?? null, lastMs = windows.at(-1)?.end ?? null;
  const coveredMs = windows.reduce((sum, w) => sum + (w.end - w.start), 0);
  const summary: PartySummary = {
    startMs, lastMs, coveredMs, observed: coveredMs ? observed.length : 0,
    complete: false, damage: null, dps: null, expPerMinute: null, reason: null,
    members: members.map(({ role }) => ({ role, report: null, share: null })),
  };
  if (!coveredMs) {
    summary.reason = observed.length ? "成员没有重叠的有效战斗时段" : "缺少连续的本人战斗样本";
    return summary;
  }

  let damage = 0, unknown = false, expRate = 0, minExpMs = coveredMs;
  for (const [i, { samples, id }] of members.entries()) {
    const track = tracks[i];
    if (!track.windows.length) continue;
    const report = summarizeHunt(samples, nowMs, { windows, events: track.events });
    report.id = id;
    summary.members[i].report = report;
    const combat = report.combat!;
    damage += combat.damage;
    unknown ||= combat.unknown > 0 || combat.unknownSegments > 0;
    minExpMs = Math.min(minExpMs, report.exp.coveredMs);
    if (report.exp.perMinute !== null) expRate += report.exp.perMinute;
  }

  const reasons: string[] = [];
  if (expected === null) reasons.push("名册未知，仅统计已观察成员");
  else if (observed.length !== expected) reasons.push("成员缺样，仅统计已观察成员");
  if (unknown) reasons.push("有未判定的出手或伤害段，仅列已确认伤害");
  summary.complete = !reasons.length;
  if (damage || !unknown) {
    summary.damage = damage;
    summary.dps = damage * 1000 / coveredMs;
    if (summary.complete && damage) {
      for (const member of summary.members) {
        if (member.report) member.share = member.report.combat!.damage / damage;
      }
    }
  }
  if (windows.length > 1) reasons.push(`已剔除 ${windows.length - 1} 处共同窗口内的缺口`);
  if (minExpMs >= 60_000) summary.expPerMinute = expRate;
  if (minExpMs < coveredMs) reasons.push(`实收经验排除跨界或不可比增量，成员最短覆盖 ${minExpMs / 1000} 秒`);
  summary.reason = reasons.join("；") || null;
  return summary;
}
