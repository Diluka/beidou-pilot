// Keep the schema-2 keys used by Lua on disk, including the per-client party generation.
export type Environment = "dev" | "live";
export const POLL = 500, FRESH = 2500, LEASE = 8000, MARGIN = 1500;

export type Identity = {
  session_id: string;
  character_id: number;
  request_id: string;
  goal_id: string;
  map_id: number;
  scene_generation: number;
  party_id: number;
  party_generation: number;
};

export type Band = { x_min: number; x_max: number; x_max_inclusive: boolean; assist_px: number };
export const EMPTY: Band = { x_min: 0, x_max: 0, x_max_inclusive: false, assist_px: 0 };

export type Platform = { terrain_version: string; platforms: string };
export type Assignment = Identity & {
  bot_id: string;
  participants: string;
  epoch: string;
  generation: number;
  revision: number;
  issued_ms: number;
  lease_until_ms: number;
} & ((Band & { schema: 2; phase: "hold" | "release"; advisory?: never }) |
  ({ phase: "active"; advisory?: true } & ((Band & { schema: 2 }) | (Platform & { schema: 3 }))));
export function validAdvisory(value: Record<string, unknown>) {
  return !("advisory" in value) || (value.phase === "active" && value.advisory === true && value.result !== "positioning");
}
export type Ack = Record<string, unknown> & { result?: string; reason?: string | null };
export type Sample = {
  session: string; seq: number; stamp: number; reason: string | null; applied: Ack | null;
  identity?: Identity; bounds?: [number, number]; peers?: number[]; roster?: number[];
  // A local Hunt can still be present without execution feedback. Never use it as a grant identity.
  interrupted?: Omit<Identity, "goal_id"> & { goal_id?: string };
  newest?: { stamp: number; seq: number };
  platform_version?: number; terrain_version?: string; advisory_version?: 1;
};

export type BotInfo = Partial<Identity> & {
  age_ms: number | null; reason: string | null; applied: Ack | null; sample_seq?: number;
};
export type Phase = "standby" | "attaching" | "activating" | "positioning" | "steady" | "detaching" | "unknown";
export type GroupInfo = {
  phase: Phase; reason: string | null; candidates: string[]; ranges: Record<string, Band>;
  generation?: number; since_ms?: number; waiting?: Record<string, number>; renewals?: number;
  sent?: Record<string, Assignment>; confirmed?: Record<string, Assignment>;
  platforms?: Record<string, Platform>; partyRef?: string; rosterVersion?: number;
  failures?: number; retry_ms?: number | null;
};
export type FleetState = {
  bots: Record<string, BotInfo>; groups: Record<string, GroupInfo>;
  tactics_busy?: true;
  epoch?: string; heartbeat_ms?: number; age_ms?: number | null; stopped?: boolean;
  draining?: Record<string, Assignment | { lease_until_ms: number }>;
  owner?: "web" | "cli";
  writer?: "bot-link" | "file";
};
