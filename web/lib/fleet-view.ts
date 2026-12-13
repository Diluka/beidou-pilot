import type { Band, Environment, Phase } from "./fleet/protocol.ts";

// Read-only projection. No request IDs, session IDs, raw messages or paths in the browser.
export type FleetView = {
  environment: Environment;
  enabled: boolean; // Web hosting is configured for this environment.
  owner: "web" | "cli" | null;
  service: "online" | "stopped" | "stale" | "absent" | "error";
  error: string | null; // Operator-facing text, never an exception or a path.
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
    band: Band | null; // Confirmed only; never inferred from a preview.
    leaseMs: number | null;
  }[];
};
