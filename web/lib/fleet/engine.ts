import { createHash, randomBytes } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import {
  EMPTY, FRESH, LEASE, MARGIN,
  type Ack, type Assignment, type Band, type FleetState, type GroupInfo, type Identity, type Sample,
} from "./protocol.ts";
import type { FleetStore } from "./store.ts";
import type { HuntLink } from "./remote.ts";
import type { Policy } from "../coop/tactics/store.ts";

type Member = Sample & Required<Pick<Sample, "identity" | "bounds" | "roster">>;
export type Members = Record<string, Member>;
type Ranges = Record<string, Band>;
type Identities = Record<string, Identity>;
type Strategy = Pick<GroupInfo, "platforms" | "partyRef" | "rosterVersion"> & { sourcePolicy?: Policy; advisory?: true };
type Probe = { identities: Identities; ranges: Ranges; members: Members; strategy?: Strategy };

function advanced(members: Members, previous: Members) {
  return Object.entries(members).every(([bot, member]) => {
    const first = previous[bot].newest ?? previous[bot];
    return member.stamp - first.stamp >= 1000 && member.seq > first.seq;
  });
}

export function bands(left: number, right: number, n: number): Band[] {
  const width = right - left;
  if (!Number.isInteger(n) || n < 2 || n > 6 || width < n) return [];
  const cut = (i: number) => left + Math.floor(width * i / n);
  return Array.from({ length: n }, (_, i) => ({
    x_min: cut(i), x_max: cut(i + 1), x_max_inclusive: i === n - 1,
    assist_px: Math.min(20, Math.floor(width / (2 * n))),
  }));
}

function groupKey(identity: Identity) {
  return `${identity.party_id}:${identity.map_id}`;
}

function grouping(members: Members): Pick<GroupInfo, "ranges" | "reason"> {
  const bots = Object.keys(members);
  const samples = Object.values(members);
  const invalid = (reason: string) => ({ ranges: {}, reason });
  if (bots.length < 2 || bots.length > 6) return invalid("member_count");
  const [left, right] = samples[0].bounds;
  if (samples.some(s => s.bounds[0] !== left || s.bounds[1] !== right)) return invalid("bounds_conflict");
  const ids = samples.map(s => s.identity.character_id);
  if (new Set(ids).size !== bots.length || samples.some(s => ids.some(id => !s.roster.includes(id)))) {
    return invalid("party_unconfirmed");
  }
  for (const { peers, identity } of samples) {
    if (peers && ids.some(id => id !== identity.character_id && peers.filter(peer => peer === id).length !== 1)) {
      return invalid("peer_unconfirmed");
    }
  }
  if (samples.some(s => !s.peers)) return invalid("incomplete");
  const ranges = bands(left, right, bots.length);
  if (!ranges.length) return invalid("empty_band");
  bots.sort((a, b) => members[a].identity.character_id - members[b].identity.character_id);
  return { ranges: Object.fromEntries(bots.map((bot, i) => [bot, ranges[i]])), reason: null };
}

// attach-state hashes are Python json.dumps of the name-ordered dictionary of identity tuples.
function failureKey(identities: Identities) {
  const pairs = Object.entries(identities).map(([bot, id]) => {
    const tuple = [id.session_id, id.character_id, id.request_id, id.goal_id, id.map_id,
      id.scene_generation, id.party_id, id.party_generation];
    return `${JSON.stringify(bot)}: [${tuple.map(v => JSON.stringify(v)).join(", ")}]`;
  });
  const ascii = `{${pairs.join(", ")}}`.replace(/[^ -~]/g, c => `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`);
  return createHash("sha256").update(ascii).digest("hex");
}

export function sameIdentity(msg: Assignment, identity: Partial<Identity>) {
  return msg.session_id === identity.session_id && msg.character_id === identity.character_id &&
    msg.request_id === identity.request_id && msg.goal_id === identity.goal_id && msg.map_id === identity.map_id &&
    msg.scene_generation === identity.scene_generation && msg.party_id === identity.party_id &&
    msg.party_generation === identity.party_generation;
}

export function matches(ack: Ack | null, sent: Assignment | undefined) {
  return !!ack && !!sent && ack.advisory === sent.advisory && Object.entries(sent).every(([key, value]) =>
    key === "bot_id" || key === "schema" || key === "issued_ms" || ack[key] === value);
}

function activeReceipt(ack: Ack | null, confirmed: Assignment, sent?: Assignment) {
  return (ack?.result === "positioning" || ack?.result === "active") &&
    (matches(ack, confirmed) || matches(ack, sent));
}

class Plan {
  readonly strategy: Strategy;
  readonly generation: number;
  readonly identities: Identities;
  readonly ranges: Ranges;
  readonly key: string;
  readonly sent: Record<string, Assignment> = {};
  readonly confirmed: Record<string, Assignment> = {};
  phase: "attaching" | "activating" | "positioning" | "steady" = "attaching";
  since: number;
  lastSeen: number;
  renewals = 0;

  constructor(generation: number, identities: Identities, ranges: Ranges, now: number, lastSeen: number, strategy: Strategy) {
    this.strategy = strategy;
    this.generation = generation;
    this.identities = identities;
    this.ranges = ranges;
    this.key = failureKey(identities);
    this.since = now;
    this.lastSeen = lastSeen;
  }

  waiting() {
    const waiting: Record<string, number> = {};
    for (const [bot, msg] of Object.entries(this.sent)) {
      if (this.confirmed[bot] !== msg) waiting[bot] = msg.revision;
    }
    return waiting;
  }
}

export class Fleet {
  private readonly store: FleetStore;
  private readonly link?: HuntLink;
  private readonly epoch = randomBytes(16).toString("hex");
  private generation = 0;
  private readonly revisions: Record<string, number> = {};
  private samples: Record<string, Sample> = {};
  private readonly plans: Record<string, Plan> = {};
  private readonly probes: Record<string, Probe> = {};
  private readonly draining: NonNullable<FleetState["draining"]> = {};
  private failures: Record<string, [number, number]> = {};

  constructor(store: FleetStore, link?: HuntLink) {
    this.store = store;
    this.link = link;
  }

  start(now: number, retry = false): void {
    this.failures = retry ? {} : this.store.loadFailures();
    this.store.saveFailures(this.failures);
    // An old epoch may have died between writes. Never adopt its acknowledgements.
    for (const bot of this.store.discover("coord-writer.json")) this.store.transfer(bot);
    this.scan(now);
    for (const bot of this.store.discover("coord.conf")) {
      const old = this.store.residual(bot, now);
      if (!old) continue;
      const sample = this.samples[bot];
      if (old === "invalid") {
        this.draining[bot] = { lease_until_ms: now + LEASE };
      } else if (!sample?.identity || now - sample.stamp > FRESH) {
        this.draining[bot] = old;
      } else if (sameIdentity(old, sample.identity)) {
        if (old.phase === "release") this.draining[bot] = old;
        else this.release(bot, old, now);
      }
    }
  }

  private scan(now: number, saved?: FleetState) {
    const groups: Record<string, Members> = {};
    const bots: FleetState["bots"] = {};
    const samples: Record<string, Sample> = {};
    for (const bot of this.store.discover("state.json")) {
      const sample = this.store.observe(bot, this.samples[bot], now);
      if (sample) samples[bot] = sample;
      let age = sample ? now - sample.stamp : null;
      let reason = sample?.reason ?? null;
      // Read-only status requests have no in-memory observation history. Rewriting the same
      // sample cannot refresh its age; a new session starts an independent sequence.
      const prior = saved?.bots?.[bot];
      if (sample && prior?.session_id === sample.session && prior.sample_seq !== undefined && sample.seq <= prior.sample_seq) {
        if (sample.seq < prior.sample_seq) reason = "observation_stale";
        if (prior.age_ms !== null && saved?.heartbeat_ms !== undefined) {
          age = Math.max(now - sample.stamp, now - saved.heartbeat_ms + prior.age_ms);
        }
      }
      if (age === null || age < 0 || age > FRESH) reason = "observation_stale";
      bots[bot] = { age_ms: age, reason, applied: sample?.applied ?? null };
      if (reason || !sample?.identity || !sample.bounds || !sample.roster) continue;
      const { identity, bounds, roster } = sample;
      const members = groups[groupKey(identity)] ??= {};
      members[bot] = { ...sample, identity, bounds, roster };
      Object.assign(bots[bot], identity, { sample_seq: sample.seq });
    }
    if (!saved) this.samples = samples;
    return { groups, bots };
  }

  private release(bot: string, msg: Assignment, now: number) {
    if (msg.lease_until_ms <= now) return;
    const sample = this.samples[bot];
    const ack = sample?.applied;
    // After leaving the party the manager stops reading this assignment. Only its exact rejection closes it.
    if (sample?.session === msg.session_id && now - sample.stamp <= FRESH &&
        ack?.result === "rejected" && ack.reason === "identity_changed" && matches(ack, msg)) return;
    const { session_id, character_id, request_id, goal_id, map_id, scene_generation, party_id, party_generation,
      epoch, generation, participants, lease_until_ms } = msg;
    const release: Assignment = { schema: 2, bot_id: bot, session_id, character_id, request_id, goal_id, map_id,
      scene_generation, party_id, party_generation, epoch, generation, participants, lease_until_ms,
      ...EMPTY, phase: "release", issued_ms: now, revision: msg.revision + 1 };
    this.draining[bot] = release;
    if (sample?.session !== msg.session_id) return;
    try {
      if (this.link && msg.epoch === this.epoch) this.link.send(release);
      else this.store.write(bot, release);
    } catch (error) {
      // Keep the original lease barrier even when the workbench cannot accept the release.
      console.error(`${bot}: release write_failed:`, error);
    }
  }

  private publish(plan: Plan, phase: "hold" | "active", now: number) {
    const participants = Object.keys(plan.ranges).map(bot => plan.identities[bot].character_id).join(",");
    for (const [bot, identity] of Object.entries(plan.identities)) {
      const revision = this.revisions[bot] = (this.revisions[bot] ?? 0) + 1;
      const common = { participants, bot_id: bot, ...identity, epoch: this.epoch,
        generation: plan.generation, revision, issued_ms: now, lease_until_ms: now + LEASE };
      const msg: Assignment = phase === "hold" ? { ...common, schema: 2, phase, ...EMPTY }
        : plan.strategy.platforms ? { ...common, schema: 3, phase, ...plan.strategy.platforms[bot] }
        : { ...common, schema: 2, phase, ...plan.ranges[bot] };
      if (msg.phase === "active" && plan.strategy.advisory) msg.advisory = true;
      try {
        if (this.link) this.link.send(msg);
        else this.store.write(bot, msg);
      } catch (error) {
        this.event(now, plan, "write_failed", { bot, revision, error: String(error) });
        return "write_failed";
      }
      plan.sent[bot] = msg;
    }
    return null;
  }

  private event(now: number, plan: Plan, event: string, details: Record<string, unknown> = {}) {
    const { party_id, map_id } = Object.values(plan.identities)[0];
    this.store.event({ time_ms: now, epoch: this.epoch, generation: plan.generation, party_id, map_id, event, ...details });
  }

  private detach(group: string, now: number, reason: string) {
    const plan = this.plans[group];
    delete this.plans[group];
    for (const [bot, msg] of Object.entries(plan.sent)) {
      this.revisions[bot]++;
      this.release(bot, msg, now);
    }
    this.event(now, plan, "detaching", { reason, phase: plan.phase, waiting: plan.waiting(), renewals: plan.renewals });
    this.link?.retire(plan.generation);
    if (["shutdown", "identity_changed", "members_changed", "local_override", "safety_exit", "strategy_changed",
      "free", "link_offline", "link_mismatch", "unsupported_capability", "tactics_busy"].includes(reason)) return;
    const { platforms, partyRef } = plan.strategy;
    if (platforms && partyRef) this.link?.tactics.tryUpdate(now, t => t.failed(partyRef, reason, now));
    const count = Math.min(3, (this.failures[plan.key]?.[0] ?? 0) + 1);
    this.failures[plan.key] = [count, now + 10_000 * 2 ** (count - 1)];
    this.store.saveFailures(this.failures);
  }

  private advance(plan: Plan, now: number): string | null {
    const handshake = plan.phase === "attaching" || plan.phase === "activating";
    if (handshake && now - plan.since > FRESH) return plan.phase === "attaching" ? "hold_timeout" : "activation_timeout";
    if (plan.phase === "positioning" && now - plan.since >= 30_000) return "band_unreachable";
    if (Object.values(plan.confirmed).some(msg => msg.lease_until_ms <= now + MARGIN)) return "lease_expired";
    let positioning = false;
    for (const [bot, msg] of Object.entries(plan.sent)) {
      const ack = this.samples[bot].applied;
      const remote = this.link ? this.link.receipt(bot) : ack;
      const current = matches(ack, msg) && matches(remote, msg);
      const confirmed = plan.confirmed[bot];
      // A renewal can reach one observer first. Keep the older confirmed lease
      // until both observations describe the new revision and actual execution.
      if (!ack || !remote || (!matches(ack, msg) && !matches(ack, confirmed)) ||
          (!matches(remote, msg) && !matches(remote, confirmed))) {
        // An active message can supersede a hold before its new receipt arrives.
        if (confirmed === msg || !handshake) return "unconfirmed";
        continue;
      }
      for (const receipt of [ack, remote]) {
        const result = receipt.result;
        if (result === "expired" || result === "rejected" || result === "released") return receipt.reason || result;
      }
      if (!current && confirmed.phase !== msg.phase) continue;
      const result = ack.result === "positioning" || remote.result === "positioning" ? "positioning" : ack.result;
      if ([ack.result, remote.result].some(r => msg.phase === "hold" ? r !== "hold" : r !== "positioning" && r !== "active")) {
        return "unconfirmed";
      }
      if (current && confirmed !== msg) {
        if (!plan.renewals) {
          this.event(now, plan, "ack", { bot, revision: msg.revision, result, latency_ms: now - msg.issued_ms });
        }
        plan.confirmed[bot] = msg;
      }
      if (result === "positioning") positioning = true;
    }
    const pending = Object.keys(plan.waiting());
    if (this.link) for (const bot of pending) this.link.retryMissing(bot, now);
    const waiting = pending.length > 0;
    if (handshake && waiting) return null;
    const expiry = Math.min(...Object.values(plan.confirmed).map(msg => msg.lease_until_ms));
    if (plan.phase === "attaching") {
      if (expiry < now + FRESH + 1000) return "hold_timeout";
      plan.phase = "activating";
      plan.since = now;
      this.event(now, plan, plan.phase);
      return this.publish(plan, "active", now);
    }
    const phase = positioning ? "positioning" : "steady";
    if (phase !== plan.phase) {
      plan.phase = phase;
      plan.since = now;
      this.event(now, plan, phase);
      if (phase === "steady" && this.failures[plan.key]) {
        delete this.failures[plan.key];
        this.store.saveFailures(this.failures);
      }
    }
    if (!waiting && expiry <= now + LEASE / 2) {
      plan.renewals++;
      return this.publish(plan, "active", now);
    }
    return null;
  }

  private drainingGroups(now: number) {
    const groups = new Set<string>();
    for (const [bot, msg] of Object.entries(this.draining)) {
      const sample = this.samples[bot];
      const fresh = sample && now - sample.stamp <= FRESH;
      if (now >= msg.lease_until_ms) {
        delete this.draining[bot];
      } else if ("map_id" in msg) {
        if (fresh && ((sample.identity && !sameIdentity(msg, sample.identity)) ||
            (msg.phase === "release" && sample.applied?.result === "released" && matches(sample.applied, msg) &&
              (!this.link || msg.epoch !== this.epoch || this.link.released(msg))))) {
          delete this.draining[bot];
        } else {
          // An absent member may still own its band even after every responsive member released.
          groups.add(groupKey(msg));
        }
      }
    }
    return groups;
  }

  tick(now: number, preview = false): FleetState {
    const { groups, bots } = this.scan(now);
    const draining = this.drainingGroups(now);
    this.link?.finishDrained(now);
    const details: FleetState["groups"] = {};
    const keys = new Set([...Object.keys(groups), ...Object.keys(this.plans), ...Object.keys(this.probes), ...draining]);
    for (const group of [...keys].sort()) {
      const members = groups[group] ?? {};
      const candidates = Object.keys(members);
      const info: GroupInfo = { phase: "standby", candidates, ...grouping(members) };
      details[group] = info;
      if (preview) continue;
      const identities = Object.fromEntries(candidates.map(bot => [bot, members[bot].identity]));
      const { ranges } = info;
      const probe = this.probes[group];
      const sameProbe = probe && isDeepStrictEqual(probe.identities, identities) && isDeepStrictEqual(probe.ranges, ranges);
      let confirmedSubset = false;
      let plan = this.plans[group];
      const strategy: Strategy = {};
      if (this.link && (!info.reason || info.reason === "incomplete")) {
        const conflict = this.link.compare(members, now);
        if (conflict) info.reason = conflict;
        else if (!this.link.tactics.tryUpdate(now, tactics => {
          if (info.reason === "incomplete") {
            // Visibility grace can retain a lease, not authorize a different mode.
            const mode = tactics.incomplete(members, now);
            const prior = this.plans[group]?.strategy;
            if (prior && !mode) info.reason = "observation_stale";
            else if (prior && mode && (prior.advisory !== mode.advisory || prior.sourcePolicy !== mode.sourcePolicy)) {
              info.reason = "strategy_changed";
            }
            return;
          }
          const subset = (!plan || candidates.length < Object.keys(plan.identities).length) &&
            tactics.subset(group, members, this.samples, now);
          if (subset === "interrupted") {
            info.reason = "hunt_interrupted";
            return;
          }
          if (subset) {
            if (!sameProbe || probe.strategy || candidates.some(bot =>
              members[bot].advisory_version !== probe.members[bot].advisory_version)) {
              this.probes[group] = { identities, ranges, members };
              info.reason = "stabilizing";
              return;
            }
            if (!advanced(members, probe.members)) {
              info.reason = "stabilizing";
              return;
            }
            confirmedSubset = true;
          }
          const { policy, ...selected } = tactics.decide(members, now,
            { epoch: this.epoch, generation: this.generation + 1 });
          Object.assign(strategy, selected);
          Object.assign(info, strategy);
          if (policy === "free") info.reason = "free";
        })) info.reason = "tactics_busy";
      }
      const lastSeen = Math.min(...Object.values(members).map(s => s.stamp));
      if (plan) {
        if (!isDeepStrictEqual(identities, plan.identities)) {
          const previous = Object.keys(plan.identities);
          const sameMembers = previous.length === candidates.length && previous.every(bot => members[bot]);
          info.reason = previous.map(bot => bots[bot]?.reason).find(Boolean)
            ?? (sameMembers ? "identity_changed" : "members_changed");
        } else if (info.reason === "incomplete") {
          info.reason = now - plan.lastSeen <= FRESH ? null : "observation_stale";
        } else if (!info.reason) {
          if (!isDeepStrictEqual(strategy, plan.strategy)) info.reason = "strategy_changed";
          else if (!isDeepStrictEqual(ranges, plan.ranges)) info.reason = "bounds_conflict";
          else plan.lastSeen = lastSeen;
        }
        if (!info.reason) info.reason = this.advance(plan, now);
      } else {
        const busy = draining.has(group) || candidates.some(bot =>
          this.draining[bot] || Object.values(this.plans).some(p => p.identities[bot]));
        if (busy || info.reason) {
          if (info.reason !== "stabilizing") delete this.probes[group];
          if (busy) Object.assign(info, { phase: "detaching", reason: "previous_lease" });
          continue;
        }
        plan = new Plan(this.generation + 1, identities, ranges, now, lastSeen, strategy);
        const [count, retry] = this.failures[plan.key] ?? [0, 0];
        if (count === 3 || retry > now) {
          info.reason = count === 3 ? "paused" : "backoff";
          info.failures = count;
          info.retry_ms = count === 3 ? null : retry;
          continue;
        }
        if (!sameProbe || (!confirmedSubset && !isDeepStrictEqual(strategy, probe.strategy))) {
          this.probes[group] = { identities, ranges, members, strategy };
          info.reason = "stabilizing";
          continue;
        }
        if (!advanced(members, probe.members)) {
          info.reason = "stabilizing";
          continue;
        }
        delete this.probes[group];
        this.generation++;
        this.plans[group] = plan;
        this.event(now, plan, "attaching", { members: identities, ranges, ...strategy });
        if (this.link) {
          info.reason = this.link.begin(this.epoch, plan.generation, members, strategy.partyRef!, strategy.rosterVersion!);
        }
        if (!info.reason) info.reason = this.publish(plan, "hold", now);
      }
      if (info.reason) {
        this.detach(group, now, info.reason);
        info.phase = "detaching";
        continue;
      }
      details[group] = {
        ...info, ...plan.strategy, phase: plan.phase, generation: plan.generation, since_ms: plan.since, waiting: plan.waiting(),
        sent: { ...plan.sent }, confirmed: { ...plan.confirmed }, renewals: plan.renewals, ranges: plan.ranges,
      };
    }
    if (preview) return { bots, groups: details };
    const updated = this.link?.tactics.tryUpdate(now, tactics => tactics.finish(now));
    return { epoch: this.epoch, heartbeat_ms: now, bots, groups: details, draining: { ...this.draining },
      ...(updated === false ? { tactics_busy: true } : {}),
      writer: this.link ? "bot-link" : "file" };
  }

  status(now: number): FleetState {
    const state = this.store.loadState();
    const { groups, bots } = this.scan(now, state);
    if (!state) return { bots, groups: {}, age_ms: null };
    const age = state.heartbeat_ms === undefined ? null : now - state.heartbeat_ms;
    for (const [group, info] of Object.entries(state.groups)) {
      if (info.phase !== "steady" && info.phase !== "positioning") continue;
      const members = groups[group] ?? {};
      const { sent, confirmed } = info;
      let reason: string | null;
      if (age === null || age < 0 || age > FRESH || state.stopped) {
        reason = "heartbeat_stale";
      } else if (!sent || !confirmed || info.candidates.length !== Object.keys(members).length ||
                 Object.keys(confirmed).length !== info.candidates.length || Object.keys(confirmed).some(bot => !members[bot])) {
        reason = "members_changed";
      } else if (Object.values(confirmed).some(msg => msg.lease_until_ms <= now + MARGIN)) {
        reason = "lease_expired";
      } else {
        const groupingNow = grouping(members);
        reason = groupingNow.reason;
        if (!reason && !isDeepStrictEqual(info.ranges, groupingNow.ranges)) reason = "bounds_conflict";
        for (const [bot, sample] of Object.entries(members)) {
          const ack = sample.applied;
          const prior = state.bots?.[bot];
          if (!prior?.sample_seq || prior.session_id !== sample.session || prior.reason ||
              sent[bot]?.phase !== "active" || confirmed[bot].phase !== "active" ||
              !sameIdentity(sent[bot], sample.identity) || !sameIdentity(confirmed[bot], sample.identity) ||
              !activeReceipt(prior.applied, confirmed[bot]) || !activeReceipt(ack, confirmed[bot], sent[bot])) {
            reason = "unconfirmed";
            break;
          }
          if (ack?.result === "positioning") info.phase = "positioning";
        }
      }
      if (reason) {
        info.phase = "unknown";
        info.reason = reason;
      }
    }
    return { ...state, age_ms: age, bots };
  }

  shutdown(now: number): void {
    const plans = Object.values(this.plans);
    for (const plan of plans) {
      for (const [bot, msg] of Object.entries(plan.sent)) this.release(bot, msg, now);
      this.link?.retire(plan.generation);
    }
    this.store.saveState({ epoch: this.epoch, heartbeat_ms: now, stopped: true, groups: {}, bots: {}, draining: this.draining });
    for (const plan of plans) this.event(now, plan, "detaching", { reason: "shutdown", renewals: plan.renewals });
  }
}
