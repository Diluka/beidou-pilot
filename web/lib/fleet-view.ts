import type { Band, Environment, Phase } from "./fleet/protocol.ts";
import type { TacticsView } from "./coop/tactics/store.ts";

// Read-only projection. No request IDs, session IDs, raw messages or paths in the browser.
export type FleetView = {
  environment: Environment;
  owner: "web" | "cli" | null;
  service: "online" | "stopped" | "stale" | "absent" | "error";
  error: string | null; // Operator-facing text, never an exception or a path.
  tactics?: TacticsView[];
  partyNames: Record<number, string>;
  ageMs: number | null;
  validForMs: number;
  groups: {
    partyId: number; mapId: number; phase: Phase; reason: string | null;
    generation: number | null; renewals: number; durationMs: number | null;
    candidates: string[]; waiting: string[]; retryInMs: number | null;
  }[];
  bots: {
    id: string; characterId: number | null; partyId: number | null; mapId: number | null;
    ageMs: number | null; reason: string | null;
    result: "hold" | "positioning" | "active" | null;
    advisory?: true;
    band: Band | null; // Confirmed only; never inferred from a preview.
    platform?: { terrain_version: string; platforms: string };
    leaseMs: number | null;
  }[];
};
