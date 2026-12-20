import type { CoopMessage } from "./protocol.ts";

type Snapshot = CoopMessage<"state.update">;
export type SharedAdvice = {
  kind: "shared"; forMessage: string; peerId: number; observedAt: number; expiresAt: number;
};

// Only validated state publications reach here. Never use presence or arrival time as evidence.
export function partyObservation(state: Snapshot) {
  const { coordination: c } = state.payload;
  const roster = c.party_member_ids;
  if (c.policy !== "auto" || c.party_status !== "joined" || !c.party_id || !c.party_generation ||
      !roster?.includes(c.character_id) || new Set(roster).size !== roster.length ||
      !c.players_complete || !c.visible_ids) return;
  return { state, roster: roster.toSorted((a, b) => a - b).join(","), visible: c.visible_ids };
}

export function candidate(state: Snapshot) {
  const { coordination: c } = state.payload;
  if (!c.eligible || !c.request_id || !c.goal_id || c.terrain_left == null || c.terrain_right == null ||
      c.terrain_left >= c.terrain_right ||
      (c.applied && c.applied.result !== "released" && c.applied.result !== "expired" &&
        !(c.applied.result === "rejected" && typeof c.applied.lease_until_ms === "number" &&
          c.applied.lease_until_ms <= state.observedAt))) return;
  return partyObservation(state);
}

export function seesOnce(visible: number[], id: number) {
  const index = visible.indexOf(id);
  return index >= 0 && index === visible.lastIndexOf(id);
}

export type Observation = NonNullable<ReturnType<typeof partyObservation>>;

export function sharedAdvice(self: Observation, peers: Iterable<{ observation?: Observation }>, now: number,
  current?: (state: Snapshot, now: number) => boolean): SharedAdvice | undefined {
  const { source, payload, messageId, expiresAt, observedAt } = self.state;
  if (observedAt > now || expiresAt <= now) return;
  const c = payload.coordination;
  let nearest: SharedAdvice | undefined;
  let distance = Infinity;
  for (const { observation: peer } of peers) {
    if (!peer || peer.roster !== self.roster) continue;
    const other = peer.state;
    const peerId = other.source.characterId;
    const p = other.payload.coordination;
    if (other.source.environment !== source.environment || peerId === source.characterId ||
        other.observedAt > now || other.expiresAt <= now || other.payload.mapId !== payload.mapId ||
        p.party_id !== c.party_id || p.terrain_left !== c.terrain_left || p.terrain_right !== c.terrain_right ||
        (p.terrain_version && c.terrain_version && p.terrain_version !== c.terrain_version) ||
        !seesOnce(self.visible, peerId) || !seesOnce(peer.visible, source.characterId) ||
        (current && !current(other, now))) continue;
    const d = (other.payload.x - payload.x) ** 2 + (other.payload.y - payload.y) ** 2;
    if (d < distance || (d === distance && nearest && peerId < nearest.peerId)) {
      distance = d;
      nearest = { kind: "shared", forMessage: messageId, peerId, observedAt: other.observedAt,
        expiresAt: Math.min(expiresAt, other.expiresAt) };
    }
  }
  return nearest;
}
