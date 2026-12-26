import { createHash } from "node:crypto";
import type { Platform } from "../../fleet/protocol.ts";
import type { HuntHeatCell } from "../../hunt-analysis.ts";
import type { HuntPreview } from "./index.ts";
import { HOLD_MS, TRIAL_MS, IMPROVEMENT, improves, reliable, type Report, type Track } from "./windows.ts";

export type AutoInput = { advisory?: true; platforms?: Record<string, Platform>; baseline?: Report; adopted?: Report; profile?: string };
export type AutoMember = {
  name: string; zone: string; exp: number; expMs: number; hpDown: number; hpMs: number; travelMs: number | null; waitMs: number;
  prior?: boolean; anchor?: string;
};
export type AutoEvidence = {
  key: string; profile: string; changed: string[]; members: AutoMember[]; unsafe?: boolean; declined?: boolean;
};

type Choice = {
  actor: number; id: number; left: number; right: number; evidence: AutoMember & { travelMs: number }; rate: number; changed: boolean;
  lo: number; hi: number; cells: Station[]; anchorRate: number;
};

function dangerous(hpMs: number, hpDown: number, margin: number) {
  return hpDown * 5000 >= margin * hpMs;
}

function observation(row: HuntHeatCell) {
  const [id, left, end, expMs, exp, hpMs, hpDown, , , lastExp, lastHp, lastMob, recentMs, recentCount] = row;
  const right = end - 1;
  return { id, left, right, zone: `${id}:${left}:${right}`, expMs, exp, hpMs, hpDown, lastExp, lastHp,
    lastMob, recentMs, recentCount };
}

type Station = ReturnType<typeof observation> & { prior: boolean; hot: boolean; cleared: boolean };

// A heat cell locates a promising anchor; it is not the patrol width. Only
// observed standing intervals inside the final territory contribute to rates.
function coverage(cells: Station[], id: number, lo: number, hi: number) {
  const area = { zone: `${id}:${lo}:${hi}`, exp: 0, expMs: 0, hpDown: 0, hpMs: 0, prior: false };
  for (const c of cells) {
    if (c.id !== id || c.left < lo || c.right > hi) continue;
    area.exp += c.exp;
    area.expMs += c.expMs;
    area.hpDown += c.hpDown;
    area.hpMs += c.hpMs;
    area.prior ||= c.prior;
  }
  return area;
}

export function currentRisk(tracks: Track[], input: AutoInput, nowMs: number) {
  for (const { name, last, live, heat, at } of tracks) {
    const area = input.platforms?.[name];
    if (!area || live === false || last.hp_margin === undefined || !at.has(last.ts_ms) ||
        last.ts_ms > nowMs || nowMs - last.ts_ms > 5000 || last.policy !== "experience" ||
        area.terrain_version !== last.terrain_version || area.platforms !== last.zone) continue;
    if (last.hp_margin <= 0) return `${name} 已到请求的生命下限`;
    const [platform, lo, hi] = area.platforms.split(":").map(Number);
    for (const row of heat?.cells ?? []) {
      const { id, left, right, hpMs, hpDown, lastHp } = observation(row);
      if (id === platform && left <= hi && right >= lo && hpMs >= 10_000 && last.elapsed_ms - lastHp <= TRIAL_MS &&
          dangerous(hpMs, hpDown, last.hp_margin)) return `${name} 当前分配范围的 5 秒 HP 下降估计已达生命余量`;
    }
  }
}

// Weighted interval scheduling, one bit per actor. At most 6 × 32 observations
// and 64 masks. Two views of a cell are alternatives, never two resources.
function match(choices: Choice[], count: number) {
  type Match = { rate: number; changes: number; helpedMs: number; anchorRate: number; choices: Choice[] };
  const rows: Map<number, Match>[] = [new Map([[0, { rate: 0, changes: 0, helpedMs: 0, anchorRate: 0, choices: [] }]])];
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
      const anchorRate = prev.anchorRate + c.anchorRate;
      if (!old || rate > old.rate || (rate === old.rate && (changes < old.changes ||
          (changes === old.changes && (helpedMs > old.helpedMs || (helpedMs === old.helpedMs && anchorRate > old.anchorRate)))))) {
        next.set(mask | bit, { rate, changes, helpedMs, anchorRate, choices: [...prev.choices, c] });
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
  const retained: AutoMember[] = [];
  const missing = new Set<string>();
  for (const [actor, t] of roles.entries()) {
    const { name, last, points, heat } = t;
    const issued = active ? input.platforms?.[name] : undefined;
    if (active && (issued?.terrain_version !== version || issued.platforms !== last.zone)) {
      return hold(`${name} 尚未确认当前分配`);
    }
    if (last.hp_margin === undefined) return hold(`${name} 缺少本端生命余量`);
    if (last.hp_margin <= 0) return unsafe(`${name} 已到请求的生命下限`);
    if (!heat || heat.other_players === "incomplete") {
      return hold(`${name} 等待同轮、同条件的新鲜热力`);
    }
    profiles.push([name, last.map_id, version, last.scene_generation, last.party_generation, last.roster,
      last.job, last.level, last.weapon, last.equipment, last.skill_profile, heat.other_players, heat.party_relation, heat.exp_sharing]);
    const geometry = points.findLast(p => p.terrain_version === version && p.platforms?.length && p.edges);
    if (!geometry?.platforms || !geometry.edges || !last.platform || last.rope || last.positioning ||
        !geometry.platforms.some(([id]) => id === last.platform)) return hold(`${name} 等待地形、接地和分配确认`);
    const costs = new Map<string, number>();
    for (const [end, { start, from, to }] of t.transfers) {
      if (last.elapsed_ms - points[start].elapsed_ms <= TRIAL_MS && geometry.edges.some(([a, b]) => a === from && b === to)) {
        costs.set(`${from}:${to}`, points[end].elapsed_ms - points[start].elapsed_ms);
      }
    }
    const roundTrip = (id: number) => last.platform === id ? 0 : (costs.get(`${last.platform}:${id}`) ?? Infinity) +
      (costs.get(`${id}:${last.platform}`) ?? Infinity);
    const role = current.members.find(m => m.name === name)!;
    // Signing a new zone resets the local heat accumulator. Without the last
    // comparable standing observation a settled actor could never volunteer
    // for a neighbouring cell again. Do not add overlapping publications.
    const prior = new Map<string, ReturnType<typeof observation>>();
    if (active && !trial) {
      for (let i = t.publication - 1; i >= 0; i--) {
        const p = points[i];
        if (p.ts_ms < t.profileSince || last.elapsed_ms - p.elapsed_ms > TRIAL_MS) break;
        if (!p.heat || !p.scope || p.scope === last.scope || !t.segments[i]) continue;
        for (const row of p.heat.cells) {
          const cell = observation(row);
          if (!prior.has(cell.zone) && (cell.expMs || cell.hpMs)) prior.set(cell.zone, cell);
        }
      }
    }
    const options: Choice[] = [], cells: Station[] = [], hazards = [];
    const [currentId, currentLo, currentHi] = issued?.platforms.split(":").map(Number) ?? [];
    const inside = (c: ReturnType<typeof observation>) => c.id === currentId && c.left >= currentLo && c.right <= currentHi;
    const measured = current.coveredMs ? (role.exp ?? 0) / current.coveredMs : 0;
    for (const row of heat.cells) {
      const cell = observation(row);
      const { id, left, right, zone, lastMob, recentMs, recentCount } = cell;
      if (!geometry.platforms.some(([pid, lo, hi]) => pid === id && left >= lo && right <= hi)) continue;
      const history = !inside(cell) && !cell.expMs && !cell.hpMs ? prior.get(zone) : undefined;
      const { expMs, hpMs, hpDown, lastExp, lastHp } = history ?? cell;
      if (hpMs < 10_000 || last.elapsed_ms - lastHp > TRIAL_MS) continue;
      if (dangerous(hpMs, hpDown, last.hp_margin)) { hazards.push(cell); continue; }
      if (expMs < 10_000 || last.elapsed_ms - lastExp > TRIAL_MS) continue;
      const observed = recentMs >= 5000 && last.elapsed_ms - lastMob <= 10_000;
      cells.push({ ...(history ?? cell), prior: !!history, hot: observed && recentCount > 0, cleared: observed && recentCount === 0 });
    }
    const cleared = cells.filter(inside).every(c => c.cleared);
    for (const anchor of cells) {
      const { id, left, right } = anchor;
      const changed = !inside(anchor);
      if (changed && !anchor.hot) continue;
      const platform = geometry.platforms.find(([pid]) => pid === id)!;
      let lo = changed ? platform[1] : currentLo, hi = changed ? platform[2] : currentHi;
      for (const hazard of hazards) {
        if (hazard.id !== id) continue;
        if (hazard.right < left) lo = Math.max(lo, hazard.right + 1);
        else if (hazard.left > right) hi = Math.min(hi, hazard.left - 1);
        else { lo = 1; hi = 0; break; }
      }
      if (lo > hi || (last.platform === id && last.x !== undefined && (last.x < lo || last.x > hi) && changed)) continue;
      const travelMs = roundTrip(id);
      if (!Number.isFinite(travelMs)) continue;
      const evidence = { name, anchor: anchor.zone, travelMs, waitMs: role.waitMs, ...coverage(cells, id, lo, hi) };
      const { exp, expMs } = evidence;
      // Compare each actor only with their own evidence. The common report
      // already charges waiting; do not deduct it again from the candidate.
      // Do not switch back and forth between two productive cells when both
      // historic rates beat the same actual report. A cooled cell or a role
      // waiting for a whole heat bucket can fall back to its actual progress.
      const rate = changed ? exp / expMs * HOLD_MS / (HOLD_MS + travelMs)
        : !cleared && role.waitMs < 30_000 ? Math.max(measured, exp / expMs) : measured;
      if (!active && rate * 100 < measured * (100 - IMPROVEMENT * 100)) continue;
      options.push({ actor, id, left, right, evidence, rate, changed, lo, hi, cells, anchorRate: anchor.exp / anchor.expMs });
    }
    const staying = options.find(c => !c.changed);
    if (active && !staying && (!input.advisory || !cells.some(c => !c.prior))) {
      return hold(`${name} 缺少有效实收、承压或往返依据`);
    }
    if (input.advisory && issued) {
      // The team can measure a trial without ever visiting the suggested zone.
      // Preserve its bounds, but never attribute outside earnings to those cells.
      const area = coverage(cells, currentId, currentLo, currentHi);
      const travelMs = roundTrip(currentId);
      if (!area.expMs) missing.add("建议区内站位证据不足");
      if (!Number.isFinite(travelMs)) missing.add("缺少双向通行实测");
      retained.push({ name, travelMs: Number.isFinite(travelMs) ? travelMs : null, waitMs: role.waitMs, ...area });
    }
    for (const c of options) {
      if (!staying || !c.changed || (!trial && c.rate > staying.rate && c.rate * 100 >= staying.rate * (100 + IMPROVEMENT * 100))) {
        choices.push(c);
      }
    }
  }
  const profile = createHash("sha256").update(JSON.stringify(profiles)).digest("hex");
  if (active && input.profile && profile !== input.profile) return unsafe("角色画像、玩家在场或共享条件已改变，重新观察");
  if (age < HOLD_MS || !reliable(current)) return hold("等待当前方案共同有效观察满 60 秒，覆盖至少 80%");
  const selected = missing.size ? [] : match(choices, roles.length)?.choices;
  if (!selected) return hold("无法为全员找到互不重叠、安全可达、有本人实收和承压覆盖的活跃格，保留原分工");
  // Neighbouring anchors split their common platform at an integer midpoint.
  // Keep unchanged territories intact when nobody on that platform moves.
  const affected = new Set(selected.filter(c => c.changed).map(c => c.id));
  const members = missing.size ? retained : [];
  for (const c of selected.sort((a, b) => a.actor - b.actor)) {
    const peers = selected.filter(other => c.id === other.id && c !== other);
    if (!affected.has(c.id) || !peers.length) { members.push(c.evidence); continue; }
    let { lo, hi } = c;
    for (const other of peers) {
      if (other.right < c.left) lo = Math.max(lo, Math.floor((other.right + c.left) / 2) + 1);
      else hi = Math.min(hi, Math.floor((c.right + other.left) / 2));
    }
    const evidence = { ...c.evidence, ...coverage(c.cells, c.id, lo, hi) };
    const net = evidence.exp / evidence.expMs * HOLD_MS / (HOLD_MS + evidence.travelMs);
    const role = current.members.find(m => m.name === evidence.name)!;
    const staying = choices.find(other => other.actor === c.actor && !other.changed);
    // A midpoint can remove high-yield cells from the provisional estimate.
    // Never justify switching by gains on the other side of the final cut.
    if (net < role.exp! / current.coveredMs * (1 - IMPROVEMENT) ||
        (c.changed && staying && net * 100 < staying.rate * (100 + IMPROVEMENT * 100))) {
      if (!active) return hold("同台切分后个人实收依据不足，保持等宽");
      members.splice(0, members.length, ...roles.map((_, actor) => choices.find(x => x.actor === actor && !x.changed)!.evidence));
      break;
    }
    members.push(evidence);
  }
  const key = JSON.stringify(members.map(m => [m.name, m.zone]));
  const changed = members.filter(m => input.platforms?.[m.name]?.platforms !== m.zone).map(m => m.name);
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
  if (active || (input.adopted?.policy === "fixed" && input.profile === profile && input.adopted.exp)) {
    // The old alternatives eventually expire inside a constrained zone. Check
    // the *upper* bound of the rolling return before proposing wider exploration.
    const peak = current.exp! + current.boundaryExp;
    const adopted = input.adopted;
    const below = adopted && reliable(adopted) && peak * 100 / (current.coveredMs + current.handoffMs) <=
      adopted.exp! * (100 - IMPROVEMENT * 100) / (adopted.coveredMs + adopted.handoffMs);
    const idle = current.members.find(m => !m.boundaryExp && m.waitMs >= 30_000 && m.exp === 0 &&
      adopted?.members.some(prev => prev.name === m.name && prev.exp));
    if (peak === 0 || below || idle) {
      result.auto.declined = true;
      const cause = idle ? `${idle.name} 实收停滞且等待至少 30 秒` : peak === 0 ? "全员实收为零" : "较采纳时实收下降至少 10%";
      if (!changed.length) return { ...result, decision: "rollback", recommended: "fixed", reason: `${cause}，若持续则退回等宽重新探索` };
    }
    if (!changed.length) return { ...result, decision: "adopt", reason: missing.size
      ? `${[...missing].join("、")}，按全队实收保留原建议` : "暂无值得换区的同条件实收改善，保持现有分工" };
  }
  return { ...result, decision: "trial", recommended: "experience",
    reason: active ? `${changed.join("、")} 有实收更高的活跃格，扣除往返后局部重分，限时试行 120 秒`
      : "按各端可达、承压和站位实收错开活跃格，团队收益待验证，限时试行 120 秒" };
}
