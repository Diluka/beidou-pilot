import type { HuntReport, HuntSample } from "./hunt-analysis.ts";

export type CombatTotals = {
  attempts: number; effective: number; empty: number; allMiss: number; unknown: number;
  hits: number; misses: number; unknownSegments: number; damage: number;
  dph: number | null; hitRate: number | null; effectiveRate: number | null;
};
export type CombatReport = CombatTotals & {
  coveredMs: number; dps: number | null;
  skills: (CombatTotals & { skillId: number })[];
};

// Server-only input. A role can lack observations for this round.
export type PartyInput = { role: string; id: string; samples: readonly HuntSample[] };
export type PartySummary = {
  startMs: number | null; lastMs: number | null; coveredMs: number; observed: number;
  complete: boolean; damage: number | null; dps: number | null; expPerMinute: number | null;
  reason: string | null;
  members: { role: string; share: number | null; report: HuntReport | null }[];
};

export type HuntTeamOption = {
  id: string; label: string; partyId: number | null; roles: string[];
};
export type HuntRoundOption = {
  id: string; startMs: number; lastMs: number; mapId: number; channel?: number; mapName?: string; status: HuntReport["status"];
};
export type HuntTeamView = {
  teams: HuntTeamOption[]; team: string | null; rounds: HuntRoundOption[]; round: string | null;
  expected: number | null; summary: PartySummary | null;
  members: { role: string; name: string; full: HuntReport | null; issue: string | null }[];
  generatedAt: number;
};
