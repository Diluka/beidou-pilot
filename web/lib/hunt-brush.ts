import type { HuntBin, HuntRange, HuntRates, HuntTimeline } from "./hunt-timeline.ts";

export function rate(value: number | null | undefined) {
  return value != null && Number.isFinite(value) ? value : null;
}

export type Drag = {
  id: number;
  kind: "draw" | "move" | "left" | "right";
  mini: boolean;
  timeline: HuntTimeline;
  origin: number;
  left: number;
  width: number;
  preview: HuntRange | null;
};

export function position(time: number, range: HuntRange) {
  return (time - range.startMs) / Math.max(1, range.lastMs - range.startMs) * 100;
}

export function dragRange(drag: Drag, x: number): HuntRange | null {
  if (Math.abs(x - drag.origin) < 3) return null;
  const { timeline, origin, left, width, kind } = drag;
  const range = drag.mini ? timeline : timeline.selection;
  const scale = (range.lastMs - range.startMs) / width;
  const at = (px: number) => range.startMs + Math.round(Math.max(0, Math.min(width, px - left)) * scale);
  const { startMs, lastMs } = timeline.selection;
  const delta = Math.round((x - origin) * scale);
  if (kind === "move") {
    const shift = Math.max(range.startMs - startMs, Math.min(range.lastMs - lastMs, delta));
    return { startMs: startMs + shift, lastMs: lastMs + shift };
  }
  if (kind === "left") return { startMs: Math.max(range.startMs, Math.min(lastMs - 1, startMs + delta)), lastMs };
  if (kind === "right") return { startMs, lastMs: Math.min(range.lastMs, Math.max(startMs + 1, lastMs + delta)) };
  const a = at(origin), b = at(x);
  return a === b ? null : { startMs: Math.min(a, b), lastMs: Math.max(a, b) };
}

export function graph(range: HuntRange, bins: HuntBin[], roles: string[], metric: keyof HuntRates, reference: number | null) {
  const baseline = rate(reference);
  const rows = bins.filter(bin => bin.lastMs > range.startMs && bin.startMs < range.lastMs).map(bin => ({
    startMs: Math.max(bin.startMs, range.startMs), lastMs: Math.min(bin.lastMs, range.lastMs),
    values: roles.length ? roles.map(role => rate(bin.members.find(m => m.role === role)?.[metric])) : [rate(bin[metric])],
  }));
  const values = rows.flatMap(row => row.values).filter(v => v !== null);
  const min = Math.min(0, baseline ?? 0, ...values), max = Math.max(0, baseline ?? 0, ...values);
  const step = (max - min || 1) / 3;
  const magnitude = 10 ** Math.floor(Math.log10(step));
  const tick = Math.ceil(step / magnitude) * magnitude;
  const low = Math.floor(min / tick), high = Math.max(low + 3, Math.ceil(max / tick));
  const y = (value: number) => (high - value / tick) / (high - low) * 100;
  const ticks = Array.from({ length: high - low + 1 }, (_, i) => (i + low) * tick);
  const gaps: HuntRange[] = [];
  let end = range.startMs;
  for (const row of rows) {
    if (row.values.every(v => v === null)) continue;
    if (row.startMs > end) gaps.push({ startMs: end, lastMs: row.startMs });
    end = row.lastMs;
  }
  if (range.lastMs > end) gaps.push({ startMs: end, lastMs: range.lastMs });

  // Extend each continuous run to its bin edges so even one observed bin stays visible.
  const lines = Array.from({ length: roles.length || 1 }, (_, i) => {
    let line = "", area = "";
    for (const [index, row] of rows.entries()) {
      const value = row.values[i];
      if (value === null) continue;
      const prev = rows[index - 1], next = rows[index + 1];
      const x1 = position(row.startMs, range), x2 = position(row.lastMs, range), h = y(value);
      if (!prev || prev.lastMs !== row.startMs || prev.values[i] === null) {
        line += `M${x1} ${h}`;
        area += `M${x1} ${y(0)}V${h}`;
      }
      const point = `L${(x1 + x2) / 2} ${h}`;
      line += point;
      area += point;
      if (!next || next.startMs !== row.lastMs || next.values[i] === null) {
        line += `H${x2}`;
        area += `H${x2}V${y(0)}Z`;
      }
    }
    return { line, area };
  });
  return { gaps, lines, ticks, y, empty: !values.length };
}
