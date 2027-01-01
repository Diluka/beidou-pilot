import type { ObservedMetric } from "./hunt-analysis.ts";
import { sumKnown, type PartyTrack } from "./hunt-party-statistics.ts";
import { consumption, continuous, experience, huntPoints, metric, observe, summarizeCombat, type HuntWindow } from "./hunt-statistics.ts";
import type { HuntBin, HuntRange } from "./hunt-timeline.ts";

// All three series are ordered. Seek to each edge instead of scanning a long
// teammate's entire log for every short round, bin or comparison.
export function lowerBound<T>(items: readonly T[], matches: (value: T) => boolean) {
  let low = 0, high = items.length;
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (matches(items[mid])) high = mid;
    else low = mid + 1;
  }
  return low;
}

export function clipWindows(windows: HuntWindow[], { startMs, lastMs }: HuntRange) {
  const clipped: HuntWindow[] = [];
  for (let i = lowerBound(windows, w => w.end > startMs); i < windows.length && windows[i].start < lastMs; i++) {
    clipped.push({ start: Math.max(startMs, windows[i].start), end: Math.min(lastMs, windows[i].end) });
  }
  return clipped;
}

export function clipTrack(track: PartyTrack, range: HuntRange): PartyTrack {
  const { samples, events } = track;
  const windows = clipWindows(track.windows, range);
  if (!windows.length) return { ...track, windows, events: [], samples: [] };
  const start = windows[0].start, end = windows.at(-1)!.end;
  // Keep a preceding observation for identity when the cut contains events
  // but no complete sample. summarizeHunt excludes it from counter deltas.
  const first = lowerBound(samples, p => p.combat!.at_ms >= start);
  const last = lowerBound(samples, p => p.combat!.at_ms > end);
  const after = (t: number) => lowerBound(events, e => e.attack[1] > t || e.afterMs >= t);
  return { ...track, windows, events: events.slice(after(start), after(end)),
    samples: first < last ? samples.slice(first, last) : [samples[Math.max(0, first - 1)]] };
}

function rate({ value, coveredMs }: ObservedMetric) {
  return value !== null && coveredMs > 0 ? value * 60_000 / coveredMs : null;
}

// Reserve edges for gaps, including gaps shorter than a normal bin. If the
// observation is too fragmented, mask affected bins rather than joining runs.
function partition(windows: HuntWindow[], { startMs, lastMs }: HuntRange) {
  const edges = [startMs];
  let end = startMs;
  for (const window of clipWindows(windows, { startMs, lastMs })) {
    if (window.start > end) {
      if (end !== startMs) edges.push(end);
      edges.push(window.start);
    }
    end = window.end;
  }
  if (end !== startMs && end < lastMs) edges.push(end);
  const mask = edges.length >= 180;
  if (mask) edges.length = 1;
  const width = Math.max(5000, Math.ceil((lastMs - startMs) / (181 - edges.length) / 1000) * 1000);
  edges.push(lastMs);
  const bins = [];
  for (let i = 1; i < edges.length; i++) {
    for (let start = edges[i - 1]; start < edges[i]; start += width) {
      const bin = { startMs: start, lastMs: Math.min(start + width, edges[i]) };
      bins.push({ ...bin, mask });
    }
  }
  return bins;
}

export function huntBins(tracks: PartyTrack[], windows: HuntWindow[], range: HuntRange, single = false): HuntBin[] {
  const { startMs, lastMs } = range;
  if (lastMs <= startMs) return [];
  const ranges = single ? [{ startMs, lastMs, mask: false }] : partition(windows, range);
  const bins = ranges.map(bin => {
    const covered = clipWindows(windows, bin).reduce((ms, w) => ms + (w.end - w.start), 0);
    return { ...bin, covered, hidden: bin.mask && covered < bin.lastMs - bin.startMs };
  });
  const rows = tracks.map(track => {
    const slice = clipTrack(track, range);
    const counters = bins.map(() => ({ exp: metric(), potions: metric(), ammo: metric() }));
    // A counter pair crossing an internal bin edge belongs wholly to its end
    // observation. Only the outer selection and real coverage gaps discard pairs.
    const { points } = huntPoints(slice.samples, slice);
    for (let i = 1; i < points.length; i++) {
      const a = points[i - 1], b = points[i], dt = b.elapsed_ms - a.elapsed_ms;
      if (!continuous(a, b, dt)) continue;
      const bucket = counters[lowerBound(bins, bin => bin.lastMs >= b.combat!.at_ms)];
      observe(bucket.exp, dt, experience(a, b));
      observe(bucket.potions, dt, consumption(a.potions, b.potions));
      observe(bucket.ammo, dt, consumption(a.ammo, b.ammo));
    }
    return bins.map((bin, i) => {
      const combat = summarizeCombat(bin.hidden ? { windows: [], events: [] } : clipTrack(slice, bin));
      return { combat, member: { role: track.role, dps: combat.dps,
        expPerMinute: bin.hidden ? null : rate(counters[i].exp),
        potionsPerMinute: bin.hidden ? null : rate(counters[i].potions),
        ammoPerMinute: bin.hidden ? null : rate(counters[i].ammo) } };
    });
  });
  return bins.map((bin, i) => {
    const covered = bin.hidden ? 0 : bin.covered;
    const members = rows.map(row => row[i].member);
    const damage = rows.reduce((sum, row) => sum + row[i].combat.damage, 0);
    const dps = covered && members.some(member => member.dps !== null) ? damage * 1000 / covered : null;
    return { startMs: bin.startMs, lastMs: bin.lastMs, members, dps,
      expPerMinute: sumKnown(members.map(m => m.expPerMinute)),
      potionsPerMinute: sumKnown(members.map(m => m.potionsPerMinute)),
      ammoPerMinute: sumKnown(members.map(m => m.ammoPerMinute)) };
  });
}
