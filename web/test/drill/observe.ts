import { barrierOpen, contextFor, MissionEngine, sameSource, type Member, type Mission } from "../../lib/coop/mission/index.ts";
import type { CoopMessage } from "../../lib/coop/protocol.ts";

export type State = CoopMessage<"state.update">;
type Station = { x: number; y: number };
const HOME = 100000000;
const labels = ["A", "B"];

// Only gateway-validated snapshots enter this observer. No downlink, executor or game input.
export function observe(engine: MissionEngine, names: string[], stations: Station[] = [], clock = Date.now) {
  const latest = new Map<string, State>();
  let mission: Mission | undefined;
  let generations: number[] = [];
  let splitConfirmed = false;
  let phase = "waiting";
  let scene = 0;
  let invalidated = false;
  let candidate: State[] = [];

  function report(event: string, pair: State[]) {
    const m = mission!;
    const at = clock();
    const open = barrierOpen(m, at);
    return {
      event, at, missionId: m.missionId, stageId: m.stageId, version: m.version, attempt: m.attempt,
      status: m.status, open, stations,
      validUntil: open ? Math.min(...m.readiness.map(r => r.expiresAt), m.members[0].scene!.expiresAt) : undefined,
      members: m.members.map((member, i) => ({
        role: labels[i], group: member.groupId, scene: contextFor(m, member).sceneId,
        map: member.mapId, generation: member.sceneGeneration, observedAt: pair[i]?.observedAt,
        x: pair[i]?.payload.x, y: pair[i]?.payload.y, sequence: pair[i]?.sequence,
        seesPeer: pair[i]?.payload.coordination.visible_ids?.includes(m.members[1 - i].characterId),
        playersComplete: pair[i]?.payload.coordination.players_complete,
      })),
    };
  }

  function withdraw(reason: string) {
    if (!mission || (phase === "waiting" && !invalidated)) return;
    phase = "waiting";
    mission = invalidated ? engine.finish(mission, "cancelled") : engine.pause(mission);
    return report(reason, []);
  }

  function disconnect(name: string) {
    if (!invalidated && latest.delete(name)) return withdraw("disconnected");
  }

  function update(state: State) {
    const now = clock();
    const { source, sequence, observedAt } = state;
    const index = names.indexOf(source.workbench);
    if (invalidated || index < 0 || source.environment !== "dev" || observedAt > now || state.expiresAt <= now) return;
    const previous = latest.get(source.workbench);
    if (previous && sameSource(previous.source, source) && sequence <= previous.sequence) return;
    const c = state.payload.coordination;
    if (mission && (!sameSource(mission.members[index].source!, source) || (c.party_status !== "unknown" &&
      (c.party_id !== mission.partyId || c.party_generation !== generations[index])))) {
      invalidated = true;
      return withdraw("identity_changed");
    }
    latest.set(source.workbench, state);
    const a = latest.get(names[0]), b = latest.get(names[1]);
    if (!a || !b || a.expiresAt <= now || b.expiresAt <= now) return withdraw("expired");
    const pair = [a, b];
    const ids = pair.map(s => s.source.characterId);
    const partyId = a.payload.coordination.party_id;
    if (ids[0] === ids[1] || !partyId || !pair.every(s => {
      const p = s.payload.coordination;
      return p.party_status === "joined" && p.party_id === partyId && p.party_generation &&
        p.party_member_ids?.length === 2 && ids.every(id => p.party_member_ids!.includes(id));
    })) return withdraw("roster_unverified");

    const together = pair.every(({ payload: p }, i) => p.mapId === HOME && p.coordination.players_complete &&
      p.coordination.visible_ids?.includes(ids[1 - i]));
    const split = a.payload.mapId === HOME && b.payload.mapId !== HOME;
    if (!together && !split) return withdraw("scene_unverified");
    if (!mission && !together) return;
    const next = split ? "split" : splitConfirmed ? "assembly" : "formed";
    if (!mission || next !== phase || mission.members.some((m, i) => m.mapId !== pair[i].payload.mapId ||
      m.sceneGeneration !== pair[i].payload.sceneGeneration || (m.scene && m.scene.expiresAt <= now))) {
      phase = next;
      candidate = [];
      scene++;
      const members: Member[] = pair.map(({ source, payload }, i) => ({
        characterId: source.characterId, source, groupId: split ? labels[i] : "pair", viewId: `v${scene}-${labels[i]}`,
        mapId: payload.mapId, sceneGeneration: payload.sceneGeneration,
        // Public-map evidence only. Each ready expires with its original snapshot; never infer a PQ instance.
        scene: together ? { sceneId: `c${scene}`, world: "unknown", channel: -1,
          instanceEvidence: "public-map-mutual-visibility", expiresAt: now + 60_000 } : undefined,
      }));
      if (!mission) {
        generations = pair.map(s => s.payload.coordination.party_generation!);
        mission = engine.start(engine.create({ missionId: "m1", partyId, partyRef: "p1", rosterVersion: 1,
          members, stageId: "search", required: ids, subjects: [] }), members);
      } else if (mission.status === "paused") {
        mission = engine.start(engine.reconcile(mission), members);
      } else {
        mission = engine.regroup(mission, members);
      }
      return report(phase, pair);
    }
    if (observedAt < mission.verifiedAt) return;
    const { mapId, sceneGeneration, x, y } = state.payload;
    const context = contextFor(mission, mission.members[index]);
    const envelope = { v: 1 as const, source, context, observedAt, sequence, expiresAt: state.expiresAt };
    if (split && !splitConfirmed) {
      const messageId = `map-${index}-${sequence}`;
      mission = engine.fact(mission, { ...envelope, messageId,
        payload: { kind: "scene.map", subject: "map", basis: "direct", value: mapId, mapId, sceneGeneration } });
      splitConfirmed = mission.members.every(m => mission!.facts.some(f => f.context.sceneId === m.viewId &&
        f.source.characterId === m.characterId && f.payload.value === m.mapId && f.expiresAt > now));
      if (splitConfirmed) return report("split_confirmed", pair);
    }
    if (phase !== "assembly") return;
    if (!stations.length) {
      // The first observation after a map change can still show a falling character.
      if (!candidate.length || candidate.some(({ payload: p, expiresAt }, i) => expiresAt <= now ||
          p.x !== pair[i].payload.x || p.y !== pair[i].payload.y)) {
        candidate = pair;
        return;
      }
      if (candidate.some((s, i) => pair[i].sequence <= s.sequence) ||
          (Math.abs(a.payload.x - b.payload.x) <= 48 && Math.abs(a.payload.y - b.payload.y) <= 48)) return;
      stations = pair.map(({ payload: { x, y } }) => ({ x, y }));
      return report("stations_frozen", pair);
    }
    const wasOpen = barrierOpen(mission, now);
    const ready = Math.abs(x - stations[index].x) <= 24 && Math.abs(y - stations[index].y) <= 24;
    mission = engine.ready(mission, { ...envelope, messageId: `ready-${index}-${sequence}`,
      payload: { barrierId: mission.stageId, ready, mapId, sceneGeneration } });
    if (barrierOpen(mission, now) !== wasOpen) return report(ready ? "ready" : `${labels[index]}_left`, pair);
  }

  return { update, disconnect };
}
