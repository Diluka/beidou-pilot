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
      // HTTP can change the preference one tick before the worker replaces the suggestion.
      if (team.plan.advisory && team.policy !== "auto") continue;
      const members = team.members.map(({ name, identity: id }) => ({
        name, characterId: id.character_id, partyId: id.party_id, mapId: id.map_id, sceneGeneration: id.scene_generation,
        partyGeneration: id.party_generation, sessionId: id.session_id,
      }));
      const { plan } = team;
      const { platforms } = plan;
      const preview = await readPreview(store, environment, members, now, plan.policy, plan.since,
        plan.trial === true, team.policy === "auto" ? {
          advisory: plan.advisory, profile: plan.auto?.profile, baseline: plan.auto?.baseline, adopted: plan.auto?.adopted,
          platforms: platforms && Object.fromEntries(team.members.map(({ name }) => [name, platforms[`${environment}/${name}`]])),
        } : undefined, plan.window);
      tactics.record(team, preview, now);
    }
  } finally {
    tactics.close();
    running.delete(key);
  }
}
