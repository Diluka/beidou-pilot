import { createHash } from "node:crypto";
import type { HuntSample, ObservedMetric } from "../../hunt-analysis.ts";
import { huntRound } from "../../hunt-log.ts";
import { summarizeHunt } from "../../hunt-statistics.ts";

export const hour = 3_600_000;
export const windows = [[10_000, 2 * hour], [60_000, 48 * hour], [hour, 720 * hour]] as const;
export type Range = [number, number];
export type Progress = { ranges: Range[]; until: number; missing: boolean };
export type Bucket = { key: string; until: number; totals: Record<string, number> };
export const metrics = ["exp", "rewardExp", "rewards", "mesos", "attacks", "ammo", "potions"] as const;

export function subject(name: string, point: HuntSample): string {
  // The log's run contains the original controller session and request, not
  // the runId of a possibly different container forwarding the old file.
  return createHash("sha256").update(`${name}:${huntRound(point)}`).digest("hex");
}

export function profile(run: string, p: HuntSample): string {
  const condition = createHash("sha256").update(JSON.stringify([p.terrain_version, p.level, p.job, p.weapon,
    p.equipment, p.skill_profile, p.mode, p.party_id, p.party_generation, p.roster, p.policy, p.scope, p.zone,
    p.participant_count])).digest("hex").slice(0, 24);
  return `stats:hunt:${run}:${condition}`;
}

export function sumMetric(buckets: readonly Pick<Bucket, "totals">[], metric: typeof metrics[number]): ObservedMetric {
  let coveredMs = 0, value = 0;
  for (const { totals } of buckets) {
    coveredMs += totals[`${metric}Ms`] ?? 0;
    value += totals[metric] ?? 0;
  }
  return { value: coveredMs ? value : null, coveredMs, perMinute: coveredMs >= 60_000 ? value * 60_000 / coveredMs : null };
}

// A missing sequence is never a billable interval. Inserting n replaces the
// old gap (zero contribution) with just n-1→n and n→n+1. The cursor and both
// contributions are committed together; no interval can be applied twice.
export function advance(name: string, batch: readonly HuntSample[], previous: Progress,
  neighbors: readonly HuntSample[], now: number) {
  const points = new Map(neighbors.map(p => [p.seq, p]));
  const inserted = new Map<number, HuntSample>();
  for (const point of batch) {
    if (previous.ranges.some(([lo, hi]) => lo <= point.seq && point.seq <= hi) || inserted.has(point.seq)) continue;
    inserted.set(point.seq, point);
    points.set(point.seq, point);
  }
  const ranges: Range[] = [];
  const candidates: Range[] = [...previous.ranges, ...Array.from(inserted.keys(), (n): Range => [n, n])];
  for (const [lo, hi] of candidates.sort((a, b) => a[0] - b[0])) {
    const last = ranges.at(-1);
    if (last && lo === last[1] + 1) last[1] = hi;
    else ranges.push([lo, hi]);
  }
  if (ranges.length > 10_000) throw new Error("采样缺口过多，等待较早的序号补齐。");
  const progress = { ranges, until: previous.until, missing: previous.missing };
  const buckets = new Map<string, Bucket>();
  const run = subject(name, batch[0]);
  const ends = new Set<number>();
  for (const p of inserted.values()) {
    progress.until = Math.max(progress.until, Math.floor(p.ts_ms / hour) * hour + 721 * hour);
    ends.add(p.seq);
    ends.add(p.seq + 1);
  }
  for (const n of ends) {
    const a = points.get(n - 1), b = points.get(n);
    if (!a || !b) {
      // The other endpoint was committed, but evicted from the raw stream.
      if (ranges.some(([lo, hi]) => lo < n && n <= hi)) progress.missing = true;
      continue;
    }
    if (a.end_reason || b.end_reason) continue;
    const report = summarizeHunt([a, b], now);
    const prefix = profile(run, a);
    for (const [width, retention] of windows) {
      const start = Math.floor(b.ts_ms / width) * width;
      const until = start + width + retention;
      if (until <= now) continue;
      // Never merge across rounds on a map number alone. The subject binds
      // the workbench, controller, character, map and local scene generation.
      const key = `${prefix}:${width}:${start}`;
      const bucket: Bucket = buckets.get(key) ?? { key, until, totals: {} };
      const t = bucket.totals;
      const add = (field: string, amount: number) => { if (amount) t[field] = (t[field] ?? 0) + amount; };
      add("coveredMs", report.coveredMs);
      add("gaps", report.gaps);
      add("gapMs", report.gapMs);
      add("ropeMs", report.ropeMs);
      for (const [phase, ms] of Object.entries(report.phases)) add(phase, ms);
      for (const metric of metrics) {
        add(metric, report[metric].value ?? 0);
        add(`${metric}Ms`, report[metric].coveredMs);
      }
      buckets.set(key, bucket);
    }
  }
  return { progress, cursor: ranges[0]?.[0] === 1 ? ranges[0][1] : 0,
    samples: [...inserted.values()], buckets: [...buckets.values()] };
}
