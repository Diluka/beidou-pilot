import type { HuntAttack, HuntReport, HuntSample, ObservedMetric } from "./hunt-analysis.ts";
import type { CombatReport, CombatTotals } from "./hunt-team.ts";

export function metric(): ObservedMetric {
  return { value: null, coveredMs: 0, perMinute: null };
}

export function observe(target: ObservedMetric, dt: number, delta: number | undefined) {
  if (delta === undefined || !Number.isFinite(delta)) return;
  target.value = (target.value ?? 0) + delta;
  target.coveredMs += dt;
  if (target.coveredMs >= 60_000) target.perMinute = target.value * 60_000 / target.coveredMs;
}

function gain(before?: number, after?: number) {
  if (before !== undefined && after !== undefined && after >= before) return after - before;
}

export function experience(prev: HuntSample, point: HuntSample) {
  if (prev.level !== undefined && prev.level === point.level) return gain(prev.exp, point.exp);
}

export function consumption(before?: number, after?: number) {
  if (before !== undefined && after !== undefined) return Math.max(0, before - after);
}

export function continuous(a: HuntSample, b: HuntSample, dt: number) {
  return !b.gap && b.seq === a.seq + 1 && dt > 0 && dt <= 2500 && b.ts_ms >= a.ts_ms
    && a.run === b.run && a.character_id === b.character_id && a.map_id === b.map_id && a.scene_generation === b.scene_generation
    && a.channel === b.channel && a.party_members?.join() === b.party_members?.join()
    && a.mode === b.mode && a.party_id === b.party_id && a.party_generation === b.party_generation
    && a.scope === b.scope && a.job === b.job && a.weapon === b.weapon
    && a.terrain_version === b.terrain_version && a.equipment === b.equipment && a.skill_profile === b.skill_profile
    && a.policy === b.policy && a.roster === b.roster && a.zone === b.zone && a.participant_count === b.participant_count;
}

export type HuntWindow = { start: number; end: number };

export function combatContinuous(a: HuntSample, b: HuntSample): boolean {
  if (!a.combat || !b.combat || a.combat.last_seq !== b.combat.after_seq || a.phase === "paused" || b.phase === "paused" ||
      !continuous(a, b, b.elapsed_ms - a.elapsed_ms)) return false;
  const dt = b.combat.at_ms - a.combat.at_ms;
  return dt > 0 && dt <= 2500 && (!b.combat.events.length || b.combat.events[0][1] >= a.combat.at_ms);
}

// Sequence continuity proves the entire interval was observed, even when no attacks occurred.
export function combatTrack(samples: readonly HuntSample[]) {
  const windows: HuntWindow[] = [];
  const events: { attack: HuntAttack; afterMs: number }[] = [];
  let previous: HuntSample | undefined;
  let lastSeq = 0;
  for (const point of samples) {
    if (point.end_reason) break;
    const a = previous;
    if (a && point.seq <= a.seq) continue;
    previous = point;
    const b = point.combat;
    if (!b) continue;
    const replay = b.after_seq < lastSeq;
    lastSeq = Math.max(lastSeq, b.last_seq);
    if (!a || replay || !combatContinuous(a, point)) continue;
    const start = a.combat!.at_ms, end = b.at_ms;
    const last = windows.at(-1);
    if (last && start < last.end) continue;
    if (last?.end === start) last.end = end;
    else windows.push({ start, end });
    for (const attack of b.events) events.push({ attack, afterMs: start });
  }
  return { windows, events };
}

function totals(): CombatTotals {
  return { attempts: 0, effective: 0, empty: 0, allMiss: 0, unknown: 0, hits: 0, misses: 0, unknownSegments: 0,
    damage: 0, dph: null, hitRate: null, effectiveRate: null };
}

export function summarizeCombat({ windows, events }: ReturnType<typeof combatTrack>): CombatReport {
  const coveredMs = windows.reduce((sum, w) => sum + (w.end - w.start), 0);
  const report: CombatReport = { ...totals(), coveredMs, dps: null, skills: [] };
  const skills = new Map<number, CombatReport["skills"][number]>();
  let i = 0;
  for (const { attack, afterMs } of events) {
    const [, time, skillId, damage, hits, misses, targets, unknown] = attack;
    // (start, end]: a new sequence tied with its own baseline belongs just after it.
    while (i < windows.length && (time > windows[i].end || afterMs >= windows[i].end)) i++;
    if (i === windows.length) break;
    if (time <= windows[i].start && afterMs < windows[i].start) continue;
    let skill = skills.get(skillId);
    if (!skill) {
      skill = { ...totals(), skillId };
      skills.set(skillId, skill);
    }
    for (const row of [report, skill]) {
      row.attempts++;
      row.damage += damage;
      row.hits += hits;
      row.misses += misses;
      row.unknownSegments += unknown;
      if (hits) row.effective++;
      else if (targets === 0) row.empty++;
      else if (targets === -1 || unknown) row.unknown++;
      else row.allMiss++;
    }
  }
  report.skills = [...skills.values()];
  for (const row of [report, ...report.skills]) {
    const known = row.attempts - row.unknown;
    if (known) row.effectiveRate = row.effective / known;
    if (row.hits + row.misses) row.hitRate = row.hits / (row.hits + row.misses);
    if (row.hits) row.dph = row.damage / row.hits;
  }
  if (coveredMs && (report.hits || !report.unknown)) report.dps = report.damage * 1000 / coveredMs;
  return report;
}

// An aligned comparison may concatenate multiple runs, each with its own sequence.
export function huntPoints(samples: readonly HuntSample[], comparison?: { windows: HuntWindow[]; origin?: number }) {
  const seen = new Set<number>();
  const points: HuntSample[] = [];
  let end: HuntSample | undefined;
  let windowIndex = 0;
  for (const sample of samples) {
    if (comparison && sample.run !== points.at(-1)?.run) seen.clear();
    if (seen.has(sample.seq)) continue;
    if (sample.end_reason !== undefined) {
      end = sample;
      break;
    }
    seen.add(sample.seq);
    if (!comparison) points.push(sample);
    else if (sample.combat) {
      // Counter deltas need both observations in one common window. Never prorate a boundary gain.
      const time = sample.combat.at_ms;
      const { windows } = comparison;
      while (windowIndex < windows.length && time > windows[windowIndex].end) windowIndex++;
      const window = windows[windowIndex];
      if (!window || time < window.start) continue;
      const previous = points.at(-1);
      points.push({ ...sample, elapsed_ms: time - (comparison.origin ?? windows[0].start),
        gap: sample.gap || (previous && previous.combat!.at_ms < window.start) });
    }
  }

  return { points, end };
}

export function summarizeHunt(samples: readonly HuntSample[], nowMs: number,
  comparison?: ReturnType<typeof combatTrack> & { origin?: number }): HuntReport {
  const { points, end } = huntPoints(samples, comparison);
  const first = points[0] ?? samples[0];
  const last = points.at(-1) ?? first;
  const age = nowMs - last.ts_ms;
  const report: HuntReport = {
    id: first.run, characterId: first.character_id, mapId: first.map_id,
    job: last.job ?? null, level: last.level ?? null, weapon: last.weapon ?? null, skills: [],
    startMs: comparison?.windows[0].start ?? first.ts_ms, lastMs: comparison?.windows.at(-1)?.end ?? end?.ts_ms ?? last.ts_ms,
    samples: points.length, partial: first.seq > 1, combat: summarizeCombat(comparison ?? combatTrack(points)),
    status: end ? "ended" : age >= 0 && age <= 5000 ? "recent" : "stale", endReason: end?.end_reason ?? null,
    lastPhase: last.phase ?? "unknown", lastMode: last.mode ?? "unknown",
    durationMs: 0, coveredMs: 0, gaps: 0, gapMs: 0, ropeMs: 0, mobSamples: 0,
    phases: { fight: 0, travel: 0, wait: 0, paused: 0, unknown: 0 },
    modes: {
      solo: { durationMs: 0, exp: metric() }, party: { durationMs: 0, exp: metric() },
      coordinated: { durationMs: 0, exp: metric() }, unknown: { durationMs: 0, exp: metric() },
    },
    exp: metric(), mesos: metric(), rewards: metric(), rewardExp: metric(),
    attacks: metric(), hp: metric(), mp: metric(), ammo: metric(), potions: metric(),
    platforms: [], monsters: [], transfers: [], track: [], trend: [],
  };
  const skills = new Set<number>();
  const platforms = new Map<number, HuntReport["platforms"][number]>();
  const visible = new Map<number, number>();
  let platformSamples = 0;
  const monsters = new Map<number, { total: number; peak: number }>();
  const transfers = new Map<string, HuntReport["transfers"][number]>();
  function platform(id: number) {
    let row = platforms.get(id);
    if (!row) {
      row = { id, left: null, right: null, y: null, spawns: null, dwellMs: 0, avgVisible: null, exp: metric() };
      platforms.set(id, row);
    }
    return row;
  }

  let departure: { from: number; at: number } | undefined;
  const stride = Math.max(1, Math.ceil((points.length - 1) / 179));
  let trendGap = false;
  for (const [i, point] of points.entries()) {
    if (point.map_name) report.mapName = point.map_name;
    if (point.skill !== undefined) {
      skills.add(point.skill);
      if (point.skill_name && skills.size <= 32) (report.skillNames ??= {})[point.skill] = point.skill_name;
    }
    for (const [id, left, right, y, spawns] of point.platforms ?? []) {
      Object.assign(platform(id), { left, right, y, spawns });
    }
    if (point.mobs) {
      // An empty list is a real zero. If nothing can be located (e.g. terrain
      // unavailable), use the counts for templates but not for platform density.
      report.mobSamples++;
      if (!point.mobs.length || point.mobs.some(([id]) => id !== 0)) platformSamples++;
      const counts = new Map<number, number>();
      for (const [id, template, count] of point.mobs) {
        counts.set(template, (counts.get(template) ?? 0) + count);
        if (id !== 0) {
          platform(id);
          visible.set(id, (visible.get(id) ?? 0) + count);
        }
      }
      for (const [template, count] of counts) {
        const row = monsters.get(template) ?? { total: 0, peak: 0 };
        row.total += count;
        row.peak = Math.max(row.peak, count);
        monsters.set(template, row);
      }
    }

    const prev = points[i - 1];
    const dt = prev ? Math.max(0, point.elapsed_ms - prev.elapsed_ms) : 0;
    const connected = prev && continuous(prev, point, dt);
    const ground = point.rope ? undefined : point.platform;
    const exp = connected ? experience(prev, point) : undefined;
    report.durationMs += dt;
    if (connected) {
      report.coveredMs += dt;
      report.phases[prev.phase ?? "unknown"] += dt;
      if (prev.rope) report.ropeMs += dt;
      const mode = report.modes[prev.mode ?? "unknown"];
      mode.durationMs += dt;
      observe(mode.exp, dt, exp);
      observe(report.exp, dt, exp);
      if (prev.mesos !== undefined && point.mesos !== undefined) {
        observe(report.mesos, dt, point.mesos - prev.mesos);
      }
      observe(report.rewards, dt, gain(prev.reward_seq, point.reward_seq));
      observe(report.rewardExp, dt, gain(prev.reward_exp, point.reward_exp));
      if (prev.combat_task !== undefined && prev.combat_task === point.combat_task) {
        observe(report.attacks, dt, gain(prev.attacks, point.attacks));
      }
      observe(report.ammo, dt, consumption(prev.ammo, point.ammo));
      observe(report.potions, dt, consumption(prev.potions, point.potions));
      if (prev.max_hp !== undefined && prev.max_hp === point.max_hp) {
        observe(report.hp, dt, consumption(prev.hp, point.hp));
      }
      if (prev.max_mp !== undefined && prev.max_mp === point.max_mp) {
        observe(report.mp, dt, consumption(prev.mp, point.mp));
      }
      if (ground && !prev.rope && ground === prev.platform) {
        const row = platform(ground);
        row.dwellMs += dt;
        observe(row.exp, dt, exp);
      }
    } else if (prev) {
      report.gaps++;
      report.gapMs += dt;
      departure = undefined;
    }

    const { x, y, elapsed_ms: elapsedMs } = point;
    if (x !== undefined && y !== undefined) {
      report.track.push({ x, y, elapsedMs, breakBefore: !connected || prev.x === undefined || prev.y === undefined });
    } else if (!ground) {
      departure = undefined;
    }
    // Measure from the last grounded observation, including any airborne samples.
    if (ground) {
      platform(ground);
      if (departure && departure.from !== ground) {
        const key = `${departure.from}:${ground}`;
        const row = transfers.get(key) ?? { from: departure.from, to: ground, count: 0, elapsedMs: 0 };
        row.count++;
        row.elapsedMs += elapsedMs - departure.at;
        transfers.set(key, row);
      }
      departure = { from: ground, at: elapsedMs };
    }

    // A sparse trend must not draw through a gap hidden between retained points.
    if (prev && exp === undefined) trendGap = true;
    if (i % stride === 0 || point === last) {
      const baseline = point.exp === undefined || point.level === undefined ? null : 0;
      report.trend.push({ elapsedMs, exp: trendGap ? null : report.exp.value ?? baseline });
      trendGap = false;
    }
  }

  report.skills = [...skills].slice(0, 32);
  report.track = report.track.slice(-180);
  if (report.track.length) report.track[0].breakBefore = true;
  report.platforms = [...platforms.values()].sort((a, b) => b.dwellMs - a.dwellMs || a.id - b.id).slice(0, 256);
  if (report.mobSamples) {
    if (platformSamples) {
      for (const row of report.platforms) row.avgVisible = (visible.get(row.id) ?? 0) / platformSamples;
    }
    report.monsters = [...monsters].map(([templateId, { total, peak }]) => ({
      templateId, avgVisible: total / report.mobSamples, peak,
    })).sort((a, b) => b.avgVisible - a.avgVisible || a.templateId - b.templateId).slice(0, 32);
  }
  report.transfers = [...transfers.values()].sort((a, b) => b.count - a.count).slice(0, 32);
  return report;
}
