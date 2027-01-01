import type { HuntMode, HuntPhase, HuntReport, HuntSample, ObservedMetric } from "./hunt-analysis.ts";
import type { HuntTimeline } from "./hunt-timeline.ts";

export type CombatTotals = {
  attempts: number; effective: number; empty: number; allMiss: number; unknown: number;
  hits: number; misses: number; unknownSegments: number; damage: number;
  dph: number | null; hitRate: number | null; effectiveRate: number | null;
};
export type CombatReport = CombatTotals & {
  coveredMs: number; dps: number | null;
  skills: (CombatTotals & { skillId: number })[];
};

// Additive view of the same common window. Durations are member time, never
// wall clock, and ratios are recomputed from the summed numerators and denominators.
export type PartyAggregate = {
  coveredMs: number;
  combat: CombatReport; skillNames?: Record<number, string>;
  exp: ObservedMetric; mesos: ObservedMetric; rewards: ObservedMetric; rewardExp: ObservedMetric;
  attacks: ObservedMetric; hp: ObservedMetric; mp: ObservedMetric; ammo: ObservedMetric; potions: ObservedMetric;
  phases: Record<HuntPhase, number>;
  modes: Record<HuntMode, { durationMs: number; exp: ObservedMetric }>;
  samples: number; durationMs: number; gaps: number; gapMs: number; ropeMs: number;
  transfers: { from: number; to: number; count: number; elapsedMs: number }[];
  trend: { elapsedMs: number; exp: number | null }[];
};

// Server-only input. A role can lack observations for this round.
export type PartyInput = { role: string; id: string; samples: readonly HuntSample[] };
export type PartySummary = {
  startMs: number | null; lastMs: number | null; coveredMs: number; observed: number;
  complete: boolean; damage: number | null; dps: number | null; expPerMinute: number | null;
  reason: string | null; aggregate: PartyAggregate | null;
  members: { role: string; share: number | null; report: HuntReport | null }[];
};

export type HuntTeamOption = {
  id: string; label: string; partyId: number | null; roles: string[];
};
export type HuntRoundOption = {
  id: string; startMs: number; lastMs: number; mapId: number; channel?: number; mapName?: string; status: HuntReport["status"];
};
export type HuntTeamView = {
  timeline?: HuntTimeline;
  teams: HuntTeamOption[]; team: string | null; rounds: HuntRoundOption[]; round: string | null;
  expected: number | null; summary: PartySummary | null;
  members: { role: string; name: string; full: HuntReport | null; issue: string | null }[];
  nonBots: string[];
  generatedAt: number;
};
