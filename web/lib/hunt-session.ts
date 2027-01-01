import type { HuntSample } from "./hunt-analysis.ts";
import { clipTrack, clipWindows, huntBins, lowerBound } from "./hunt-bins.ts";
import { intersect, summarizeTracks, type PartyTrack } from "./hunt-party-statistics.ts";
import { combatTrack, type HuntWindow } from "./hunt-statistics.ts";
import type { HuntRoundOption } from "./hunt-team.ts";
import type { HuntRange, HuntTimeline } from "./hunt-timeline.ts";

export type SessionSelection = {
  scope?: "session"; from?: number; to?: number; minutes?: 5 | 15; compare?: "previous" | "before";
};

// Only rounds compatible with the anchor enter here. An intervening different
// roster, map or channel is a barrier even when the two visits are close.
export function huntSessions<T extends { option: HuntRoundOption }>(rounds: T[], barriers: number[], anchor: T) {
  barriers.sort((a, b) => a - b);
  const sessions: T[][] = [];
  let end = 0, barrier = 0;
  for (const round of rounds.toSorted((a, b) => a.option.startMs - b.option.startMs)) {
    const { startMs, lastMs } = round.option;
    const next = lowerBound(barriers, time => time >= startMs);
    if (!sessions.length || startMs - end > 300_000 || next !== barrier) {
      sessions.push([]);
      end = lastMs;
    }
    sessions.at(-1)!.push(round);
    end = Math.max(end, lastMs);
    barrier = next;
  }
  const index = sessions.findIndex(session => session.includes(anchor));
  return { current: sessions[index], previous: sessions[index - 1] };
}

export type SessionRound = { option: HuntRoundOption; members: (PartyTrack | undefined)[] };

function extent(rounds: SessionRound[]): HuntRange {
  const startMs = rounds[0].option.startMs;
  return { startMs, lastMs: rounds.reduce((end, r) => Math.max(end, r.option.lastMs), startMs) };
}

// Intersect within each round, then sweep the actual windows, not their outer
// spans. The earlier round wins an overlap; later rounds can fill its holes.
function sessionWindows(rounds: SessionRound[]) {
  const edges = [];
  for (const [index, { option, members }] of rounds.entries()) {
    if (option.lastMs <= option.startMs) continue;
    const observed = members.flatMap(m => m?.windows.length ? [clipWindows(m.windows, option)] : []);
    if (!observed.length) continue;
    for (const { start, end } of observed.reduce(intersect)) {
      edges.push({ time: start, index, begin: true }, { time: end, index, begin: false });
    }
  }
  const windows: (HuntWindow & { index: number })[] = [];
  const active = new Set<number>();
  let start = 0;
  for (const edge of edges.sort((a, b) => a.time - b.time)) {
    if (start < edge.time && active.size) {
      const index = Math.min(...active);
      const last = windows.at(-1);
      if (last?.index === index && last.end === start) last.end = edge.time;
      else windows.push({ start, end: edge.time, index });
    }
    if (edge.begin) active.add(edge.index);
    else active.delete(edge.index);
    start = edge.time;
  }
  return windows;
}

function align(rounds: SessionRound[], roles: string[]) {
  const windows = sessionWindows(rounds);
  const tracks = roles.map((role): PartyTrack & { samples: HuntSample[] } => ({ role, id: "", samples: [], windows: [], events: [] }));
  for (const window of windows) {
    const { members } = rounds[window.index];
    for (const [i, member] of members.entries()) {
      if (!member?.windows.length) continue;
      const track = tracks[i];
      const slice = clipTrack(member, { startMs: window.start, lastMs: window.end });
      track.id = member.id;
      track.windows.push(window);
      for (const event of slice.events) track.events.push(event);
      // In a sub-tick intersection keep the preceding identity sample only
      // once, before all windows. It cannot land in another round's window.
      if (track.samples.length && slice.samples[0].combat!.at_ms < window.start) continue;
      track.samples.push({ ...slice.samples[0], gap: true }, ...slice.samples.slice(1));
    }
  }
  return { tracks, windows };
}

export function sessionMember(role: string, id: string, samples: HuntSample[]): PartyTrack {
  return { role, id, samples: samples.filter(p => p.combat && !p.end_reason), ...combatTrack(samples) };
}

export function summarizeSession(current: SessionRound[], previous: SessionRound[] | undefined, roles: string[],
  expected: number | null, now: number, query: SessionSelection) {
  const { startMs, lastMs } = extent(current);
  const selection = { startMs: query.from ?? (query.minutes ? Math.max(startMs, lastMs - query.minutes * 60_000) : startMs),
    lastMs: query.to ?? lastMs };
  if (selection.startMs < startMs || selection.lastMs > lastMs) return null;
  const { tracks, windows } = align(current, roles);
  function summary(members: PartyTrack[], common: HuntWindow[], range?: HuntRange) {
    const selected = range ? members.map(m => clipTrack(m, range)) : members;
    return summarizeTracks(selected, range ? clipWindows(common, range) : common, expected, now,
      selected.filter(m => m.windows.length).length);
  }
  const timeline: HuntTimeline = { startMs, lastMs, selection, baseline: null,
    overview: huntBins(tracks, windows, { startMs, lastMs }),
    segments: current.map(({ option: { id, startMs, lastMs } }) => {
      const [bin] = huntBins(tracks, windows, { startMs, lastMs }, true);
      return { id, startMs, lastMs, expPerMinute: bin?.expPerMinute ?? null,
        potionsPerMinute: bin?.potionsPerMinute ?? null, ammoPerMinute: bin?.ammoPerMinute ?? null, dps: bin?.dps ?? null };
    }),
  };
  if (selection.startMs !== startMs || selection.lastMs !== lastMs) timeline.bins = huntBins(tracks, windows, selection);
  if (query.compare === "previous" && previous) {
    const prior = align(previous, roles);
    timeline.baseline = { ...summary(prior.tracks, prior.windows), ...extent(previous) };
  } else if (query.compare === "before") {
    const before = selection.startMs - (selection.lastMs - selection.startMs);
    if (before >= startMs) {
      const range = { startMs: before, lastMs: selection.startMs };
      timeline.baseline = { ...summary(tracks, windows, range), ...range };
    }
  }
  if (!timeline.baseline?.coveredMs) timeline.baseline = null;
  return { timeline, summary: summary(tracks, windows, selection) };
}
