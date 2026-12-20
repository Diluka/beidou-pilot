import type { HuntReport, HuntSample, ObservedMetric } from "./hunt-analysis.ts";

function metric(): ObservedMetric {
  return { value: null, coveredMs: 0, perMinute: null };
}

function observe(target: ObservedMetric, dt: number, delta: number | undefined) {
  if (delta === undefined) return;
  target.value = (target.value ?? 0) + delta;
  target.coveredMs += dt;
  if (target.coveredMs >= 60_000) target.perMinute = target.value * 60_000 / target.coveredMs;
}

function gain(before?: number, after?: number) {
  if (before !== undefined && after !== undefined && after >= before) return after - before;
}

function consumption(before?: number, after?: number) {
  if (before !== undefined && after !== undefined) return Math.max(0, before - after);
}

export function continuous(a: HuntSample, b: HuntSample, dt: number) {
  return !b.gap && b.seq === a.seq + 1 && dt > 0 && dt <= 2500 && b.ts_ms >= a.ts_ms
    && a.mode === b.mode && a.party_id === b.party_id && a.party_generation === b.party_generation
    && a.scope === b.scope && a.job === b.job && a.weapon === b.weapon
    && a.terrain_version === b.terrain_version && a.equipment === b.equipment && a.skill_profile === b.skill_profile
    && a.policy === b.policy && a.roster === b.roster && a.zone === b.zone && a.participant_count === b.participant_count;
}

// Input is a nonempty log window from a single run, in recording order.
export function summarizeHunt(samples: readonly HuntSample[], nowMs: number): HuntReport {
  const seen = new Set<number>();
  const points: HuntSample[] = [];
  let end: HuntSample | undefined;
  for (const sample of samples) {
    if (seen.has(sample.seq)) continue;
    if (sample.end_reason !== undefined) {
      end = sample;
      break;
    }
    seen.add(sample.seq);
    points.push(sample);
  }

  const first = samples[0];
  const last = points.at(-1) ?? first;
  const age = nowMs - last.ts_ms;
  const report: HuntReport = {
    id: first.run, characterId: first.character_id, mapId: first.map_id,
    job: last.job ?? null, level: last.level ?? null, weapon: last.weapon ?? null, skills: [],
    startMs: first.ts_ms, lastMs: end?.ts_ms ?? last.ts_ms, samples: points.length, partial: first.seq > 1,
    status: end ? "ended" : age >= 0 && age <= 5000 ? "recent" : "stale", endReason: end?.end_reason ?? null,
    lastPhase: last.phase ?? "unknown", lastMode: last.mode ?? "unknown",
    durationMs: 0, coveredMs: 0, gaps: 0, gapMs: 0, ropeMs: 0, mobSamples: 0,
    phases: { fight: 0, travel: 0, wait: 0, paused: 0, unknown: 0 },
    modes: {
      solo: { durationMs: 0, exp: metric() }, party: { durationMs: 0, exp: metric() },
      coordinated: { durationMs: 0, exp: metric() }, unknown: { durationMs: 0, exp: metric() },
    },
    exp: metric(), mesos: metric(), rewards: metric(), rewardExp: metric(),
    attacks: metric(), ammo: metric(), potions: metric(),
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
    if (point.skill !== undefined) skills.add(point.skill);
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
    const exp = connected && prev.level !== undefined && prev.level === point.level
      ? gain(prev.exp, point.exp) : undefined;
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
