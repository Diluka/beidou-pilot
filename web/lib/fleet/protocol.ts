// Keep the schema-2 keys used by Lua on disk, including the per-client party generation.
export type Environment = "dev" | "live";
export const POLL = 500, FRESH = 2500, LEASE = 8000, MARGIN = 1500;

export function webEnabled(environment: Environment) {
  return (environment === "live" ? process.env.BEIDOU_FLEET_LIVE : process.env.BEIDOU_FLEET_DEV) === "1";
}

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

export type Assignment = Identity & Band & {
  schema: 2;
  bot_id: string;
  participants: string;
  epoch: string;
  generation: number;
  revision: number;
  phase: "hold" | "active" | "release";
  issued_ms: number;
  lease_until_ms: number;
};
export type Ack = Record<string, unknown> & { result?: string; reason?: string | null };
export type Sample = {
  session: string; seq: number; stamp: number; reason: string | null; applied: Ack | null;
  identity?: Identity; bounds?: [number, number]; peers?: number[]; roster?: number[];
};

export type BotInfo = Partial<Identity> & {
  age_ms: number | null; reason: string | null; applied: Ack | null; sample_seq?: number;
};
export type Phase = "standby" | "attaching" | "activating" | "positioning" | "steady" | "detaching" | "unknown";
export type GroupInfo = {
  phase: Phase; reason: string | null; candidates: string[]; ranges: Record<string, Band>;
  generation?: number; since_ms?: number; waiting?: Record<string, number>; renewals?: number;
  sent?: Record<string, Assignment>; confirmed?: Record<string, Assignment>;
  failures?: number; retry_ms?: number | null;
};
export type FleetState = {
  bots: Record<string, BotInfo>; groups: Record<string, GroupInfo>;
  epoch?: string; heartbeat_ms?: number; age_ms?: number | null; stopped?: boolean;
  draining?: Record<string, Assignment | { lease_until_ms: number }>;
  owner?: "web" | "cli";
};
