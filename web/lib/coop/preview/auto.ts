import { createHash } from "node:crypto";
import type { Platform } from "../../fleet/protocol.ts";
import type { HuntPreview } from "./index.ts";
import { HOLD_MS, TRIAL_MS, IMPROVEMENT, improves, reliable, type Report, type Track } from "./windows.ts";

export type AutoInput = { platforms?: Record<string, Platform>; baseline?: Report; profile?: string };
export type AutoMember = {
  name: string; zone: string; exp: number; expMs: number; hpDown: number; hpMs: number; travelMs: number; waitMs: number;
};
export type AutoEvidence = { key: string; profile: string; changed: string[]; members: AutoMember[]; unsafe?: boolean };

type Choice = {
  actor: number; id: number; left: number; right: number; evidence: AutoMember; rate: number; changed: boolean;
};

// Weighted interval scheduling, one bit per actor. At most 6 × 32 observations
// and 64 masks. Two views of a cell are alternatives, never two resources.
function match(choices: Choice[], count: number) {
  type Match = { rate: number; changes: number; helpedMs: number; choices: Choice[] };
  const rows: Map<number, Match>[] = [new Map([[0, { rate: 0, changes: 0, helpedMs: 0, choices: [] }]])];
  choices.sort((a, b) => a.id - b.id || a.right - b.right || a.left - b.left || a.actor - b.actor);
  for (const [i, c] of choices.entries()) {
    const next = new Map(rows[i]);
    let before = i;
    while (before && choices[before - 1].id === c.id && choices[before - 1].right >= c.left) before--;
    const bit = 1 << c.actor;
    for (const [mask, prev] of rows[before]) {
      if (mask & bit) continue;
      const old = next.get(mask | bit);
      const rate = prev.rate + c.rate, changes = prev.changes + Number(c.changed);
      const helpedMs = prev.helpedMs + (c.changed ? c.evidence.waitMs : 0);
      if (!old || rate > old.rate || (rate === old.rate && (changes < old.changes ||
          (changes === old.changes && helpedMs > old.helpedMs)))) {
        next.set(mask | bit, { rate, changes, helpedMs, choices: [...prev.choices, c] });
      }
    }
    rows.push(next);
  }
  return rows.at(-1)!.get((1 << count) - 1);
}

export function autoPlan(result: HuntPreview, tracks: Track[], input: AutoInput, version: string,
  age: number, trial: boolean): HuntPreview {
  const active = result.recommended === "experience";
  const current = result.reports.find(r => r.policy === result.recommended)!;
  const hold = (reason: string): HuntPreview => trial && age >= TRIAL_MS
    ? { ...result, decision: "rollback", recommended: "fixed", reason: `试行到期：${reason}` }
    : { ...result, reason };
  const unsafe = (reason: string): HuntPreview => active
    ? { ...result, decision: "rollback", recommended: "fixed", reason,
        auto: { key: "", profile: "", changed: [], members: [], unsafe: true } }
    : hold(reason);

  const roles = [...tracks].sort((a, b) => a.name.localeCompare(b.name));
  const profiles = [], choices: Choice[] = [];
  for (const [actor, t] of roles.entries()) {
    const { name, last, points } = t;
    const issued = active ? input.platforms?.[name] : undefined;
    if (active && (issued?.terrain_version !== version || issued.platforms !== last.zone)) {
      return hold(`${name} 尚未确认当前责任区`);
    }
    if (last.hp_margin === undefined) return hold(`${name} 缺少本端生命余量`);
    if (last.hp_margin <= 0) return unsafe(`${name} 已到请求的生命下限`);
    const sample = points.findLastIndex(p => p.heat);
    const heat = points[sample]?.heat;
    if (!heat || t.segments[sample] !== t.segments.at(-1) ||
        last.elapsed_ms - heat.to_ms > 10_000 || heat.other_players === "incomplete") {
      return hold(`${name} 等待同轮、同条件的新鲜热力`);
    }
    profiles.push([name, last.map_id, version, last.scene_generation, last.party_generation, last.roster,
      last.job, last.level, last.weapon, last.equipment, last.skill_profile, heat.other_players, heat.party_relation, heat.exp_sharing]);
    const geometry = points.findLast(p => p.terrain_version === version && p.platforms?.length && p.edges);
    if (!geometry?.platforms || !geometry.edges || !last.platform || last.rope || last.positioning ||
        !geometry.platforms.some(([id]) => id === last.platform)) return hold(`${name} 等待地形、接地和本端到位确认`);
    const costs = new Map<string, number>();
    for (const [end, { start, from, to }] of t.transfers) {
      if (last.elapsed_ms - points[start].elapsed_ms <= TRIAL_MS && geometry.edges.some(([a, b]) => a === from && b === to)) {
        costs.set(`${from}:${to}`, points[end].elapsed_ms - points[start].elapsed_ms);
      }
    }
    const role = current.members.find(m => m.name === name)!;
    const options: Choice[] = [];
    for (const [id, left, end, expMs, exp, hpMs, hpDown, , , lastExp, lastHp, lastMob, recentMs, recentCount] of heat.cells) {
      const right = end - 1, zone = `${id}:${left}:${right}`, changed = issued?.platforms !== zone;
      if (!geometry.platforms.some(([pid, lo, hi]) => pid === id && left >= lo && right <= hi)) continue;
      if (hpMs < 10_000 || last.elapsed_ms - lastHp > TRIAL_MS) continue;
      if (hpDown * 5000 >= last.hp_margin * hpMs) {
        if (!changed) return unsafe(`${name} 当前责任格的 5 秒 HP 下降估计已达生命余量`);
        continue;
      }
      if (expMs < 10_000 || last.elapsed_ms - lastExp > TRIAL_MS) continue;
      // Density only vetoes a new, empty or unobserved destination. A temporary
      // clearing does not evict its owner or count as an EXP loss.
      const hot = recentMs >= 5000 && recentCount > 0 && last.elapsed_ms - lastMob <= 10_000;
      if (changed && !hot) continue;
      const travelMs = last.platform === id ? 0 : (costs.get(`${last.platform}:${id}`) ?? Infinity) +
        (costs.get(`${id}:${last.platform}`) ?? Infinity);
      if (!Number.isFinite(travelMs)) continue;
      const evidence = { name, zone, exp, expMs, hpDown, hpMs, travelMs, waitMs: role.waitMs };
      // Compare each actor only with their own evidence. The common report
      // already charges waiting; do not deduct it again from the candidate.
      const measured = (role.exp ?? 0) / current.coveredMs;
      // Do not switch back and forth between two productive cells when both
      // historic rates beat the same actual report. A cooled cell or a role
      // waiting for a whole heat bucket can fall back to its actual progress.
      const rate = changed ? exp / expMs * HOLD_MS / (HOLD_MS + travelMs)
        : hot && role.waitMs < 30_000 ? Math.max(measured, exp / expMs) : measured;
      if (!active && rate * 100 < measured * (100 - IMPROVEMENT * 100)) continue;
      options.push({ actor, id, left, right, evidence, rate, changed });
    }
    const staying = options.find(c => !c.changed);
    if (active && !staying) return hold(`${name} 当前责任格缺少有效实收或承压覆盖`);
    for (const c of options) {
      if (!staying || !c.changed || (!trial && c.rate > staying.rate && c.rate * 100 >= staying.rate * (100 + IMPROVEMENT * 100))) {
        choices.push(c);
      }
    }
  }
  const profile = createHash("sha256").update(JSON.stringify(profiles)).digest("hex");
  if (active && input.profile && profile !== input.profile) return unsafe("角色画像、玩家在场或共享条件已改变，重新观察");
  if (age < HOLD_MS || !reliable(current)) return hold("等待当前方案保持并共同到位 60 秒，覆盖至少 80%");
  const best = match(choices, roles.length);
  if (!best) return hold("无法为全员找到互不重叠、安全可达、有本人实收和承压覆盖的活跃格，保留原分工");
  const members = best.choices.sort((a, b) => a.actor - b.actor).map(c => c.evidence);
  const key = JSON.stringify(members.map(m => [m.name, m.zone]));
  const changed = best.choices.filter(c => c.changed).map(c => c.evidence.name);
  result.auto = { key, profile, changed, members };
  result.platforms = Object.fromEntries(members.map(m => [m.name, { terrain_version: version, platforms: m.zone }]));
  if (trial) {
    const baseline = input.baseline;
    if (!baseline || !input.profile || !reliable(baseline)) return hold("试行缺少同条件的实测基线");
    const stalled = current.members.find(m => m.exp === 0 && baseline.members.some(b => b.name === m.name && b.exp));
    if (stalled || !improves(current, baseline)) {
      return { ...result, decision: "rollback", recommended: baseline.policy,
        reason: stalled ? `${stalled.name} 原有实收在试行中停滞，退回原方案` : "计入交接、等待与入区后实收改善不足 10%，退回原方案" };
    }
    return { ...result, decision: "adopt", reason: "共同实收改善至少 10%，原有进展未中断，采纳分工" };
  }
  if (active && !changed.length) {
    return { ...result, decision: "adopt", reason: "暂无值得换区的同条件实收改善，保持现有责任格" };
  }
  return { ...result, decision: "trial", recommended: "experience",
    reason: active ? `${changed.join("、")} 有实收更高的活跃格，扣除往返后局部重分，限时试行 120 秒`
      : "按各端可达、承压和站位实收错开活跃格，团队收益待验证，限时试行 120 秒" };
}
