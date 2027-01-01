import type { CombatReport } from "./hunt-team.ts";

// Private per-workbench log format. A line is a point-in-time observation, not a delta.
export type HuntMode = "solo" | "party" | "coordinated" | "unknown";
export type HuntPhase = "fight" | "travel" | "wait" | "paused" | "unknown";
// A bounded projection of the current actor's comparable heat cells, not a stream of entities.
export type HuntHeatCell = [
  platform: number, left: number, rightExclusive: number,
  expMs: number, received: number, hpMs: number, hpDown: number, mobMs: number, mobCountMs: number,
  lastExpMs: number, lastHpMs: number, lastMobMs: number, recentMobMs: number, recentMobCountMs: number,
];
export type HuntHeat = {
  from_ms: number; to_ms: number;
  other_players: "none" | "seen" | "incomplete";
  party_relation: "teammate" | "non_teammate" | "mixed" | "unknown";
  exp_sharing: "unknown";
  cells: HuntHeatCell[];
};
export type Assist = {
  cast: number; elapsed_ms: number; skill: number; target: number;
  kind: "restore_hp" | "attribute" | "cleanse"; status: "submitted" | "observed" | "unchanged" | "unknown";
  dispatched?: boolean; hp_before?: number; hp_after?: number; missing_hp?: number;
  hunting_before?: boolean; hunting_after?: boolean; rejected?: string;
  before_seq?: number; after_seq?: number; before_ms?: number; after_ms?: number; mp_cost?: number;
  target_scene?: number; target_session?: string; target_party_generation?: number;
};
export type Verdict = {
  mode: "select" | "travel" | "fight";
  elapsed_ms: number; version: number; reason: "keep_work" | "support_here" | "keep_cost" | "confirm_backlog" | "redistribute";
  platform: number; left: number; covered: number; remaining: number; support: number; out_ms: number; back_ms: number;
  to?: number; to_left?: number; new_covered?: number; new_remaining?: number; new_support?: number;
  new_out_ms?: number; new_back_ms?: number; gain_ms?: number;
};
export type HuntAttack = [seq: number, atMs: number, skillId: number, damage: number,
  hits: number, misses: number, targets: number, unknownSegments: number];
export type HuntSample = {
  schema: 1; run: string; seq: number; ts_ms: number; elapsed_ms: number; wall_precision_ms?: 1000;
  character_id: number; map_id: number; scene_generation: number;
  end_reason?: string; // Terminal marker only. No metrics on that line.
  phase?: HuntPhase; mode?: HuntMode; party_id?: number; party_generation?: number;
  party_members?: number[]; channel?: number; map_name?: string; skill_name?: string;
  combat?: { at_ms: number; after_seq: number; last_seq: number; events: HuntAttack[] };
  scope?: string; // Stable for one assignment, not renewed revisions.
  level?: number; job?: number; weapon?: number; skill?: number;
  x?: number; y?: number; platform?: number; rope?: boolean;
  hp?: number; mp?: number; exp?: number; mesos?: number; ammo?: number; potions?: number;
  hp_margin?: number; heat?: HuntHeat;
  max_hp?: number; max_mp?: number; buff_stats?: string[]; assists?: Assist[]; assist_dropped?: number;
  order_version?: number; verdict?: Verdict;
  attacks?: number; combat_task?: string;
  reward_exp?: number; reward_seq?: number;
  // Sparse complete observation: [platform (0 = unassigned), template, visible count].
  mobs?: [number, number, number][];
  // Static geometry repeated periodically: [platform, left, right, reference y, spawn points].
  platforms?: [number, number, number, number, number][];
  terrain_version?: string; edges?: [number, number][];
  equipment?: string; skill_profile?: string; roster?: string;
  policy?: "free" | "fixed" | "experience"; positioning?: boolean; zone?: string; participant_count?: number;
  gap?: boolean; // No continuous interval from the previous sample.
};

export type ObservedMetric = { value: number | null; coveredMs: number; perMinute: number | null };
export type HuntReport = {
  id: string; characterId: number; mapId: number; level: number | null; job: number | null;
  weapon: number | null; skills: number[];
  mapName?: string; skillNames?: Record<number, string>;
  startMs: number; lastMs: number; durationMs: number; samples: number;
  status: "recent" | "stale" | "ended"; endReason: string | null; partial: boolean;
  lastPhase: HuntPhase; lastMode: HuntMode;
  coveredMs: number; gapMs: number; gaps: number;
  phases: Record<HuntPhase, number>; // ms
  modes: Record<HuntMode, { durationMs: number; exp: ObservedMetric }>;
  exp: ObservedMetric; mesos: ObservedMetric; rewards: ObservedMetric; rewardExp: ObservedMetric;
  attacks: ObservedMetric; hp: ObservedMetric; mp: ObservedMetric; ammo: ObservedMetric; potions: ObservedMetric;
  combat?: CombatReport;
  ropeMs: number; mobSamples: number;
  platforms: { id: number; left: number | null; right: number | null; y: number | null;
    spawns: number | null; dwellMs: number; avgVisible: number | null; exp: ObservedMetric }[];
  monsters: { templateId: number; avgVisible: number; peak: number }[];
  transfers: { from: number; to: number; count: number; elapsedMs: number }[];
  track: { x: number; y: number; elapsedMs: number; breakBefore: boolean }[];
  trend: { elapsedMs: number; exp: number | null }[]; // Cumulative observed character EXP.
};

export type HuntAnalysis = {
  role: string;
  validForMs: number; // Remaining freshness of the latest sample at read time.
  runs: HuntReport[]; // newest first
  skipped: number; // Malformed or incomplete records.
  truncated: boolean;
  source?: "redis" | "file";
  gap?: boolean; // Background collection unavailable or incomplete.
};
