import { randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import type { Members } from "../../fleet/engine.ts";
import { FRESH, type Environment } from "../../fleet/protocol.ts";
import { HOLD_MS, TRIAL_MS } from "../preview/index.ts";
import { PREVIEW_TTL, TacticsStore, type Plan, type Team } from "./store.ts";

function choose(team: Team, members: Members, now: number): Plan {
  const { policy, plan, preview } = team;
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
  const platforms: NonNullable<Plan["platforms"]> = {};
  for (const [bot, member] of entries) {
    const area = preview.platforms[bot.split("/")[1]];
    if (!area?.platforms || area.platforms.length > 480 || area.terrain_version !== member.terrain_version ||
        area.terrain_version !== preview.terrainVersion) return { ...plan, reason: "责任平台不完整或地形不一致" };
    platforms[bot] = area;
  }
  return { policy: next, since: now, reason: preview.reason, trial: preview.decision === "trial", platforms };
}

/** Construct only after acquiring the environment's fleet lock. Never recover an old trial as an active plan. */
export class HuntTactics extends TacticsStore {
  private readonly seen = new Set<string>();

  constructor(root: string, environment: Environment) {
    super(root, environment);
    this.suspend();
  }

  private suspend(scene: string | null = null): void {
    // Link loss does not prove that the Hunt ended. Keep its binding and preference, never the grant.
    const idle: Plan = { policy: "fixed", since: 0, reason: "等待队伍重新确认" };
    this.db.prepare(`UPDATE tactics SET expires=0, eligible=0, plan=?, preview=NULL, observed=0
      WHERE expires <> 0 AND (? IS NULL OR scene=?)`).run(JSON.stringify(idle), scene, scene);
  }

  decide(members: Members, now: number) {
    const roster = Object.keys(members).sort().map(bot => ({
      name: bot.split("/")[1], identity: members[bot].identity, roster: [...members[bot].roster].sort((a, b) => a - b),
    }));
    const first = roster[0].identity;
    const scene = `${first.party_id}:${first.map_id}`;
    const expires = Math.min(...Object.values(members).map(member => member.stamp)) + FRESH;
    this.seen.add(scene);
    this.db.exec("BEGIN IMMEDIATE");
    try {
      let [team] = this.current(now, scene);
      const baseline: Plan = { policy: "fixed", since: now, reason: "等待本轮证据" };
      if (!team || !isDeepStrictEqual(team.members, roster)) {
        team = { partyRef: randomUUID(), rosterVersion: (team?.rosterVersion ?? 0) + 1, members: roster,
          policy: "fixed", version: 0, plan: baseline, preview: null, observed: 0, expires };
        this.db.prepare("INSERT OR REPLACE INTO tactics VALUES (?, ?, ?, ?, ?, 'fixed', 0, ?, NULL, 0, 1)")
          .run(scene, team.partyRef, team.rosterVersion, JSON.stringify(roster), expires, JSON.stringify(baseline));
      } else if (team.expires === 0) {
        // Restore only the preference of the exact same Hunt. No old controls or receipts survive.
        team.partyRef = randomUUID();
        team.plan = baseline;
        this.db.prepare("UPDATE tactics SET partyRef=? WHERE scene=?").run(team.partyRef, scene);
      }
      const plan = choose(team, members, now);
      if (team.plan.policy !== plan.policy) {
        this.db.prepare("UPDATE tactics SET preview=NULL WHERE scene=?").run(scene);
      }
      this.db.prepare("UPDATE tactics SET plan=?, expires=?, eligible=1 WHERE scene=?").run(JSON.stringify(plan), expires, scene);
      this.db.exec("COMMIT");
      return { partyRef: team.partyRef, rosterVersion: team.rosterVersion, policy: plan.policy, platforms: plan.platforms };
    } finally {
      if (this.db.isTransaction) this.db.exec("ROLLBACK");
    }
  }

  failed(partyRef: string, reason: string, now: number): void {
    const plan: Plan = { policy: "fixed", since: now, rollback: true, reason: `平台分工未完成：${reason}` };
    this.db.prepare(`UPDATE tactics SET plan=?, preview=NULL WHERE partyRef=? AND json_extract(plan,'$.policy')='experience'`)
      .run(JSON.stringify(plan), partyRef);
  }

  incomplete(members: Members, now: number): void {
    const { party_id, map_id } = Object.values(members)[0].identity;
    const scene = `${party_id}:${map_id}`;
    // Keep an existing binding through the engine's short visibility grace, but withdraw controls.
    const [team] = this.current(now, scene);
    if (!team || team.expires <= now) return;
    this.seen.add(scene);
    this.db.prepare("UPDATE tactics SET eligible=0 WHERE scene=?").run(scene);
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
    } finally {
      super.close();
    }
  }
}
