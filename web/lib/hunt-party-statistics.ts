import { combatTrack, summarizeHunt, type HuntWindow } from "./hunt-statistics.ts";
import type { HuntMode, HuntPhase, HuntReport, ObservedMetric } from "./hunt-analysis.ts";
import type { CombatReport, CombatTotals, PartyAggregate, PartyInput, PartySummary } from "./hunt-team.ts";

// Both lists are ordered, disjoint runs of observed time, not individual sampling ticks.
export function intersect(a: HuntWindow[], b: HuntWindow[]): HuntWindow[] {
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

export function sumKnown(values: readonly (number | null)[]) {
  let sum: number | null = null;
  for (const value of values) {
    if (value !== null && Number.isFinite(value)) sum = (sum ?? 0) + value;
  }
  return sum;
}

function sumMetric(metrics: readonly ObservedMetric[], memberTime = false): ObservedMetric {
  const known = metrics.filter(row => Number.isFinite(row.value));
  const coverage = known.map(row => row.coveredMs);
  return {
    value: sumKnown(known.map(row => row.value)),
    coveredMs: memberTime ? coverage.reduce((sum, ms) => sum + ms, 0) : coverage.length ? Math.min(...coverage) : 0,
    perMinute: sumKnown(metrics.map(row => row.perMinute)),
  };
}

function sumTotals(rows: readonly CombatTotals[]): CombatTotals {
  const total: CombatTotals = {
    attempts: 0, effective: 0, empty: 0, allMiss: 0, unknown: 0, hits: 0, misses: 0, unknownSegments: 0,
    damage: 0, dph: null, hitRate: null, effectiveRate: null,
  };
  for (const row of rows) {
    total.attempts += row.attempts;
    total.effective += row.effective;
    total.empty += row.empty;
    total.allMiss += row.allMiss;
    total.unknown += row.unknown;
    total.hits += row.hits;
    total.misses += row.misses;
    total.unknownSegments += row.unknownSegments;
    total.damage += row.damage;
  }
  const known = total.attempts - total.unknown;
  if (known) total.effectiveRate = total.effective / known;
  if (total.hits + total.misses) total.hitRate = total.hits / (total.hits + total.misses);
  if (total.hits) total.dph = total.damage / total.hits;
  return total;
}

function combineCombat(reports: readonly HuntReport[], coveredMs: number) {
  const groups = new Map<number, CombatTotals[]>();
  const skillNames: Record<number, string> = {};
  for (const report of reports) {
    for (const [id, name] of Object.entries(report.skillNames ?? {})) {
      if (skillNames[Number(id)] === undefined) skillNames[Number(id)] = name;
    }
    for (const row of report.combat!.skills) {
      const rows = groups.get(row.skillId) ?? [];
      rows.push(row);
      groups.set(row.skillId, rows);
    }
  }
  const total = sumTotals(reports.map(report => report.combat!));
  const combat: CombatReport = {
    ...total, coveredMs,
    dps: coveredMs && reports.some(r => r.combat!.dps !== null) ? total.damage * 1000 / coveredMs : null,
    skills: [...groups].map(([skillId, rows]) => ({ skillId, ...sumTotals(rows) })),
  };
  return { combat, skillNames: Object.keys(skillNames).length ? skillNames : undefined };
}

// Interpolate only between retained points of one member's trend, and only where
// that member has a value. Dropping a temporary gap from a cumulative sum
// would show a fictitious decline. Entirely unobserved members are excluded.
function aggregateTrend(reports: readonly HuntReport[]): PartyAggregate["trend"] {
  const times = [...new Set(reports.flatMap(({ trend }) => trend.map(({ elapsedMs }) => elapsedMs)))].sort((a, b) => a - b);
  if (!times.length) return [];
  const points = times.map(elapsedMs => {
    let value: number | null = 0;
    for (const { trend } of reports) {
      let member: number | null = null;
      for (const [i, point] of trend.entries()) {
        if (point.elapsedMs === elapsedMs) {
          member = point.exp;
          break;
        }
        if (point.elapsedMs > elapsedMs) {
          const previous = trend[i - 1];
          if (previous && previous.exp !== null && point.exp !== null) {
            member = previous.exp + (point.exp - previous.exp) * (elapsedMs - previous.elapsedMs) / (point.elapsedMs - previous.elapsedMs);
          }
          break;
        }
      }
      if (member === null) {
        value = null;
        break;
      }
      value += member;
    }
    return { elapsedMs, exp: value };
  });
  const stride = Math.max(1, Math.ceil((points.length - 1) / 179));
  const keep = new Set<number>();
  for (let i = 0; i < points.length; i += stride) keep.add(i);
  keep.add(points.length - 1);
  points.forEach(({ exp }, i) => {
    if (exp === null) keep.add(i);
  });
  return [...keep].sort((a, b) => a - b).map(i => points[i]);
}

function aggregateParty(reports: readonly HuntReport[], coveredMs: number): PartyAggregate {
  const metric = (pick: (report: HuntReport) => ObservedMetric) => sumMetric(reports.map(pick));
  const mode = (key: HuntMode) => {
    const rows = reports.map(report => report.modes[key]);
    return {
      durationMs: rows.reduce((sum, row) => sum + row.durationMs, 0),
      exp: sumMetric(rows.map(row => row.exp), true),
    };
  };
  const phases: Record<HuntPhase, number> = { fight: 0, travel: 0, wait: 0, paused: 0, unknown: 0 };
  for (const report of reports) {
    for (const key of Object.keys(phases) as HuntPhase[]) phases[key] += report.phases[key];
  }
  const transfers = new Map<string, PartyAggregate["transfers"][number]>();
  let samples = 0, durationMs = 0, gaps = 0, gapMs = 0, ropeMs = 0;
  for (const report of reports) {
    samples += report.samples;
    durationMs += report.durationMs;
    gaps += report.gaps;
    gapMs += report.gapMs;
    ropeMs += report.ropeMs;
    for (const row of report.transfers) {
      const key = `${row.from}:${row.to}`;
      const total = transfers.get(key) ?? { from: row.from, to: row.to, count: 0, elapsedMs: 0 };
      total.count += row.count;
      total.elapsedMs += row.elapsedMs;
      transfers.set(key, total);
    }
  }
  const { combat, skillNames } = combineCombat(reports, coveredMs);
  return {
    coveredMs, combat, skillNames,
    exp: metric(report => report.exp),
    mesos: metric(report => report.mesos),
    rewards: metric(report => report.rewards),
    rewardExp: metric(report => report.rewardExp),
    attacks: metric(report => report.attacks),
    hp: metric(report => report.hp),
    mp: metric(report => report.mp),
    ammo: metric(report => report.ammo),
    potions: metric(report => report.potions),
    phases,
    modes: { solo: mode("solo"), party: mode("party"), coordinated: mode("coordinated"), unknown: mode("unknown") },
    samples, durationMs, gaps, gapMs, ropeMs,
    transfers: [...transfers.values()].sort((a, b) => b.count - a.count || a.from - b.from || a.to - b.to).slice(0, 32),
    trend: aggregateTrend(reports.filter(report => Number.isFinite(report.exp.value))),
  };
}

// The caller has selected one environment, map, roster and round. Compare only members
// with an observable attack feed, never filling a missing role with zero damage.
export function summarizeParty(members: readonly PartyInput[], expected: number | null, nowMs: number): PartySummary {
  const tracks = members.map(({ samples }) => combatTrack(samples));
  const observed = tracks.filter(track => track.windows.length).map(track => track.windows);
  const windows = observed.length ? observed.reduce(intersect) : [];
  return summarizeTracks(members.map((member, i) => ({ ...member, events: tracks[i].events,
    windows: tracks[i].windows.length ? windows : [] })), windows, expected, nowMs, observed.length);
}

export type PartyTrack = PartyInput & ReturnType<typeof combatTrack>;

export function summarizeTracks(members: readonly PartyTrack[], windows: HuntWindow[], expected: number | null,
  nowMs: number, available: number): PartySummary {
  const startMs = windows[0]?.start ?? null, lastMs = windows.at(-1)?.end ?? null;
  const coveredMs = windows.reduce((sum, w) => sum + (w.end - w.start), 0);
  const summary: PartySummary = {
    startMs, lastMs, coveredMs, observed: coveredMs ? available : 0,
    complete: false, damage: null, dps: null, expPerMinute: null, reason: null, aggregate: null,
    members: members.map(({ role }) => ({ role, report: null, share: null })),
  };
  if (!coveredMs) {
    summary.reason = available ? "成员没有重叠的有效战斗时段" : "缺少连续的本人战斗样本";
    return summary;
  }

  const reports: HuntReport[] = [];
  for (const [i, track] of members.entries()) {
    if (!track.windows.length) continue;
    const report = summarizeHunt(track.samples, nowMs, { ...track, origin: windows[0].start });
    report.id = track.id;
    summary.members[i].report = report;
    reports.push(report);
  }
  const aggregate = aggregateParty(reports, coveredMs);
  summary.aggregate = aggregate;
  const { damage, dps, unknown, unknownSegments } = aggregate.combat;

  const reasons: string[] = [];
  if (expected === null) reasons.push("名册未知，仅统计已观察成员");
  else if (available !== expected || reports.some(r => r.combat!.coveredMs !== coveredMs)) reasons.push("成员缺样，仅统计已观察成员");
  if (unknown || unknownSegments) reasons.push("有未判定的出手或伤害段，仅列已确认伤害");
  summary.complete = !reasons.length;
  if (dps !== null) {
    summary.damage = damage;
    summary.dps = dps;
    if (summary.complete && damage) {
      for (const member of summary.members) {
        if (member.report) member.share = member.report.combat!.damage / damage;
      }
    }
  }
  const gaps = windows.filter((w, i) => i > 0 && windows[i - 1].end < w.start).length;
  if (gaps) reasons.push(`已剔除 ${gaps} 处共同窗口内的缺口`);
  summary.expPerMinute = aggregate.exp.perMinute;
  const minExpMs = aggregate.exp.coveredMs;
  if (minExpMs < coveredMs) reasons.push(`实收经验排除跨界或不可比增量，成员最短覆盖 ${minExpMs / 1000} 秒`);
  summary.reason = reasons.join("；") || null;
  return summary;
}
