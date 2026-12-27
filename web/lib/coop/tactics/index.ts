import { randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import type { Members } from "../../fleet/engine.ts";
import { FRESH, type Environment, type Sample } from "../../fleet/protocol.ts";
import { HOLD_MS, TRIAL_MS, type EvidenceWindow, type HuntPreview } from "../preview/index.ts";
import { isTacticsBusy, PREVIEW_TTL, TacticsStore, type Plan, type Team } from "./store.ts";

const CONFIRM_MS = 2 * PREVIEW_TTL;

function rosterOf(members: Members) {
  return Object.keys(members).sort().map(bot => ({
    name: bot.split("/")[1], identity: members[bot].identity, roster: [...members[bot].roster].sort((a, b) => a - b),
  }));
}

function mode(sourcePolicy: Team["policy"], members: Members) {
  const advisory = sourcePolicy === "auto" && Object.values(members).every(m => m.advisory_version === 1);
  return { sourcePolicy, advisory: advisory ? true as const : undefined };
}

function areas(members: Members, preview: HuntPreview) {
  const platforms: NonNullable<Plan["platforms"]> = {};
  for (const [bot, member] of Object.entries(members)) {
    const area = preview.platforms[bot.split("/")[1]];
    if (member.platform_version !== 1 || !preview.terrainVersion || preview.mapId !== member.identity.map_id ||
        !area?.platforms || area.platforms.length > 480 || area.terrain_version !== member.terrain_version ||
        area.terrain_version !== preview.terrainVersion) return;
    platforms[bot] = area;
  }
  return platforms;
}

function rollback(auto: NonNullable<Plan["auto"]>, now: number, reason: string, cause: "trial" | "unsafe" | "missing"): Plan {
  const { previous, profile, key, rejected = [] } = auto;
  // Retain only a bounded set of recently disproved layouts for this exact profile.
  const avoid = key && cause !== "missing" ? [...rejected, key].slice(-6) : rejected;
  if (previous && cause === "trial") {
    return { policy: "experience", since: now, reason: `恢复上次分工：${reason}`, rollback: true,
      platforms: previous.platforms, auto: { profile, key: previous.key, rejected: avoid, adopted: auto.adopted, restored: true } };
  }
  // One lost trial is evidence about the cost of leaving equal bands, not just
  // a single cell. Do not rotate through every slightly different proposal.
  const adopted = cause !== "missing" && auto.baseline?.policy === "fixed" ? auto.baseline : undefined;
  return { policy: "fixed", since: now, reason: `退回等宽：${reason}`, rollback: true,
    auto: { profile, rejected: avoid, adopted } };
}

function automatic({ plan, preview, observed }: Team, members: Members, now: number): Plan {
  if (!plan.auto) return { policy: "fixed", since: now, reason: "自动分工从等宽开始，等待共同实收", auto: {} };
  const auto = { ...plan.auto };
  const candidate = preview?.auto;
  const age = now - plan.since;
  // A missing refresh (e.g. a member is on a rope) cannot authorize a switch.
  // Retain only the proposal identity, never executable areas, across short gaps.
  const waiting = auto.pending && now - auto.pending.observed < CONFIRM_MS ? auto.pending : undefined;
  if (plan.policy === "experience") {
    if (Object.entries(members).some(([bot, m]) => m.platform_version !== 1 ||
        plan.platforms?.[bot]?.terrain_version !== m.terrain_version)) {
      return rollback(auto, now, "平台能力或地形已变化", "missing");
    }
    if (!preview) {
      if (now - Math.max(plan.since, observed) < PREVIEW_TTL) return plan;
      return rollback(auto, now, "预演证据已过期", "missing");
    }
    if (candidate?.unsafe || (candidate && candidate.profile !== auto.profile)) {
      return rollback(auto, now, candidate.unsafe ? preview.reason : "队伍画像变化，重新采集基线", "unsafe");
    }
    if (preview.decision === "rollback" && !candidate?.declined) return rollback(auto, now, preview.reason, "trial");
    if (plan.trial) {
      if (age >= TRIAL_MS) return rollback(auto, now, "试行到期，未证实收益改善", "trial");
      if (candidate && preview.decision === "adopt" && preview.recommended === "experience") {
        return { ...plan, trial: false, reason: preview.reason,
          auto: { profile: auto.profile, key: auto.key, rejected: auto.rejected,
            adopted: preview.reports.find(report => report.policy === "experience") } };
      }
      return { ...plan, reason: `限时试行：${preview.reason}` };
    }
    if (!candidate) {
      // Restoring a prior layout starts a new measurement window. Its first minute
      // cannot yet satisfy the common-time requirement, even at perfect coverage.
      const missingSince = plan.missingSince ?? Math.max(observed, plan.since + HOLD_MS);
      if (now - missingSince >= HOLD_MS) return rollback(auto, now, "连续 60 秒缺少可比证据", "missing");
      return { ...plan, missingSince, auto: { ...auto, pending: waiting }, reason: `暂时保留分工：${preview.reason}` };
    }
  }
  // A hot alternative alone does not justify interrupting a productive team.
  // A deteriorating platform can try one local correction while reachability
  // evidence is still fresh. After a failed correction, prefer wider exploration.
  const fixedBaseline = auto.adopted?.policy === "fixed" && candidate?.profile === auto.profile;
  if (candidate && preview && (plan.policy === "experience" || fixedBaseline)) {
    if (candidate.declined) {
      const since = auto.decline && observed - auto.decline.observed < CONFIRM_MS ? auto.decline.since : observed;
      auto.decline = { since, observed };
      if (!fixedBaseline && observed - since >= HOLD_MS) return rollback(auto, now, "实收持续下降 60 秒，重新探索", "unsafe");
      if (preview.decision !== "trial" || auto.restored || (!fixedBaseline && auto.rejected?.includes(candidate.key))) {
        return { ...plan, missingSince: undefined, auto: { ...auto, pending: undefined },
          reason: "实收下降，等待连续 60 秒确认，暂时保留原分工" };
      }
    } else {
      delete auto.decline;
      if (preview.decision === "trial") {
        return { ...plan, missingSince: undefined, auto: { ...auto, pending: undefined },
          reason: "当前实收稳定，不因局部热点重新交接" };
      }
    }
  }

  const stable = { ...plan, missingSince: undefined, auto: { ...auto, pending: candidate ? undefined : waiting } };
  if (plan.policy === "experience" && preview?.decision === "adopt") {
    return { ...stable, rollback: undefined, reason: preview.reason };
  }
  if (!candidate || preview?.decision !== "trial" || preview.recommended !== "experience" || age < HOLD_MS) {
    return { ...stable, reason: plan.rollback ? plan.reason : preview?.reason ?? "等宽采样，等待共同实收" };
  }
  const { profile, key } = candidate;
  const rejected = profile === auto.profile && !fixedBaseline ? auto.rejected : undefined;
  if (rejected?.includes(key)) return { ...stable, reason: "此分工已回退，等待画像或候选变化" };
  const platforms = areas(members, preview);
  if (!platforms) return { ...stable, reason: "等待全员平台能力和地形确认" };
  if (isDeepStrictEqual(platforms, plan.platforms)) return { ...stable, reason: "现有责任区未变化" };

  // Count consecutive background observations, not repeated lease ticks over one cached proposal.
  const pending = auto.pending;
  const since = pending?.key === key && profile === auto.profile && observed - pending.observed < CONFIRM_MS
    ? pending.since : observed;
  const confirmingLoss = fixedBaseline && auto.decline && observed - auto.decline.since < HOLD_MS;
  if (confirmingLoss || observed - since < CONFIRM_MS) {
    return { ...stable, reason: confirmingLoss ? "等宽实收下降，等待连续 60 秒确认" : "候选需连续稳定 10 秒，维持当前分工",
      auto: { ...auto, profile, rejected, adopted: profile === auto.profile ? auto.adopted : undefined,
        pending: { key, since, observed } } };
  }
  const baseline = preview.reports.find(report => report.policy === plan.policy);
  if (!baseline) return { ...stable, reason: "等待当前方案的共同实收基线" };
  const previous = plan.platforms && auto.key ? { platforms: plan.platforms, key: auto.key } : undefined;
  return { policy: "experience", since: now, reason: preview.reason, trial: true, platforms,
    auto: { profile, key, rejected, baseline, previous, adopted: previous ? auto.adopted : undefined } };
}

function choose(team: Team, members: Members, now: number): Plan {
  const { policy, plan, preview } = team;
  if (policy === "auto") return automatic(team, members, now);
  if (policy !== "experience") {
    return { policy, since: policy === plan.policy ? plan.since : now,
      reason: policy === "free" ? "解除分区，继续原狩猎任务" : "使用等宽分区" };
  }
  if (plan.rollback) return plan;
  const fallback = (reason: string): Plan => ({ policy: "fixed", since: now, reason, rollback: true });
  const entries = Object.entries(members);
  const capable = entries.every(([, member]) => member.platform_version === 1 && member.terrain_version);
  if (plan.policy === "experience") {
    if (!capable || entries.some(([bot, member]) => plan.platforms?.[bot].terrain_version !== member.terrain_version)) {
      return fallback("平台能力或地形已变化");
    }
    if (!preview) return now - plan.since < PREVIEW_TTL ? plan : fallback("预演证据已过期");
    if (preview.decision === "adopt" && preview.recommended === "experience") {
      return { ...plan, trial: false, missingSince: undefined, reason: preview.reason };
    }
    if (plan.trial && now - plan.since >= TRIAL_MS) return fallback("试行到期，未证实收益改善");
    if (!plan.trial && preview.decision === "hold") {
      const missingSince = plan.missingSince ?? team.observed;
      if (now - missingSince >= HOLD_MS) return fallback("已采纳的方案连续 60 秒缺少可比证据");
      return { ...plan, missingSince, reason: `暂时保留已采纳方案：${preview.reason}` };
    }
    if (preview.decision === "hold" || preview.decision === "trial") return plan;
  }
  if (!preview || preview.decision === "hold") {
    return { ...plan, reason: preview?.reason ?? "暂无可用预演，维持现方案" };
  }
  const next = preview.recommended;
  if (next !== "experience") {
    return { policy: next, since: next === plan.policy ? plan.since : now, reason: preview.reason,
      rollback: preview.decision === "rollback" };
  }
  if (!capable || preview.mapId !== entries[0][1].identity.map_id || !preview.terrainVersion) {
    return { ...plan, reason: "全队平台能力或地形尚未核实，维持现方案" };
  }
  const platforms = areas(members, preview);
  if (!platforms) return { ...plan, reason: "责任平台不完整或地形不一致" };
  return { policy: next, since: now, reason: preview.reason, trial: preview.decision === "trial", platforms };
}

/** Construct only after acquiring the environment's fleet lock. Never recover an old trial as an active plan. */
export class HuntTactics extends TacticsStore {
  private readonly seen = new Set<string>();
  private busyAt?: number;
  private readonly environment: Environment;

  constructor(root: string, environment: Environment) {
    super(root, environment, "worker");
    this.environment = environment;
    try {
      this.suspend();
      // Legacy rows were created as fixed/version 0. Even selecting fixed once incremented version.
      this.db.exec("UPDATE tactics SET policy='auto' WHERE policy='fixed' AND version=0");
    } catch (error) {
      super.close();
      throw error;
    }
  }

  // Never retry a stale decision or wait out a second lock timeout in the same poll.
  // A missed withdrawal must be persisted before the next decision, even on quick recovery.
  tryUpdate(now: number, work: (tactics: this) => void): boolean {
    if (this.busyAt === now) return false;
    try {
      if (this.busyAt !== undefined) this.suspend();
      work(this);
      this.busyAt = undefined;
      return true;
    } catch (error) {
      if (!isTacticsBusy(error)) throw error;
      if (this.busyAt === undefined) console.warn(`[botfleet:${this.environment}] 战术存储忙，暂停分配`);
      this.seen.clear();
      this.busyAt = now;
      return false;
    }
  }

  private suspend(scene: string | null = null): void {
    // Link loss does not prove that the Hunt ended. Keep its binding and preference, never the grant.
    const idle: Plan = { policy: "fixed", since: 0, reason: "等待队伍重新确认" };
    this.db.prepare(`UPDATE tactics SET expires=0, eligible=0, plan=?, preview=NULL, observed=0
      WHERE expires <> 0 AND (? IS NULL OR scene=?)`).run(JSON.stringify(idle), scene, scene);
  }

  subset(scene: string, members: Members, samples: Record<string, Sample>, now: number) {
    const [team] = this.current(now, scene);
    if (!team || Object.keys(members).length >= team.members.length) return;
    const roster = rosterOf(members);
    if (!roster.every(member => team.members.some(old => isDeepStrictEqual(old, member)))) return;
    for (const { name, identity, roster } of team.members) {
      const sample = samples[`${this.environment}/${name}`];
      const hunt = sample?.interrupted;
      // This can veto shrinkage, never confer membership or renew a lease.
      if (hunt && sample.stamp <= now && now - sample.stamp <= FRESH &&
          isDeepStrictEqual(roster, sample.roster?.slice().sort((a, b) => a - b)) &&
          isDeepStrictEqual(identity, { ...hunt, goal_id: hunt.goal_id ?? identity.goal_id })) return "interrupted";
    }
    return "smaller";
  }

  decide(members: Members, now: number, next?: EvidenceWindow["next"]) {
    const roster = rosterOf(members);
    const first = roster[0].identity;
    const scene = `${first.party_id}:${first.map_id}`;
    const expires = Math.min(...Object.values(members).map(member => member.stamp)) + FRESH;
    this.seen.add(scene);
    this.db.exec("BEGIN IMMEDIATE");
    try {
      let [team] = this.current(now, scene);
      const baseline: Plan = { policy: "fixed", since: now, reason: "等待本轮证据", window: { since: now, next } };
      if (!team || !isDeepStrictEqual(team.members, roster)) {
        team = { partyRef: randomUUID(), rosterVersion: (team?.rosterVersion ?? 0) + 1, members: roster,
          policy: "auto", version: 0, plan: baseline, preview: null, observed: 0, expires };
        this.db.prepare("INSERT OR REPLACE INTO tactics VALUES (?, ?, ?, ?, ?, 'auto', 0, ?, NULL, 0, 1)")
          .run(scene, team.partyRef, team.rosterVersion, JSON.stringify(roster), expires, JSON.stringify(baseline));
      } else if (team.expires === 0) {
        // Restore only the preference of the exact same Hunt. No old controls or receipts survive.
        team.partyRef = randomUUID();
        team.plan = baseline;
        this.db.prepare("UPDATE tactics SET partyRef=? WHERE scene=?").run(team.partyRef, scene);
      }
      const { sourcePolicy, advisory } = mode(team.policy, members);
      // A hard partition and a suggestion are different trials even with identical endpoints.
      const modeChanged = team.plan.advisory !== advisory;
      if (modeChanged) {
        team.plan = baseline;
        team.preview = null;
      }
      const plan = choose(team, members, now);
      plan.window = team.plan.window;
      if (advisory) plan.advisory = true;
      if (modeChanged || team.plan.policy !== plan.policy || team.plan.since !== plan.since) {
        this.db.prepare("UPDATE tactics SET preview=NULL WHERE scene=?").run(scene);
      }
      this.db.prepare("UPDATE tactics SET plan=?, expires=?, eligible=1 WHERE scene=?").run(JSON.stringify(plan), expires, scene);
      this.db.exec("COMMIT");
      return { partyRef: team.partyRef, rosterVersion: team.rosterVersion, sourcePolicy,
        policy: plan.policy, platforms: plan.platforms, advisory };
    } finally {
      if (this.db.isTransaction) this.db.exec("ROLLBACK");
    }
  }

  failed(partyRef: string, reason: string, now: number): void {
    const row = this.db.prepare("SELECT plan FROM tactics WHERE partyRef=?").get(partyRef);
    if (!row) return;
    const active: Plan = JSON.parse(String(row.plan));
    const message = `平台分工未完成：${reason}`;
    const plan: Plan = active.auto ? rollback(active.auto, now, message, "unsafe") :
      { policy: "fixed", since: now, rollback: true, reason: message };
    if (active.advisory) plan.advisory = true;
    plan.window = active.window;
    this.db.prepare(`UPDATE tactics SET plan=?, preview=NULL WHERE partyRef=? AND json_extract(plan,'$.policy')='experience'`)
      .run(JSON.stringify(plan), partyRef);
  }

  incomplete(members: Members, now: number) {
    const { party_id, map_id } = Object.values(members)[0].identity;
    const scene = `${party_id}:${map_id}`;
    // Keep an existing binding through the engine's short visibility grace, but withdraw controls.
    const [team] = this.current(now, scene);
    if (!team || team.expires <= now || !isDeepStrictEqual(team.members, rosterOf(members))) return;
    this.seen.add(scene);
    this.db.prepare("UPDATE tactics SET eligible=0 WHERE scene=?").run(scene);
    return mode(team.policy, members);
  }

  finish(now: number): void {
    // On startup the gateway may still be reconnecting. Inactive rows cannot be read or selected via HTTP.
    for (const row of this.db.prepare("SELECT scene, expires FROM tactics WHERE expires <> 0").all()) {
      if (!this.seen.has(String(row.scene)) || Number(row.expires) <= now) this.suspend(String(row.scene));
    }
    this.seen.clear();
  }

  override close(): void {
    try {
      this.suspend();
    } catch (error) {
      if (!isTacticsBusy(error)) throw error;
      console.warn(`[botfleet:${this.environment}] 战术存储忙，旧控件等待原有效期截止`);
    } finally {
      super.close();
    }
  }
}
