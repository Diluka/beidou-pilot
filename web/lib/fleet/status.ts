import { Fleet, matches, sameIdentity } from "./engine.ts";
import { FleetStore } from "./store.ts";
import { FRESH, MARGIN, type Environment } from "./protocol.ts";
import { readFleetParty } from "../coop/bindings.ts";
import type { FleetView } from "../fleet-view.ts";

function code(reason: string | null) {
  return reason === null || (typeof reason === "string" && /^[a-z_]{1,64}$/.test(reason)) ? reason : "unknown";
}

// Recheck the current role observations even when an external CLI is hosting the loop.
// Opening this view neither acquires a lock nor advances a plan.
export function fleetView(root: string, environment: Environment, now = Date.now()): FleetView {
  const fleet = new Fleet(new FleetStore(root, environment));
  const state = fleet.status(now);
  const age = state.age_ms ?? null;
  const service = state.stopped ? "stopped" : !state.epoch ? "absent" :
    age === null || age < 0 || age >= FRESH ? "stale" : "online";
  const online = service === "online";
  const view: FleetView = {
    environment, service, ageMs: age !== null && age >= 0 ? age : null,
    owner: state.owner === "web" || state.owner === "cli" ? state.owner : null,
    validForMs: online ? FRESH - (age ?? 0) : 0,
    error: online ? null : "未收到有效心跳，当前仅显示候选。请检查协调器日志和分区锁。",
    bots: [], groups: [], partyNames: {},
  };
  // A preview can explain member_count even before the first service start, but is never a lease.
  const current = online ? state : fleet.tick(now, true);
  for (const [key, group] of Object.entries(current.groups)) {
    const [partyId, mapId] = key.split(":").map(Number);
    view.groups.push({
      partyId, mapId, phase: group.phase, reason: code(group.reason),
      generation: group.generation ?? null, renewals: group.renewals ?? 0,
      durationMs: group.since_ms ? Math.max(0, now - group.since_ms) : null,
      retryInMs: typeof group.retry_ms === "number" ? Math.max(0, group.retry_ms - now) : null,
      candidates: group.candidates,
      waiting: group.candidates.filter(id => group.waiting?.[id] !== undefined),
    });
  }
  const leaders = new Map<number, { id: number; name: string } | null>();
  for (const [id, bot] of Object.entries(current.bots)) {
    const item: FleetView["bots"][number] = {
      id, reason: code(bot.reason), ageMs: bot.age_ms, characterId: bot.character_id ?? null,
      mapId: bot.map_id ?? null, partyId: bot.party_id ?? null, result: null, band: null, leaseMs: null,
    };
    // Display membership is independent of assignment eligibility. Never use
    // the bridge to confirm a lease or attach a name to an older party.
    const party = bot.reason !== "observation_stale" && readFleetParty(root, id, now);
    if (party && (bot.party_id === undefined || (bot.party_id === party.partyId &&
        bot.party_generation === party.generation && bot.character_id === party.characterId))) {
      item.partyId = party.partyId;
      item.characterId = party.characterId;
      const prior = leaders.get(party.partyId);
      if (prior !== undefined && prior?.id !== party.leaderId) leaders.set(party.partyId, null);
      else leaders.set(party.partyId, { id: party.leaderId, name: prior?.name || party.leaderName });
    }
    view.bots.push(item);
    const group = current.groups[`${bot.party_id}:${bot.map_id}`];
    const confirmed = group?.confirmed?.[id];
    if (!online || !confirmed || !bot.applied || bot.age_ms === null || bot.reason ||
        !["attaching", "activating", "positioning", "steady"].includes(group.phase)) continue;
    const { result } = bot.applied;
    const remaining = confirmed.lease_until_ms - now;
    if (remaining <= MARGIN || !sameIdentity(confirmed, bot) ||
        (!matches(bot.applied, confirmed) && !matches(bot.applied, group.sent?.[id]))) continue;
    if (confirmed.phase === "hold" && result === "hold") item.result = "hold";
    else if (confirmed.phase === "active" && (result === "active" || result === "positioning")) {
      item.result = result;
      if (confirmed.advisory) item.advisory = true;
      if (confirmed.schema === 3) {
        item.platform = { terrain_version: confirmed.terrain_version, platforms: confirmed.platforms };
      } else {
        const { x_min, x_max, x_max_inclusive, assist_px } = confirmed;
        item.band = { x_min, x_max, x_max_inclusive, assist_px };
      }
    } else continue;
    item.leaseMs = remaining;
    view.validForMs = Math.max(0, Math.min(view.validForMs, remaining - MARGIN, FRESH - bot.age_ms));
  }
  for (const [partyId, leader] of leaders) {
    if (!leader) continue;
    const workbench = view.bots.find(bot => bot.partyId === partyId && bot.characterId === leader.id);
    const name = workbench?.id.split("/")[1] ?? leader.name;
    if (name) view.partyNames[partyId] = name;
  }
  return view;
}
