import type { HuntSample } from "../../hunt-analysis.ts";

export type Policy = "free" | "fixed" | "experience";
export type Participant = {
  name: string; characterId: number; mapId?: number; partyId?: number;
  sceneGeneration?: number; partyGeneration?: number; sessionId?: string;
};
export type Member = Participant & { samples: readonly HuntSample[]; live?: boolean };
export type Report = {
  policy: Policy; coveredMs: number; missingMs: number; settledMs: number; handoffMs: number;
  exp: number | null; perMinute: number | null; peakVisible: number | null;
  members: { name: string; exp: number | null; transfers: number; transferMs: number;
    ropeMs: number; waitMs: number; positioningMs: number; platform: number | null }[];
};

export function emptyReport(policy: Policy, members: readonly Participant[]): Report {
  return { policy, coveredMs: 0, missingMs: 0, settledMs: 0, handoffMs: 0, exp: null, perMinute: null, peakVisible: null,
    members: members.map(({ name }) => ({ name, exp: null, transfers: 0, transferMs: 0, ropeMs: 0,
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
  let segment = 0, ground = -1;
  for (const [i, p] of points.entries()) {
    const a = points[i - 1];
    if (a && p.ts_ms < a.ts_ms) return;
    if (p.map_id !== last.map_id || p.scene_generation !== last.scene_generation || p.party_id !== last.party_id ||
        p.party_generation !== last.party_generation || p.roster !== last.roster || p.terrain_version !== last.terrain_version ||
        p.job !== last.job || p.level !== last.level || p.weapon !== last.weapon || p.skill_profile !== last.skill_profile ||
        p.equipment !== last.equipment || p.exp === undefined || !p.policy || p.phase === "paused" ||
        (p.policy === "free" ? p.mode !== "party" : p.mode !== "coordinated" || !p.scope ||
          p.participant_count !== count || p.positioning === undefined) ||
        (p.policy === "experience" && !p.zone)) continue;
    if (!i || segments[i - 1] === undefined || p.seq !== a.seq + 1 || p.gap || p.ts_ms <= a.ts_ms ||
        p.elapsed_ms <= a.elapsed_ms || p.elapsed_ms - a.elapsed_ms > 2500 ||
        Math.abs((p.ts_ms - a.ts_ms) - (p.elapsed_ms - a.elapsed_ms)) >= 1000 ||
        p.exp < a.exp! || p.policy !== a.policy || p.scope !== a.scope || p.zone !== a.zone) {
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
  return { name: member.name, points, last, at, segments, transfers };
}
export type Track = NonNullable<ReturnType<typeof track>>;

// Join *boundaries*, not averaged rates or prorated EXP. One client can have
// extra observations inside a continuous interval, but both ends must match.
export function measure(tracks: Track[], report: Report, sinceMs?: number) {
  const { policy } = report;
  // Union of observation spans. Include long outages within a policy, not the
  // time a different policy ran. Only the intersection may earn experience.
  const spans = new Map<number, number>();
  const zones = tracks.map(t => t.points.findLast(p => t.at.has(p.ts_ms) && p.policy === policy)?.zone);
  for (const t of tracks) {
    let start: number | undefined;
    for (const p of t.points) {
      if (sinceMs !== undefined && p.ts_ms < sinceMs) continue;
      if (p.policy && p.policy !== policy) start = undefined;
      if (p.policy !== policy) continue;
      start ??= p.ts_ms;
      spans.set(start, Math.max(spans.get(start) ?? start, p.ts_ms));
      start = p.ts_ms;
      if (!spans.has(start)) spans.set(start, start);
    }
  }
  let previous: number[] | undefined, end: number | undefined, scope: string | undefined;
  let possible = 0, coveredUntil = 0, continuousFrom = 0;
  for (const [time, until] of [...spans].sort(([a], [b]) => a - b)) {
    possible += Math.max(0, until - Math.max(coveredUntil, time));
    coveredUntil = Math.max(coveredUntil, until);
    const indexes = tracks.map(t => t.at.get(time) ?? -1);
    const points = tracks.map((t, j) => t.points[indexes[j]]);
    if (!points.every((p, j) => p?.policy === policy && p.scope === points[0].scope && p.zone === zones[j])) continue;
    const start = previous;
    previous = indexes;
    if (!start || !tracks.every((t, j) => t.segments[start[j]] === t.segments[indexes[j]])) continue;
    const from = tracks[0].points[start[0]].ts_ms;
    const dt = time - from;
    if (from !== end) continuousFrom = from;
    if (end === undefined && sinceMs !== undefined) report.handoffMs = from - sinceMs;
    if (end !== undefined && scope !== points[0].scope) report.handoffMs += from - end;
    scope = points[0].scope;
    end = time;
    report.coveredMs += dt;
    let settled = true;
    tracks.forEach(({ points, transfers }, j) => {
      const role = report.members[j];
      const gain = points[indexes[j]].exp! - points[start[j]].exp!;
      role.exp = (role.exp ?? 0) + gain;
      report.exp = (report.exp ?? 0) + gain;
      for (let i = start[j]; i < indexes[j]; i++) {
        const p = points[i], ms = points[i + 1].ts_ms - p.ts_ms;
        if (p.phase === "wait") role.waitMs += ms;
        if (p.rope) role.ropeMs += ms;
        if (p.positioning) { role.positioningMs += ms; settled = false; }
        if (p.platform) role.platform = p.platform;
        // No shared monster identity: a single complete viewpoint is a lower bound, not a team sum.
        if (p.mobs) report.peakVisible = Math.max(report.peakVisible ?? 0, p.mobs.reduce((n, row) => n + row[2], 0));
        const move = transfers.get(i + 1);
        if (move && points[move.start].ts_ms >= continuousFrom) {
          role.transfers++;
          role.transferMs += points[i + 1].ts_ms - points[move.start].ts_ms;
        }
      }
    });
    if (settled) report.settledMs += dt;
  }
  report.missingMs = Math.max(0, possible - report.coveredMs);
  if (report.coveredMs >= 60_000) report.perMinute = report.exp! * 60_000 / report.coveredMs;
}
