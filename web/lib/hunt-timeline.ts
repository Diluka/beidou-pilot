import type { PartySummary } from "./hunt-team.ts";

export type HuntRange = { startMs: number; lastMs: number };
// Chart rates are normalized to the observed time in each bin. Null is a break, not zero.
export type HuntRates = {
  expPerMinute: number | null; dps: number | null; potionsPerMinute: number | null; ammoPerMinute: number | null;
};
export type HuntBin = HuntRange & HuntRates & {
  members: (HuntRates & { role: string })[];
};
export type HuntTimeline = HuntRange & {
  selection: HuntRange;
  segments: (HuntRange & HuntRates & { id: string })[];
  overview: HuntBin[];
  // Omitted for full extent: use the overview bins for both graphs.
  bins?: HuntBin[];
  baseline: PartySummary | null;
};
