import { readBindings } from "../workbench-config.ts";
import { loadSnapshot, sameBinding } from "./store.ts";
import type { CatalogQuery, CatalogResult, CatalogRow } from "./types.ts";

export class CatalogUnavailable extends Error {
  constructor() { super("角色档案尚未完成首次采集，请稍后刷新。"); }
}

export const POLL_MS = 5_000;
export const DETAIL_MS = 30_000;

function detailMatch(items: { id: number }[], id: number, complete: boolean, current: boolean) {
  if (items.some(item => item.id === id)) return true;
  return complete && current ? false : null;
}

export async function queryCatalog(query: CatalogQuery): Promise<CatalogResult> {
  const snapshot = loadSnapshot(query.environment, query.name);
  if (!snapshot) throw new CatalogUnavailable();
  const { collectedAt, entries } = snapshot;
  const current = await readBindings(entries.flatMap(({ binding }) =>
    binding?.directory ? [{ directory: binding.directory, previous: binding }] : []));
  const { name, job, minLevel, maxLevel, skillId, equipmentId, offset = 0, limit = 100 } = query;
  const now = Date.now();
  const stale = collectedAt > now || now - collectedAt > 3 * POLL_MS;
  const items: CatalogResult["items"] = [];
  let total = 0, unknownCount = 0;
  for (const { row, checkedAt, binding } of entries) {
    if (stale) row.status = "unknown";
    if (row.observedAt !== null && (stale || row.observedAt > now || now - row.observedAt > 3 * POLL_MS)) {
      row.freshness = "historical";
    }
    const recent = (at: number | null): CatalogRow["freshness"] => {
      if (at === null) return "unknown";
      return row.freshness === "current" && at === checkedAt && at <= now && now - at <= DETAIL_MS + 3 * POLL_MS
        ? "current" : "historical";
    };
    const skillsFreshness = recent(row.skillsAt);
    const equipmentFreshness = recent(row.equipmentAt);
    // Explicit mismatches exclude a role even if some other condition is unknown.
    const checks: (boolean | null)[] = [];
    if (job !== undefined) checks.push(row.job === null ? null : row.job === job);
    if (minLevel !== undefined) checks.push(row.level === null ? null : row.level >= minLevel);
    if (maxLevel !== undefined) checks.push(row.level === null ? null : row.level <= maxLevel);
    if (skillId !== undefined) checks.push(detailMatch(row.skills, skillId, row.skillsComplete,
      row.status === "stopped" || skillsFreshness === "current"));
    if (equipmentId !== undefined) checks.push(detailMatch(row.equipment, equipmentId, row.equipmentComplete,
      row.status === "stopped" || equipmentFreshness === "current"));
    if (checks.includes(false)) continue;
    if (binding && !sameBinding(binding, current.get(binding.directory))) continue;
    if (checks.includes(null)) { unknownCount++; continue; }
    total++;
    if (total <= offset || items.length === limit) continue;
    if (!name) {
      row.skills = row.skills.filter(s => s.id === skillId);
      row.equipment = row.equipment.filter(e => e.slot === -11 || e.id === equipmentId);
    }
    items.push({ ...row, skillsFreshness, equipmentFreshness });
  }
  return { items, projection: name ? "detail" : "summary", total, unknownCount, collectedAt };
}
