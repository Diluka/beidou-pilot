import type { Assist, HuntSample } from "../../hunt-analysis.ts";
import { continuous } from "../../hunt-statistics.ts";

// A submission, an engine dispatch and an observed change are three different facts.
// All keys below are local to one role and round. Never credit a caster for HP or EXP.
type Entry = { action: Assist; point: HuntSample; segment: number; result?: Assist; completed?: HuntSample };

function observations(samples: readonly HuntSample[]) {
  const seen = new Set<number>();
  const points: HuntSample[] = [];
  for (const p of samples) {
    if (p.end_reason) break;
    if (seen.has(p.seq)) continue;
    seen.add(p.seq);
    points.push(p);
  }
  return points;
}

function comparable(a: HuntSample, b: HuntSample) {
  return a.level !== undefined && a.level === b.level && continuous(a, b, b.elapsed_ms - a.elapsed_ms);
}

// Handing off a zone breaks the yield comparison, not the identity of an in-flight receipt.
// Keep this weaker continuity local to readbacks; it never contributes to a rate or total.
function receiptContinuous(a: HuntSample, b: HuntSample) {
  const dt = b.elapsed_ms - a.elapsed_ms;
  return !b.gap && b.seq === a.seq + 1 && dt > 0 && dt <= 2500 && b.ts_ms >= a.ts_ms &&
    Math.abs(b.ts_ms - a.ts_ms - dt) < 1000 && a.level !== undefined && a.level === b.level &&
    a.party_id === b.party_id && a.party_generation === b.party_generation && a.roster === b.roster;
}

// Use an enclosing window, not the nearest timestamp: the wall clock is rounded down.
// The receiver's own bag delta and status are context only, not an extra heal.
function receipt({ point, result, completed }: Entry, peers: Map<number, HuntSample[]>) {
  if (result?.rejected) return { reason: result.rejected };
  if (!result || result.status === "unknown") return { reason: "no_result" };
  if (!result.hunting_before || !result.hunting_after) return { reason: "receiver_activity_unverified" };
  const { target, target_session, target_scene, before_ms: from, after_ms: to } = result;
  const points = peers.get(target);
  if (!points || !points.length) return { reason: "receiver_not_selected" };
  const first = points[0];
  if (!target_session || !first.run.startsWith(`${target_session}:`) || first.scene_generation !== target_scene ||
      first.map_id !== point.map_id || !point.party_id || !point.roster || !result.target_party_generation) {
    return { reason: "identity_unverified" };
  }
  if (!from || !to || from >= to || !result.before_seq || !result.after_seq || result.after_seq <= result.before_seq) {
    return { reason: "no_fresh_reading" };
  }
  // Submission lies within its sample's wall-clock bin minus the monotonic delay.
  // A readback must be newer than the cast and at most one support TTL old at capture.
  const earliest = point.ts_ms - (point.elapsed_ms - result.elapsed_ms);
  if (!completed || from < earliest - 2500 || from > earliest + (point.wall_precision_ms ?? 0) ||
      to < earliest || to > completed.ts_ms + (completed.wall_precision_ms ?? 0) ||
      to < completed.ts_ms - 2500 - (completed.elapsed_ms - point.elapsed_ms)) return { reason: "clock_mismatch" };
  if (points.some((p, i) => i && p.ts_ms < points[i - 1].ts_ms)) return { reason: "receiver_clock_reset" };
  const start = points.findLastIndex(p => p.ts_ms + (p.wall_precision_ms ?? 0) <= from);
  const end = points.findIndex(p => p.ts_ms >= to);
  if (start < 0 || end <= start) return { reason: "outside_round" };
  const a = points[start], b = points[end];
  let bag: number | null = 0;
  for (let i = start; i <= end; i++) {
    const p = points[i], prev = points[i - 1];
    if (p.party_generation !== result.target_party_generation || p.party_id !== point.party_id || p.roster !== point.roster ||
        (i > start && !receiptContinuous(prev, p))) {
      return { reason: "receiver_gap" };
    }
    if (i > start) {
      if (prev.potions === undefined || p.potions === undefined) bag = null;
      else if (bag !== null) bag += Math.max(0, prev.potions - p.potions);
    }
  }
  return { reason: bag === null ? "bag_unknown" : bag > 0 ? "concurrent_inventory_drop" : null,
    fromSeq: a.seq, toSeq: b.seq, fromMs: a.ts_ms, toMs: b.ts_ms, inventoryDrop: bag,
    hpBefore: a.hp, hpAfter: b.hp, statsBefore: a.buff_stats, statsAfter: b.buff_stats };
}

function supportRow(entry: Entry, peers: Map<number, HuntSample[]>) {
  const { action: a, result: b, point } = entry;
  const fresh = b && b.status !== "unknown" && a.before_seq !== undefined && b.after_seq !== undefined &&
    b.after_seq > a.before_seq && a.before_ms !== undefined && b.after_ms !== undefined && b.after_ms > a.before_ms;
  const hpDelta = fresh && a.hp_before !== undefined && b.hp_after !== undefined ? b.hp_after - a.hp_before : null;
  return { cast: a.cast, elapsedMs: a.elapsed_ms, sampleSeq: point.seq, target: a.target, skill: a.skill, kind: a.kind,
    submitted: true, dispatched: b?.dispatched ?? a.dispatched ?? null, result: b?.rejected ? "rejected" : fresh ? b.status : "unknown",
    prediction: { mpCost: a.mp_cost ?? null, roomHp: a.kind === "restore_hp" ? a.missing_hp ?? null : null },
    readback: { fromMs: a.before_ms, toMs: b?.after_ms, hpBefore: a.hp_before, hpAfter: fresh ? b.hp_after : undefined, hpDelta },
    receiver: receipt(entry, peers), attributedHp: null, overflowHp: null, savedPotions: null };
}

function audit(points: HuntSample[], peers: Map<number, HuntSample[]>) {
  const stats = new Map<string, number>();
  const calls = new Map<string, Entry>();
  const casts = new Set<number>();
  let buffCoveredMs = 0, mpCoveredMs = 0, mpNet = 0, dropped = 0, unmatched = 0;
  let decisionCount = 0, missingIntervals = 0, instrumentedSamples = 0, receiptSegment = 0;
  const decisions = [];
  const returns = [];
  let lastGround: HuntSample | undefined;
  let leg: HuntSample | undefined;
  let returnCount = 0;
  for (const [i, p] of points.entries()) {
    const prev = points[i - 1], next = points[i + 1];
    if (prev && !receiptContinuous(prev, p)) receiptSegment++;
    if (p.max_hp !== undefined || p.verdict || p.assists) instrumentedSamples++;
    if (prev && comparable(prev, p)) {
      const dt = p.elapsed_ms - prev.elapsed_ms;
      if (prev.mp !== undefined && p.mp !== undefined && prev.max_mp !== undefined && prev.max_mp === p.max_mp) {
        mpCoveredMs += dt;
        mpNet += p.mp - prev.mp;
      }
      if (prev.buff_stats && p.buff_stats) {
        buffCoveredMs += dt;
        for (const key of prev.buff_stats) {
          if (p.buff_stats.includes(key)) stats.set(key, (stats.get(key) ?? 0) + dt);
        }
      }
    } else if (prev) {
      missingIntervals++;
      lastGround = leg = undefined;
    }
    // Pair non-overlapping observed A → B → A crossings. Not a planned route or a promise to return.
    if (p.platform && !p.rope) {
      if (lastGround && lastGround.platform !== p.platform) {
        if (leg && leg.platform === p.platform) {
          returns.push({ from: leg.platform, via: lastGround.platform, fromSeq: leg.seq, toSeq: p.seq,
            elapsedMs: p.elapsed_ms - leg.elapsed_ms });
          returnCount++;
          leg = undefined;
        } else leg = lastGround;
      }
      lastGround = p;
    } else if (p.x === undefined || p.y === undefined) lastGround = leg = undefined;
    const v = p.verdict;
    if (v) {
      decisionCount++;
      const sameOrder = p.order_version === v.version + (v.reason === "redistribute" || v.mode === "select" ? 1 : 0)
        && next?.order_version === p.order_version;
      const observed = next && comparable(p, next);
      decisions.push({ seq: p.seq, atMs: p.ts_ms, prediction: v, orderVersion: p.order_version, phase: p.phase,
        reason: !sameOrder ? "order_changed" : !observed ? "missing_interval" : null,
        observed: sameOrder && observed ? { dt: next.elapsed_ms - p.elapsed_ms, fromX: p.x, toX: next.x,
          fromPlatform: p.platform, toPlatform: next.platform, nextPhase: next.phase,
          exp: p.exp !== undefined && next.exp !== undefined && next.exp >= p.exp ? next.exp - p.exp : null,
          mpDelta: p.mp !== undefined && next.mp !== undefined ? next.mp - p.mp : null,
          inventoryDrop: p.potions !== undefined && next.potions !== undefined ? Math.max(0, p.potions - next.potions) : null } : null });
    }
    dropped += p.assist_dropped ?? 0;
    for (const action of p.assists ?? []) {
      const key = `${action.cast}:${action.target}`;
      const old = calls.get(key);
      if (action.status === "submitted") {
        if (!old) calls.set(key, { action, point: p, segment: receiptSegment });
        casts.add(action.cast);
      } else if (!old || old.segment !== receiptSegment || old.action.skill !== action.skill || old.action.kind !== action.kind ||
          old.action.elapsed_ms !== action.elapsed_ms || old.action.target_session !== action.target_session ||
          old.action.target_scene !== action.target_scene || old.action.target_party_generation !== action.target_party_generation ||
          old.action.before_seq !== action.before_seq || old.action.before_ms !== action.before_ms ||
          old.point.party_generation !== p.party_generation || old.point.party_id !== p.party_id || old.point.roster !== p.roster) {
        unmatched++;
      } else if (!old.result) {
        old.result = action;
        old.completed = p;
      }
    }
  }
  const entries = [...calls.values()];
  return { samples: points.length, instrumentedSamples, missingIntervals, mpNet: mpCoveredMs ? mpNet : null, mpCoveredMs,
    buffCoveredMs, buffs: Array.from(stats, ([stat, bothEndsMs]) => ({ stat, bothEndsMs })),
    returnCount, returns: returns.slice(-64), decisionCount, decisions: decisions.slice(-64),
    submittedCasts: casts.size, targetCount: calls.size,
    dropped, unmatched, assists: entries.slice(-64).map(row => supportRow(row, peers)),
    attribution: "仅对照相邻观察，不能按技能归因伤害、经验、恢复来源、溢出或节省药量" };
}

// One selected round per role; ambiguous receiver identities cannot be joined.
export function auditHunts(rounds: readonly (readonly HuntSample[])[]) {
  const inputs = rounds.map(observations);
  const peers = new Map<number, HuntSample[]>();
  for (const points of inputs) {
    const id = points[0]?.character_id;
    if (id) peers.set(id, peers.has(id) ? [] : points);
  }
  return inputs.map(points => audit(points, peers));
}
