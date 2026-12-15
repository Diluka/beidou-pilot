import type { Environment } from "../../fleet/protocol.ts";
import { readPreview } from "../preview/index.ts";
import type { CoopStore } from "../store.ts";
import { TacticsStore } from "./store.ts";

const running = new Set<string>();

// No HTTP reader drives the computation; no Redis call runs on the lease renewal thread.
export async function refreshTactics(root: string, environment: Environment, store: Pick<CoopStore, "eval">) {
  const key = `${root}:${environment}`;
  if (running.has(key)) return;
  const tactics = new TacticsStore(root, environment);
  running.add(key);
  try {
    const now = Date.now();
    for (const team of tactics.current(now)) {
      const members = team.members.map(({ name, identity: id }) => ({
        name, characterId: id.character_id, partyId: id.party_id, mapId: id.map_id, sceneGeneration: id.scene_generation,
        partyGeneration: id.party_generation, sessionId: id.session_id,
      }));
      const preview = await readPreview(store, environment, members, now, team.plan.policy, team.plan.since,
        team.plan.trial === true);
      tactics.record(team, preview, now);
    }
  } finally {
    tactics.close();
    running.delete(key);
  }
}
