import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { open, realpath } from "node:fs/promises";
import { join } from "node:path";
import { parseRole } from "../contracts.ts";

const RAW = "beidou-hunt-maps/v1";
const VIEW = "beidou-hunt-maps-view/v1";

// Project only documented facts. In particular never forward raw run/request IDs,
// character IDs, free-form error messages or other fields from the bot directory.
function check(ok: unknown): asserts ok {
  if (!ok) throw new Error("狩猎图格式无效。");
}

function record(value: unknown): Record<string, unknown> {
  check(value && typeof value === "object" && !Array.isArray(value));
  return value as Record<string, unknown>;
}

function list(value: unknown, limit: number): unknown[] {
  check(Array.isArray(value) && value.length <= limit);
  return value;
}

function number(value: unknown, min = 0) {
  check(typeof value === "number" && Number.isFinite(value) && value >= min && value <= Number.MAX_SAFE_INTEGER);
  return value;
}

function integer(value: unknown, min = 0) {
  const n = number(value, min);
  check(Number.isSafeInteger(n));
  return n;
}

function optional(value: unknown, min = 0) {
  return value == null ? null : number(value, min);
}

function code<const T extends string>(value: unknown, ...allowed: T[]): T {
  const match = allowed.find(item => item === value);
  check(match);
  return match;
}

function cellId(id: unknown) {
  check(typeof id === "string" && /^p\d{1,10}:x-?\d{1,10}--?\d{1,10}$/.test(id));
  return id;
}

function header(raw: Record<string, unknown>, projected: boolean, now: number | null, lifetime: number) {
  const scene = record(raw.scene);
  const map_id = integer(scene.map_id), generation = integer(scene.generation, 1);
  const terrain_version = scene.terrain_version;
  check(typeof terrain_version === "string" && /^t1-[a-f0-9]{8}$/.test(terrain_version));
  let id;
  if (projected) {
    id = scene.id;
    check(typeof id === "string" && /^[a-f0-9]{24}$/.test(id));
  } else {
    check(raw.schema === RAW && typeof scene.run_id === "string" && scene.run_id.length > 0 &&
      typeof scene.request_id === "string" && scene.request_id.length > 0);
    id = createHash("sha256").update(JSON.stringify([scene.run_id, scene.request_id, integer(scene.character_id, 1),
      map_id, generation, terrain_version])).digest("hex").slice(0, 24);
  }
  const ts_ms = raw.ts_ms == null ? null : integer(raw.ts_ms, 1);
  const recent = now !== null && ts_ms !== null && now >= ts_ms && now - ts_ms < lifetime;
  return { scene: { id, map_id, generation, terrain_version }, ts_ms, status: recent ? "recent" : "history" };
}

function windowInfo(data: Record<string, unknown>, width: number, count: number) {
  const from_ms = integer(data.from_ms), to_ms = integer(data.to_ms), last_sample_ms = integer(data.last_sample_ms);
  check(data.bin_ms === width && from_ms <= last_sample_ms && last_sample_ms <= to_ms && to_ms - from_ms <= width * count);
  return { from_ms, to_ms, last_sample_ms, bin_ms: width };
}

function coverage(layer: Record<string, unknown>) {
  return { observed_ms: integer(layer.observed_ms), last_sample_ms: optional(layer.last_sample_ms) };
}

function exposure(value: unknown) {
  if (value == null) return null;
  const layer = record(value);
  return { ...coverage(layer), total: optional(layer.total) };
}

function playerContext(value: unknown) {
  const ctx = record(value);
  return {
    other_players: code(ctx.other_players, "none", "seen", "incomplete"),
    party_relation: code(ctx.party_relation, "teammate", "non_teammate", "mixed", "unknown"),
    party_status: ctx.party_status == null ? null : code(ctx.party_status, "joined", "none", "unknown"),
    exp_sharing: code(ctx.exp_sharing, "unknown", "confirmed", "shared", "none"),
  };
}

function heatCell(value: unknown) {
  const c = record(value);
  const platform = integer(c.platform, 1), x_from = integer(c.x_from, -2147483648), x_to = integer(c.x_to, -2147483648);
  check(x_to > x_from && c.id === `p${platform}:x${x_from}-${x_to}`);
  const mob = record(c.mob_presence), actor = record(c.actor_exposure ?? {});
  const exp = c.exp_yield == null ? null : record(c.exp_yield), source = record(exp?.by_source ?? {});
  const combat = c.combat_activity == null ? null : record(c.combat_activity);
  const relation = record(combat?.active_bins_by_relation ?? {});
  const bins = list(c.bins, 10).map(item => {
    const b = record(item);
    const from_ms = integer(b.from_ms), to_ms = integer(b.to_ms), observed_ms = integer(b.observed_ms);
    check(observed_ms <= to_ms - from_ms && to_ms - from_ms <= 30000);
    return { from_ms, to_ms, observed_ms, last_sample_ms: optional(b.last_sample_ms),
      mean_count: observed_ms ? optional(b.mean_count) : null };
  });
  check(bins.every((b, i) => !i || bins[i - 1].to_ms <= b.from_ms));
  return {
    id: cellId(c.id), platform, x_from, x_to, bins,
    player_context: playerContext(c.player_context),
    mob_presence: { ...coverage(mob), mean_count: mob.observed_ms ? optional(mob.mean_count) : null },
    actor_exposure: { dwell_ms: optional(actor.dwell_ms), last_sample_ms: optional(actor.last_sample_ms),
      hp_down_observed: exposure(actor.hp_down_observed), hp_potions_used: exposure(actor.hp_potions_used),
      potions_down_observed: exposure(actor.potions_down_observed), damage_taken: exposure(actor.damage_taken) },
    exp_yield: exp && { ...coverage(exp), exp_received: optional(exp.exp_received),
      basis: code(exp.basis, "character_exp_delta"), by_source: { own_combat: optional(source.own_combat),
        party_shared: optional(source.party_shared), unknown: optional(source.unknown) } },
    combat_activity: combat && { scope: combat.scope == null ? null : code(combat.scope, "remote"),
      covered_bins: integer(combat.covered_bins), active_bins: optional(combat.active_bins),
      last_sample_ms: optional(combat.last_sample_ms), active_bins_by_relation: { self: optional(relation.self),
        teammate: optional(relation.teammate), non_teammate: optional(relation.non_teammate), unknown: optional(relation.unknown) } },
  };
}

function motion(value: unknown) {
  return code(value, "approaching", "receding", "stationary", "unknown");
}

function timePoint(p: Record<string, unknown>) {
  return { at_ms: integer(p.at_ms), samples: integer(p.samples), first_ms: optional(p.first_ms), last_ms: optional(p.last_ms) };
}

function parseTrends(data: Record<string, unknown>) {
  const window = windowInfo(data, 250, 9);
  const targets = list(data.targets, 512).map(item => {
    const t = record(item);
    const points = list(t.points, 9).map(item => {
      const p = record(item);
      return { ...timePoint(p), mean_ms: optional(p.mean_ms), x: optional(p.x, -2147483648), y: optional(p.y, -2147483648),
        cell_id: p.cell_id == null ? null : cellId(p.cell_id), distance: optional(p.distance),
        relative_dx: optional(p.relative_dx, -2147483648), relative_dy: optional(p.relative_dy, -2147483648) };
    });
    return { object_id: integer(t.object_id, 1), template_id: optional(t.template_id), direction: motion(t.direction),
      closing_speed: optional(t.closing_speed, -Number.MAX_SAFE_INTEGER), points };
  });
  const encounter = list(data.encounter, 9).map(item => {
    const p = record(item);
    return { ...timePoint(p), actor_x: optional(p.actor_x, -2147483648), actor_y: optional(p.actor_y, -2147483648),
      actor_cell_id: p.actor_cell_id == null ? null : cellId(p.actor_cell_id), nearby_count: optional(p.nearby_count),
      hp_down_observed: optional(p.hp_down_observed), hp_up_observed: optional(p.hp_up_observed),
      hp_potions_used: optional(p.hp_potions_used), exp_received: optional(p.exp_received),
      hp_observed_ms: optional(p.hp_observed_ms), exp_observed_ms: optional(p.exp_observed_ms),
      observed_ms: optional(p.observed_ms), remote_attacks: optional(p.remote_attacks), remote_observed_ms: optional(p.remote_observed_ms) };
  });
  for (const series of [encounter, ...targets.map(t => t.points)]) {
    check(series.every((p, i) => p.at_ms + 250 > window.from_ms && p.at_ms <= window.to_ms &&
      (!i || p.at_ms > series[i - 1].at_ms)));
  }
  check(new Set([...encounter, ...targets.flatMap(t => t.points)].map(p => p.at_ms)).size <= 9);
  return { ...window, max_hp: optional(data.max_hp), sample_ms: integer(data.sample_ms, 1),
    player_context: data.player_context == null ? null : playerContext(data.player_context),
    exp_basis: data.exp_basis == null ? null : code(data.exp_basis, "character_exp_delta"),
    exp_source: data.exp_source == null ? null : code(data.exp_source, "unknown"),
    nearby_radius: number(data.nearby_radius), targets, encounter };
}

function evidence(r: Record<string, unknown>) {
  return {
    hp_down_observed: optional(r.hp_down_observed), hp_up_observed: optional(r.hp_up_observed),
    hp_observed_ms: optional(r.hp_observed_ms), loss_bins: optional(r.loss_bins),
    exp_received: optional(r.exp_received), exp_observed_ms: optional(r.exp_observed_ms),
    pressure: code(r.pressure, "high", "limited", "unknown"), yield: code(r.yield, "observed", "none_observed", "unknown"),
  };
}

function ranking(value: unknown, lastMs: number) {
  if (value == null) return null;
  const r = record(value);
  if (r.at_ms !== lastMs) return null;
  const targets = list(r.targets, 512).map(item => {
    const t = record(item);
    const reason = code(t.reason, "closing_under_pressure", "closing_in_crowd", "opportunity_with_exp",
      "opportunity", "closing", "stationary", "unknown");
    return { object_id: integer(t.object_id, 1), reason, motion: motion(t.motion), tier: integer(t.tier),
      basis: t.basis == null ? null : code(t.basis, "live", "recent") };
  });
  const prior = r.recent == null ? null : record(r.recent);
  const recent = prior && { ...evidence(prior), cell_id: cellId(prior.cell_id),
    from_ms: integer(prior.from_ms), to_ms: integer(prior.to_ms) };
  return { at_ms: lastMs, attribution: code(r.attribution, "encounter"), ...evidence(r),
    potions: code(r.potions ?? "unknown", "unknown"), targets, recent };
}

export function projectMaps(heatInput: unknown, trendInput: unknown, now: number | null = null, projected = false) {
  const h = heatInput == null ? null : record(heatInput), t = trendInput == null ? null : record(trendInput);
  const map = h && record(h.heatmap);
  const heat = h && map && { ...header(h, projected, now, 10000),
    heatmap: { ...windowInfo(map, 30000, 10), truncated: map.truncated === true, cells: list(map.cells, 512).map(heatCell) } };
  if (heat) check(new Set(heat.heatmap.cells.flatMap(c => c.bins.map(b => b.from_ms))).size <= 10);
  const trends = t && parseTrends(record(t.trends));
  const trend = t && trends && { ...header(t, projected, now, 2000), trends, ranking: ranking(t.ranking, trends.last_sample_ms) };
  const aligned = heat && trend ? heat.scene.id === trend.scene.id && heat.scene.map_id === trend.scene.map_id &&
    heat.scene.generation === trend.scene.generation && heat.scene.terrain_version === trend.scene.terrain_version : null;
  if (aligned === false && heat && trend) heat.status = trend.status = "history";
  return { schema: VIEW, source: now === null ? "replay" : "workbench", read_ms: now, aligned, heat, trend };
}

export type Maps = ReturnType<typeof projectMaps>;

async function snapshot(file: string, replay = false): Promise<unknown> {
  const handle = await open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK).catch(error => {
    if (replay || error.code !== "ENOENT") throw error;
  });
  if (!handle) return null;
  try {
    const stat = await handle.stat();
    check(stat.isFile() && stat.size <= (replay ? 32 : 4) * 1024 * 1024);
    const buffer = Buffer.alloc(stat.size);
    let offset = 0;
    while (offset < buffer.length) {
      const { bytesRead } = await handle.read(buffer, offset, buffer.length - offset, offset);
      check(bytesRead > 0);
      offset += bytesRead;
    }
    return record(JSON.parse(buffer.toString("utf8")));
  } finally {
    await handle.close();
  }
}

export async function readMaps(root: string, environment: string, name: string, now = Date.now()) {
  const role = parseRole(environment, name);
  const folder = join(await realpath(root), "private/workbenches", role.id, "bot");
  const actual = await realpath(folder).catch(error => {
    if (error.code !== "ENOENT") throw error;
  });
  if (!actual) return projectMaps(null, null, now);
  check(actual === folder);
  const [heat, trend] = await Promise.all([snapshot(join(folder, "hunt-heat.json")), snapshot(join(folder, "hunt-trends.json"))]);
  return projectMaps(heat, trend, now);
}

export async function replayMaps(file: string) {
  const input = record(await snapshot(file, true));
  if (input.schema === VIEW) return projectMaps(input.heat, input.trend, null, true);
  check(input.schema === RAW && (input.heatmap || input.trends));
  return projectMaps(input.heatmap ? input : null, input.trends ? input : null);
}
