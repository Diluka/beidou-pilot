import { randomUUID } from "node:crypto";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";
import type { FleetInput } from "../coop/dispatch.ts";
import { MissionEngine, contextFor, sameSource, type Mission, type Plan } from "../coop/mission/index.ts";
import type { CoopMessage } from "../coop/protocol.ts";
import { HuntTactics } from "../coop/tactics/index.ts";
import type { Members } from "./engine.ts";
import { POLL, type Ack, type Assignment } from "./protocol.ts";
import type { FleetStore } from "./store.ts";

type Peer = { serverId: string; capabilities: string[]; state?: CoopMessage<"state.update"> };

// Keep receiving snapshots even while an independent CLI owns the lock. A new
// connection is a new Peer, including when the native instance did not change.
export class Observers {
  readonly peers = new Map<string, Peer>();
  receive(input: Exclude<FleetInput, { event: "assignment.result" }>) {
    if (input.event === "disconnect") {
      this.peers.delete(input.bot);
      return;
    }
    const { environment, workbench } = input.message.source;
    const bot = `${environment}/${workbench}`;
    if (input.event === "session.hello") {
      this.peers.set(bot, { serverId: input.serverId, capabilities: input.message.payload.capabilities });
    } else {
      const peer = this.peers.get(bot);
      if (peer && (!peer.state || !sameSource(peer.state.source, input.message.source) ||
          input.message.sequence > peer.state.sequence)) peer.state = input.message;
    }
  }
}

type Route = { peer: Peer; assignmentId: string; generation: number; pending?: Plan };

export class HuntLink {
  readonly tactics: HuntTactics;
  private readonly engine: MissionEngine;
  private readonly missions = new Map<number, Mission>();
  private readonly routes = new Map<string, Route>();
  private readonly retiring = new Set<number>();
  private readonly committed = new Map<string, CoopMessage<"assignment.result">>();
  private readonly store: FleetStore;
  private readonly observers: Observers;
  private readonly post: (plan: Plan) => void;
  private sequence = 0;

  constructor(root: string, store: FleetStore, observers: Observers, post: (plan: Plan) => void, clock = Date.now) {
    this.store = store;
    this.observers = observers;
    this.post = post;
    const directory = path.dirname(process.env.BEIDOU_WEB_SESSION_FILE ?? path.join(root, "private", "sessions.json"));
    this.engine = new MissionEngine(path.join(directory, `hunt-${store.environment}.sqlite`), store.environment, clock);
    try {
      for (const m of this.engine.active()) this.engine.finish(m, "cancelled");
      this.tactics = new HuntTactics(root, store.environment);
    } catch (error) {
      this.engine.close();
      throw error;
    }
  }

  compare(members: Members, now: number): string | null {
    for (const [bot, sample] of Object.entries(members)) {
      const peer = this.observers.peers.get(bot);
      const state = peer?.state;
      if (!peer || !state || state.expiresAt <= now || state.observedAt > now) return "link_offline";
      if (!["assignment.update", "assignment.cancel", "assignment.result"].every(c => peer.capabilities.includes(c))) {
        return "unsupported_capability";
      }
      const route = this.routes.get(bot);
      const { coordination: c, sceneGeneration, mapId } = state.payload;
      const id = sample.identity;
      if ((route && route.peer !== peer) || state.source.sessionId !== id.session_id ||
          state.source.characterId !== id.character_id || !c.eligible || c.policy !== "auto" ||
          c.party_status !== "joined" || c.request_id !== id.request_id || c.goal_id !== id.goal_id ||
          c.party_id !== id.party_id || c.party_generation !== id.party_generation ||
          mapId !== id.map_id || sceneGeneration !== id.scene_generation ||
          c.terrain_left !== sample.bounds[0] || c.terrain_right !== sample.bounds[1] ||
          !isDeepStrictEqual(c.party_member_ids?.slice().sort(), sample.roster.slice().sort())) return "link_mismatch";
      if (sample.advisory_version !== c.advisory_version) delete sample.advisory_version;
      if (sample.platform_version !== c.platform_version || sample.terrain_version !== c.terrain_version) {
        delete sample.platform_version;
        delete sample.terrain_version;
      }
      // The link mirrors the file's sequence and timestamp. Remember the newer edge
      // as the start of a probe: a lagging channel catching up is not a second sample.
      sample.newest = { stamp: Math.max(sample.stamp, state.observedAt), seq: Math.max(sample.seq, state.sequence) };
      sample.stamp = Math.min(sample.stamp, state.observedAt);
      sample.seq = Math.min(sample.seq, state.sequence);
    }
    return null;
  }

  receipt(bot: string): Ack | null {
    return this.observers.peers.get(bot)?.state?.payload.coordination.applied ?? null;
  }

  begin(epoch: string, generation: number, samples: Members, partyRef: string, rosterVersion: number) {
    const groupId = randomUUID();
    const members = Object.entries(samples).map(([bot, { identity }]) => ({
      source: this.observers.peers.get(bot)!.state!.source, characterId: identity.character_id,
      groupId, viewId: randomUUID(), mapId: identity.map_id, sceneGeneration: identity.scene_generation,
    }));
    const spec = { missionId: randomUUID(), stageId: "hunt", kind: "hunt", partyRef, rosterVersion, members,
      partyId: Object.values(samples)[0].identity.party_id, required: [], subjects: [] };
    const m = this.engine.start(this.engine.create(spec), members);
    this.missions.set(generation, m);
    const participants = members.map(member => member.characterId).sort((a, b) => a - b).join(",");
    // Install all grants before the first hold. A grant contains no action or
    // range. The sole executable assignment arrives via the authenticated link.
    for (const member of members) {
      const bot = `${m.environment}/${member.source.workbench}`;
      const peer = this.observers.peers.get(bot)!;
      const assignmentId = randomUUID();
      try {
        this.store.transfer(bot, JSON.stringify({ serverId: peer.serverId, target: member.source, epoch, generation,
          assignmentId, context: contextFor(m, member), participants, identity: samples[bot].identity }));
      } catch (error) {
        // A disappearing workbench must not interrupt unrelated parties. No
        // assignment has left this worker, even for previously granted peers.
        this.store.event({ event: "write_failed", bot, epoch, generation, time_ms: m.changedAt, error: String(error) });
        return "write_failed";
      }
      this.routes.set(bot, { peer, generation, assignmentId });
    }
    return null;
  }

  send(assignment: Assignment) {
    const { bot_id: bot, generation, issued_ms: observedAt, lease_until_ms: expiresAt } = assignment;
    const route = this.routes.get(bot)!;
    const m = this.missions.get(generation)!;
    const member = m.members.find(item => item.characterId === assignment.character_id)!;
    const updated = this.engine.assign(m, [{ v: 1, messageId: randomUUID(), sequence: ++this.sequence,
      observedAt, expiresAt, source: { environment: m.environment, serverId: route.peer.serverId },
      target: member.source!, context: contextFor(m, member), payload: { assignmentId: route.assignmentId, assignment } }]);
    this.missions.set(generation, updated);
    if (assignment.phase !== "release") route.pending = updated.outbox[0];
    this.post(updated.outbox[0]);
  }

  // A transport send is not a receipt. If the authorized writer still has the preceding
  // revision after one poll, repeat the exact envelope once. Never move either deadline.
  retryMissing(bot: string, now: number) {
    const route = this.routes.get(bot);
    const plan = route?.pending;
    if (!route || !plan || now - plan.observedAt < POLL) return;
    delete route.pending;
    if (route.peer !== this.observers.peers.get(bot) || plan.expiresAt <= now) return;
    let published;
    try {
      published = this.store.residual(bot, now);
    } catch (error) {
      this.store.event({ event: "redelivery_skipped", reason: "read_failed", bot, time_ms: now, error: String(error) });
      return;
    }
    const next = plan.payload.assignment;
    if (published === "invalid" || (published && (published.epoch !== next.epoch ||
        published.generation !== next.generation || published.revision >= next.revision || published.phase === "release"))) return;
    this.store.event({ event: "redelivery", bot, epoch: next.epoch, generation: next.generation,
      revision: next.revision, time_ms: now });
    this.post(plan);
  }

  result(message: CoopMessage<"assignment.result">) {
    const { generation, bot_id: bot, phase, revision, epoch } = message.payload.assignment;
    if (isDeepStrictEqual(this.committed.get(bot), message)) return { ok: true, code: "duplicate" };
    const m = this.missions.get(generation);
    if (!m || m.missionId !== message.context.missionId || (this.retiring.has(generation) && phase !== "release")) {
      return { ok: false, code: "stale_assignment" };
    }
    try {
      this.missions.set(generation, this.engine.result(m, message));
    } catch (error) {
      if (!(error instanceof Error) || !["identity_mismatch", "stale_assignment", "stale_attempt"].includes(error.message)) throw error;
      this.store.event({ event: "ignored_result", reason: error.message, generation, time_ms: Date.now() });
      return { ok: false, code: error.message };
    }
    this.committed.set(bot, message);
    if (phase === "release") this.store.event({ event: "release_result", epoch, generation, revision, bot,
      result: message.payload.result, time_ms: message.observedAt });
    return { ok: true };
  }

  retire(generation: number) {
    this.retiring.add(generation);
    for (const [bot, route] of this.routes) if (route.generation === generation) this.routes.delete(bot);
  }

  released(assignment: Assignment): boolean {
    const receipt = this.committed.get(assignment.bot_id);
    return receipt?.payload.result === "released" && isDeepStrictEqual(receipt.payload.assignment, assignment);
  }

  finishDrained(now: number) {
    for (const generation of this.retiring) {
      const m = this.missions.get(generation)!;
      if (m.assignments.some(({ payload: { assignment }, expiresAt }) =>
        assignment.phase === "release" && expiresAt > now && !this.released(assignment))) continue;
      this.engine.finish(m, "cancelled");
      this.missions.delete(generation);
      this.retiring.delete(generation);
    }
    for (const [bot, message] of this.committed) if (message.expiresAt <= now) this.committed.delete(bot);
  }

  close() {
    this.engine.close();
    this.tactics.close();
  }
}
