import type { HuntSample } from "../../hunt-analysis.ts";

export type Policy = "free" | "fixed" | "experience";
export type Participant = {
  name: string; characterId: number; mapId?: number; partyId?: number;
  sceneGeneration?: number; partyGeneration?: number; sessionId?: string;
};
export type Member = Participant & { samples: readonly HuntSample[]; live?: boolean; heatLive?: boolean };
export const HOLD_MS = 60_000, TRIAL_MS = 120_000, IMPROVEMENT = 0.1;
const profileKeys = ["map_id", "scene_generation", "party_id", "party_generation", "roster", "terrain_version",
  "job", "level", "equipment", "skill_profile"] as const;
export type Report = {
  policy: Policy; coveredMs: number; missingMs: number; settledMs: number; handoffMs: number;
  exp: number | null; boundaryExp: number; perMinute: number | null; peakVisible: number | null;
  members: { name: string; exp: number | null; boundaryExp: number; transfers: number; transferMs: number;
    ropeMs: number; waitMs: number; positioningMs: number; platform: number | null }[];
};

export function reliable(r: Report) {
  return r.perMinute !== null && r.settledMs >= HOLD_MS && r.missingMs <= r.coveredMs / 4;
}

// Charge handoff only once; positioning and waiting are already in coveredMs.
// Never manufacture an advantage from uncertain boundary gains in the baseline.
export function improves(a: Report, b: Report) {
  const proposal = a.exp! / (a.coveredMs + a.handoffMs);
  const ceiling = (b.exp! + b.boundaryExp) / (b.coveredMs + b.handoffMs);
  return proposal > ceiling && proposal * 100 >= ceiling * (100 + IMPROVEMENT * 100);
}

export function emptyReport(policy: Policy, members: readonly Participant[]): Report {
  return { policy, coveredMs: 0, missingMs: 0, settledMs: 0, handoffMs: 0, exp: null, boundaryExp: 0, perMinute: null, peakVisible: null,
    members: members.map(({ name }) => ({ name, exp: null, boundaryExp: 0, transfers: 0, transferMs: 0, ropeMs: 0,
      waitMs: 0, positioningMs: 0, platform: null })) };
}

// readTelemetry groups runs newest first, ascending seq within a run. Local scene/party
// generations and monotonic clocks are comparable only against the same client.
export function track(member: Member, count: number) {
  const { samples } = member;
  const points = samples.filter(p => p.run === samples[0].run && p.character_id === member.characterId);
  const last = points.at(-1);
  if (!last || last.end_reason || !last.party_id || !last.party_generation || !last.roster ||
      last.job === undefined || !last.level || !last.skill_profile || !last.equipment ||
      (member.mapId !== undefined && member.mapId !== last.map_id) ||
      (member.sessionId !== undefined && !last.run.startsWith(`${member.sessionId}:`)) ||
      (member.sceneGeneration !== undefined && member.sceneGeneration !== last.scene_generation) ||
      (member.partyGeneration !== undefined && member.partyGeneration !== last.party_generation) ||
      (member.partyId !== undefined && member.partyId !== last.party_id)) return;

  const at = new Map<number, number>();
  const segments: number[] = [];
  const transfers = new Map<number, { from: number; to: number; start: number }>();
  // An observed change starts a new comparison. A missing field is merely a
  // gap; dropping the prefix on every bad observation would hide poor coverage.
  const changed = points.findLastIndex(p => profileKeys.some(key => p[key] !== undefined && p[key] !== last[key]) ||
    (p.participant_count !== undefined && p.participant_count !== count));
  const profileSince = changed < 0 ? 0 : points[changed + 1]?.ts_ms ?? last.ts_ms;
  let segment = 0, ground = -1;
  for (let i = changed + 1; i < points.length; i++) {
    const p = points[i], a = points[i - 1];
    if (a && p.ts_ms < a.ts_ms) return;
    if (profileKeys.some(key => p[key] !== last[key]) || p.weapon !== last.weapon ||
        p.exp === undefined || !p.policy || p.phase === "paused" ||
        (p.policy === "free" ? p.mode !== "party" : p.mode !== "coordinated" || !p.scope ||
          p.participant_count !== count || p.positioning === undefined) ||
        (p.policy === "experience" && !p.zone)) continue;
    if (!i || segments[i - 1] === undefined || p.seq !== a.seq + 1 || p.gap || p.ts_ms <= a.ts_ms ||
        p.elapsed_ms <= a.elapsed_ms || p.elapsed_ms - a.elapsed_ms > 2500 ||
        Math.abs((p.ts_ms - a.ts_ms) - (p.elapsed_ms - a.elapsed_ms)) >= 1000 ||
        p.exp < a.exp! || p.policy !== a.policy || p.scope !== a.scope || p.zone !== a.zone ||
        p.wall_precision_ms !== a.wall_precision_ms) {
      segment++;
      ground = -1;
    }
    segments[i] = segment;
    at.set(p.ts_ms, i);
    if (p.platform && !p.rope) {
      if (ground >= 0 && points[ground].platform !== p.platform) {
        transfers.set(i, { from: points[ground].platform!, to: p.platform, start: ground });
      }
      ground = i;
    }
  }
  const publication = points.findLastIndex(p => p.heat);
  const heat = member.heatLive !== false && segments[publication] === segments[points.length - 1] &&
    points[publication]?.heat && last.elapsed_ms - points[publication].heat.to_ms <= 10_000
    ? points[publication].heat : undefined;
  return { name: member.name, live: member.live, points, last, at, segments, transfers, profileSince, heat, publication };
}
export type Track = NonNullable<ReturnType<typeof track>>;

// Join *boundaries*, not averaged rates or prorated EXP. One client can have
// extra observations inside a continuous interval, but both ends must match.
export function measure(tracks: Track[], report: Report, sinceMs?: number) {
  const { policy } = report;
  const earliest = Math.max(sinceMs ?? 0, ...tracks.map(t => t.profileSince));
  // Union of observation spans. Include long outages within a policy, not the
  // time a different policy ran. Only the intersection may earn experience.
  const spans = new Map<number, number>();
  const zones = tracks.map(t => t.points.findLast(p => t.at.has(p.ts_ms) && p.policy === policy)?.zone);
  for (const t of tracks) {
    let start: number | undefined;
    for (const p of t.points) {
      if (p.ts_ms < earliest) continue;
      if (p.policy && p.policy !== policy) start = undefined;
      if (p.policy !== policy) continue;
      start ??= p.ts_ms;
      spans.set(start, Math.max(spans.get(start) ?? start, p.ts_ms));
      start = p.ts_ms;
      if (!spans.has(start)) spans.set(start, start);
    }
  }
  const blocks: { start: number[]; end: number[] }[] = [];
  let possible = 0, coveredUntil = 0;
  for (const [time, until] of [...spans].sort(([a], [b]) => a - b)) {
    possible += Math.max(0, until - Math.max(coveredUntil, time));
    coveredUntil = Math.max(coveredUntil, until);
    const indexes = tracks.map(t => t.at.get(time) ?? -1);
    const points = tracks.map((t, j) => t.points[indexes[j]]);
    if (!points.every((p, j) => p?.policy === policy && p.scope === points[0].scope && p.zone === zones[j])) continue;
    const last = blocks.at(-1);
    if (last && tracks.every((t, j) => t.segments[last.end[j]] === t.segments[indexes[j]])) last.end = indexes;
    else blocks.push({ start: indexes, end: indexes });
  }
  let previous: number[] | undefined;
  for (const { start, end } of blocks) {
    const from = tracks[0].points[start[0]].ts_ms;
    const until = tracks[0].points[end[0]].ts_ms;
    // A timestamp rounded down to a second denotes [stamp, stamp+1000).
    // Only [latest possible start, earliest possible end] is guaranteed common.
    // Discard *whole* EXP increments crossing either boundary, even if huge.
    const lower = from + Math.max(...tracks.map((t, j) => t.points[start[j]].wall_precision_ms ?? 0));
    const included = tracks.map(({ points }, j) => {
      let a = start[j], b = end[j];
      while (a < b && points[a].ts_ms < lower) a++;
      while (a < b && points[b].ts_ms + (points[b].wall_precision_ms ?? 0) > until) b--;
      return { a, b };
    });
    if (included.some(({ a, b }) => a >= b)) continue;
    const prior = previous;
    if (!prior && sinceMs !== undefined) report.handoffMs = from - earliest;
    if (prior && tracks[0].points[prior[0]].scope !== tracks[0].points[start[0]].scope &&
        !tracks.some((t, j) => t.points.slice(prior[j] + 1, start[j]).some(p => p.policy && p.policy !== policy))) {
      report.handoffMs += from - tracks[0].points[prior[0]].ts_ms;
    }
    previous = end;
    report.coveredMs += until - lower;
    const positioning: [number, number][] = [];
    tracks.forEach(({ points, transfers }, j) => {
      const role = report.members[j];
      const { a, b } = included[j];
      const gain = points[b].exp! - points[a].exp!;
      const boundary = points[end[j]].exp! - points[start[j]].exp! - gain;
      role.boundaryExp += boundary;
      report.boundaryExp += boundary;
      role.exp = (role.exp ?? 0) + gain;
      report.exp = (report.exp ?? 0) + gain;
      for (let i = start[j]; i < end[j]; i++) {
        const p = points[i], at = Math.max(lower, p.ts_ms), ms = points[i + 1].ts_ms - at;
        if (ms <= 0) continue;
        if (p.phase === "wait") role.waitMs += ms;
        if (p.rope) role.ropeMs += ms;
        if (p.positioning) { role.positioningMs += ms; positioning.push([at, at + ms]); }
        if (p.platform) role.platform = p.platform;
        // No shared monster identity: a single complete viewpoint is a lower bound, not a team sum.
        if (p.mobs) report.peakVisible = Math.max(report.peakVisible ?? 0, p.mobs.reduce((n, row) => n + row[2], 0));
        const move = transfers.get(i + 1);
        if (move && points[move.start].ts_ms >= lower) {
          role.transfers++;
          role.transferMs += points[i + 1].ts_ms - points[move.start].ts_ms;
        }
      }
    });
    let cursor = lower;
    for (const [a, b] of positioning.sort(([a], [b]) => a - b)) {
      report.settledMs += Math.max(0, a - cursor);
      cursor = Math.max(cursor, b);
    }
    report.settledMs += until - cursor;
  }
  report.missingMs = Math.max(0, possible - report.coveredMs);
  if (report.coveredMs >= 60_000) report.perMinute = report.exp! * 60_000 / report.coveredMs;
}
