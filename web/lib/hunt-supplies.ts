import type { HuntReport, ObservedMetric } from "./hunt-analysis.ts";

type Supply = "hp" | "mp" | "potions" | "ammo";
type Member = { role: string; report: Pick<HuntReport, Supply> | null };
export type SupplyPlan = { minutes: string; hp: string; mp: string; reserve: string };

function readInteger(text: string, min: number) {
  const value = Number(text);
  return text.trim() && Number.isSafeInteger(value) && value >= min ? value : null;
}

export function estimateSupplies(members: Member[], plan: SupplyPlan) {
  const inputs = {
    minutes: readInteger(plan.minutes, 1), reserve: readInteger(plan.reserve, 0),
    hp: readInteger(plan.hp, 1), mp: readInteger(plan.mp, 1),
  };
  const { minutes, reserve } = inputs;

  function estimate(metric: ObservedMetric | undefined, recovery: number | null) {
    if (!metric || metric.value === null || !Number.isSafeInteger(metric.value) || metric.value < 0 ||
        !Number.isFinite(metric.coveredMs) || metric.coveredMs <= 0) return null;
    const { value, coveredMs } = metric;
    // Keep the ratio intact until the final ceil, before summing across characters.
    let count = null;
    if (coveredMs >= 60_000 && minutes !== null && reserve !== null && recovery !== null) {
      const needed = Math.ceil(value * 60_000 * minutes * (100 + reserve) / (coveredMs * recovery * 100));
      if (Number.isSafeInteger(needed)) count = needed;
    }
    return { value, coveredMs, count };
  }

  const rows = members.map(({ role, report }) => ({
    role, hp: estimate(report?.hp, inputs.hp), mp: estimate(report?.mp, inputs.mp),
    potions: estimate(report?.potions, 1), ammo: estimate(report?.ammo, 1),
  }));
  function total(key: Supply) {
    const counts = rows.map(row => row[key]?.count).filter(count => count != null);
    const sum = counts.reduce((a, b) => a + b, 0);
    return { covered: counts.length, count: counts.length && Number.isSafeInteger(sum) ? sum : null };
  }
  return { inputs, rows, totals: { hp: total("hp"), mp: total("mp"), potions: total("potions"), ammo: total("ammo") } };
}
