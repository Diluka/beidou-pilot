import { seesOnce, type Observation } from "./advice.ts";
import type { BotSource, CoopMessage } from "./protocol.ts";

type Snapshot = CoopMessage<"state.update">;
export type SupportReply = { forMessage: string; peers: Snapshot[] };
export type SupportVisible = (state: Snapshot, now: number) => {
  advanced: boolean; battlefield: boolean; intent: boolean; sees(id: number): boolean;
} | undefined;
type Session = { source: BotSource; support?: Observation };

// A connected session can disambiguate an identity, never attest to activity or freshness.
export function supportPeers(self: Observation, sessions: Iterable<Session>, now: number, visible?: SupportVisible, fieldAfter?: number): Snapshot[] {
  const { source, payload, observedAt, expiresAt } = self.state;
  if (!visible || observedAt > now || expiresAt <= now) return [];
  const local = [...sessions].filter(s => s.source.environment === source.environment);
  const unique = (bot: BotSource) => !local.some(({ source: other }) => other.workbench !== bot.workbench &&
    (other.characterId === bot.characterId || other.sessionId === bot.sessionId));
  if (!unique(source)) return [];
  const latest = visible(self.state, now);
  if (!latest || latest.advanced) return [];
  const peers: Snapshot[] = [];
  for (const { support: peer } of local) {
    if (!peer || peer.roster !== self.roster) continue;
    const state = peer.state;
    const id = state.source.characterId;
    if (id === source.characterId || state.observedAt > now || state.expiresAt <= now ||
        state.payload.mapId !== payload.mapId || state.payload.coordination.party_id !== payload.coordination.party_id ||
        !seesOnce(self.visible, id) || !seesOnce(peer.visible, source.characterId) || !latest.sees(id) || !unique(state.source)) continue;
    const other = visible(state, now);
    if (!other?.sees(source.characterId)) continue;
    // A receipt may still describe a previous party. Forward only the evidence needed by the reader.
    const { battlefield, intent, ...report } = state.payload;
    const share = latest.battlefield && other.battlefield && battlefield && battlefield.terrain === payload.battlefield?.terrain &&
      (fieldAfter === undefined || state.observedAt > fieldAfter);
    const sharedIntent = share && other.intent ? intent : undefined;
    const { schema, sample_seq, character_id, policy, eligible, party_status, party_id, party_generation,
      party_member_ids, players_complete, visible_ids, terrain_version, platform_version } = report.coordination;
    peers.push({ ...state, payload: { ...report, ...(share && { battlefield }), ...(sharedIntent && { intent: sharedIntent }), coordination: {
      schema, sample_seq, character_id, policy, eligible, party_status, party_id, party_generation,
      party_member_ids, players_complete, visible_ids,
      ...(share && { terrain_version }), ...(share && platform_version && { platform_version }),
      ...(sharedIntent && { request_id: sharedIntent.request_id, goal_id: sharedIntent.goal_id }),
    } } });
  }
  return peers;
}
