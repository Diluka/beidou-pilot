// Wire boundary shared with beidou_pilot.coop_protocol. Keep disk schema 2 and HuntSample intact.
import { FRESH, LEASE, validAdvisory, type Ack, type Assignment, type Environment } from "../fleet/protocol.ts";
import type { HuntSample } from "../hunt-analysis.ts";
import { isHuntSample } from "../hunt-log.ts";

export type BotSource = {
  environment: Environment; workbench: string; runId: string;
  instanceId?: string; characterId?: number; sessionId?: string;
};
export type SessionSource = Required<BotSource>;
export type MissionContext = {
  missionId: string; stageId: string; attempt: number; groupId: string;
  rosterVersion: number; sceneId: string; partyRef?: string;
};
export type AssignmentRef = { assignmentId: string; assignment: Assignment };
type Scene = { mapId: number; sceneGeneration: number };
type State = Scene & {
  x: number; y: number;
  support?: {
    activity: "hunt" | "idle" | "busy";
    hp?: number; max_hp?: number; mp?: number; max_mp?: number;
    pressure?: true;
    states?: { stat: string; disease: boolean; value?: number; source?: number; remaining_ms?: number }[];
  };
  battlefield?: {
    terrain: string; complete: boolean; platform: number;
    rows: [platform: number, template: number, count: number][];
  };
  intent?: {
    request_id: string; goal_id: string; version: number; phase: "travel" | "arrived";
    platform: number; left: number; right: number; eta_ms: number; damage: number; heal: number;
  };
  coordination: {
    schema: 2; sample_seq: number; character_id: number; policy: "auto" | "off";
    eligible: boolean; party_status: "joined" | "none" | "unknown";
    party_id?: number | null; party_generation?: number | null; party_member_ids?: number[] | null;
    request_id?: string | null; goal_id?: string | null; reason?: string | null;
    terrain_left?: number | null; terrain_right?: number | null;
    platform_version?: 1 | null; terrain_version?: string | null; advisory_version?: 1;
    players_complete?: boolean | null; visible_ids?: number[] | null;
    applied?: Ack | null;
  };
};
const results = ["accepted", "executing", "submitted", "observed", "rejected", "failed", "unknown", "released"] as const;
type Payloads = {
  "session.hello": { capabilities: string[] };
  "sync.snapshot": { capabilities: string[]; cursors?: Record<string, number> };
  "presence.heartbeat": Record<string, never>;
  "state.update": State;
  "telemetry.samples": { samples: HuntSample[] };
  "assignment.update": AssignmentRef;
  "assignment.cancel": AssignmentRef;
  "assignment.result": AssignmentRef & { result: typeof results[number] };
  "fact.observed": Scene & { kind: "puzzle.clue" | "scene.map"; subject: string; value: number; basis: "direct" | "reported" | "inferred" };
  "barrier.ready": Scene & { barrierId: string; ready: boolean };
  "fault.reported": AssignmentRef & { code: string };
};
export type CoopEvent = keyof Payloads;
export const UPSTREAM_EVENTS = ["session.hello", "presence.heartbeat", "state.update", "telemetry.samples",
  "assignment.result", "fact.observed", "barrier.ready", "fault.reported"] as const;
export const DOWNSTREAM_EVENTS = ["sync.snapshot", "assignment.update", "assignment.cancel"] as const;
export const CAPABILITIES: readonly string[] = [...UPSTREAM_EVENTS.slice(1), ...DOWNSTREAM_EVENTS.slice(1)];
const connection = ["session.hello", "sync.snapshot", "presence.heartbeat", "telemetry.samples"] as const;
type Connection = typeof connection[number];
type Peer<E> = E extends Connection ? BotSource : SessionSource;
export type CoopMessage<E extends CoopEvent = CoopEvent> = {
  v: 1; messageId: string; sequence: number; observedAt: number; payload: Payloads[E];
  context: E extends Connection | "state.update" ? Record<string, never> : MissionContext;
} & (E extends typeof DOWNSTREAM_EVENTS[number] ? {
  source: { environment: Environment; serverId: string }; target: Peer<E>;
} : { source: Peer<E> }) & (E extends "session.hello" | "sync.snapshot" | "telemetry.samples" ? { expiresAt?: never } : { expiresAt: number });

export type ValidationOptions = {
  binding: BotSource; now: number; serverId?: string; context?: MissionContext; assignment?: AssignmentRef;
  lastSequence?: number; lastMessageId?: string; capabilities?: readonly string[];
};
type Failure = "unsupported_event" | "unsupported_version" | "unsupported_capability" | "identity_mismatch" |
  "stale_attempt" | "expired" | "invalid_payload" | "duplicate" | "stale_sequence";
type Decision<E extends CoopEvent> = { ok: true; code: "accept"; message: CoopMessage<E> } | { ok: false; code: Failure };
function reject(code: Failure) { return { ok: false, code } as const; }

type Fields = Record<string, unknown>;
function record(x: unknown): x is Fields { return x !== null && typeof x === "object" && !Array.isArray(x); }
function only(x: Fields, ...keys: string[]) { return Object.keys(x).every(k => keys.includes(k)); }
function id(x: unknown): x is string { return typeof x === "string" && /^[\p{L}\p{N}_.:-]{1,160}$/u.test(x); }
function natural(x: unknown): x is number { return typeof x === "number" && Number.isSafeInteger(x) && x >= 0; }
function positive(x: unknown): x is number { return natural(x) && x > 0; }
function coordinate(x: unknown) { return typeof x === "number" && Number.isFinite(x) && Math.abs(x) <= 2147483648; }
function oneOf(x: unknown, list: readonly string[]) { return typeof x === "string" && list.includes(x); }
function same(actual: Fields, expected: Fields) { return Object.keys(expected).every(k => actual[k] === expected[k]); }

const pointKeys = ["schema", "run", "seq", "ts_ms", "wall_precision_ms", "elapsed_ms", "character_id", "map_id", "scene_generation"];
const metricKeys = ["phase", "mode", "party_id", "party_generation", "scope", "level", "job", "weapon", "skill",
  "x", "y", "platform", "rope", "hp", "mp", "exp", "mesos", "ammo", "potions", "attacks", "combat_task",
  "reward_exp", "reward_seq", "mobs", "platforms", "gap", "terrain_version", "equipment", "skill_profile", "roster",
  "edges", "policy", "positioning", "zone", "participant_count", "hp_margin", "heat", "party_members", "combat", "channel"];
function batch(samples: unknown, now: number): samples is HuntSample[] {
  return Array.isArray(samples) && samples.length > 0 && samples.length <= 64 && samples.every(s =>
    isHuntSample(s) && only(s, ...pointKeys, ...(s.end_reason ? ["end_reason", "gap"] : metricKeys)) &&
    s.ts_ms <= now && (s.gap === undefined || typeof s.gap === "boolean") &&
    s.run === samples[0].run && s.character_id === samples[0].character_id && s.map_id === samples[0].map_id &&
    s.scene_generation === samples[0].scene_generation);
}

const planKeys = ["session_id", "character_id", "request_id", "goal_id", "map_id", "scene_generation", "party_id",
  "party_generation", "participants", "epoch", "generation", "revision", "phase", "lease_until_ms", "x_min",
  "x_max", "x_max_inclusive", "assist_px", "terrain_version", "platforms", "advisory"];
function terrain(x: unknown) { return typeof x === "string" && /^t1-[a-f0-9]{8}$/.test(x); }
function plan(a: Fields) {
  if (!validAdvisory(a) || !id(a.session_id) || !id(a.request_id) || !id(a.goal_id) || !natural(a.map_id) ||
      ![a.character_id, a.scene_generation, a.party_id, a.party_generation, a.generation, a.revision, a.lease_until_ms].every(positive) ||
      typeof a.epoch !== "string" || !/^[a-f0-9]{32}$/.test(a.epoch) || !oneOf(a.phase, ["hold", "active", "release"]) ||
      typeof a.participants !== "string" || !/^[1-9]\d*(,[1-9]\d*){1,5}$/.test(a.participants)) return false;
  const members = a.participants.split(",").map(Number);
  if (!members.includes(Number(a.character_id)) || !members.every((n, i) => positive(n) && (!i || members[i - 1] < n))) return false;
  if (!("platforms" in a)) {
    if ("terrain_version" in a || typeof a.x_min !== "number" || !Number.isSafeInteger(a.x_min) ||
        typeof a.x_max !== "number" || !Number.isSafeInteger(a.x_max) || typeof a.x_max_inclusive !== "boolean" ||
        !natural(a.assist_px) || a.assist_px > 20) return false;
    return a.phase === "active" ? a.x_min < a.x_max :
      a.x_min === 0 && a.x_max === 0 && !a.x_max_inclusive && a.assist_px === 0;
  }
  if (!terrain(a.terrain_version) || a.phase !== "active" || typeof a.platforms !== "string" || a.platforms.length > 480 ||
      ["x_min", "x_max", "x_max_inclusive", "assist_px"].some(k => k in a)) return false;
  const seen = new Set<number>();
  for (const part of a.platforms.split(",")) {
    if (!/^[1-9]\d*:-?\d+:-?\d+$/.test(part)) return false;
    const [index, left, right] = part.split(":").map(Number);
    if (part !== `${index}:${left}:${right}` || !positive(index) || index > 256 || seen.has(index) ||
        !coordinate(left) || !coordinate(right) || left > right) return false;
    seen.add(index);
  }
  return true;
}

function int32(x: unknown): x is number {
  return typeof x === "number" && Number.isInteger(x) && x >= -2147483648 && x <= 2147483647;
}

export function validSupport(value: unknown) {
  if (!record(value) || !only(value, "activity", "hp", "max_hp", "mp", "max_mp", "states", "pressure") ||
      !oneOf(value.activity, ["hunt", "idle", "busy"])) return false;
  const { hp, max_hp, mp, max_mp, states } = value;
  if (["hp", "max_hp", "mp", "max_mp", "pressure"].some(key => key in value)) {
    if (!int32(hp) || !int32(max_hp) || !int32(mp) || !int32(max_mp) || hp <= 0 || hp > max_hp || mp < 0 || mp > max_mp) return false;
    if ("pressure" in value && (value.pressure !== true || value.activity !== "hunt" || hp >= max_hp)) return false;
  }
  if (!("states" in value)) return true;
  if (!Array.isArray(states) || states.length > 32) return false;
  const seen = new Set<string>();
  for (const item of states) {
    if (!record(item) || !only(item, "stat", "disease", "value", "source", "remaining_ms") ||
        typeof item.stat !== "string" || !/^[A-Za-z][A-Za-z0-9_]{0,47}$/.test(item.stat) || typeof item.disease !== "boolean" ||
        ("value" in item && !int32(item.value)) || ("source" in item && !int32(item.source)) ||
        ("remaining_ms" in item && (!int32(item.remaining_ms) || item.remaining_ms < 0))) return false;
    const key = `${item.disease}:${item.stat}`;
    if (seen.has(key)) return false;
    seen.add(key);
  }
  return true;
}

export function validBattlefield(value: unknown, version: unknown) {
  if (!record(value) || !only(value, "terrain", "complete", "platform", "rows") ||
      !terrain(value.terrain) || value.terrain !== version || typeof value.complete !== "boolean" ||
      !natural(value.platform) || value.platform > 65535 || !Array.isArray(value.rows) || value.rows.length > 96) return false;
  const seen = new Set<string>();
  let total = 0;
  for (const row of value.rows) {
    if (!Array.isArray(row) || row.length !== 3) return false;
    const [platform, template, count] = row;
    if (!int32(platform) || platform < -1 || platform > 65535 || !positive(template) || template > 9_999_999 ||
        !positive(count) || total + count > 512) return false;
    const key = `${platform}:${template}`;
    if (seen.has(key)) return false;
    seen.add(key);
    total += count;
  }
  return true;
}

export function validIntent(value: unknown, c: Fields, support: unknown, battlefield: unknown): value is NonNullable<State["intent"]> {
  if (!record(battlefield) || !record(support) || support.activity !== "hunt" || c.eligible !== true || c.policy !== "auto" ||
      !record(value) || !only(value, "request_id", "goal_id", "version", "phase", "platform", "left", "right", "eta_ms", "damage", "heal")) return false;
  const { request_id, goal_id, version, phase, platform, left, right, eta_ms, damage, heal } = value;
  return request_id === c.request_id && goal_id === c.goal_id &&
    [request_id, goal_id].every(key => typeof key === "string" && /^[A-Za-z0-9_:-]{1,128}$/.test(key)) &&
    positive(version) && version <= 2147483647 && positive(platform) && platform <= 256 &&
    int32(left) && int32(right) && left >= -32768 && right <= 32767 && left <= right && right - left <= 400 &&
    natural(damage) && damage <= 15 && natural(heal) && heal <= 1 && damage + heal >= 1 &&
    (phase === "travel" ? positive(eta_ms) && eta_ms <= 60000 :
      phase === "arrived" && eta_ms === 0 && battlefield.platform === platform);
}

function state(p: Fields, bot: Fields, seq: number) {
  const c = p.coordination;
  if (!only(p, "mapId", "sceneGeneration", "x", "y", "coordination", "support", "battlefield", "intent") ||
      ("support" in p && !validSupport(p.support)) ||
      !natural(p.mapId) || !positive(p.sceneGeneration) ||
      !coordinate(p.x) || !coordinate(p.y) || !record(c) || !only(c, "schema", "sample_seq", "character_id", "policy",
        "eligible", "party_status", "party_id", "party_generation", "party_member_ids", "request_id", "goal_id", "reason",
        "terrain_left", "terrain_right", "players_complete", "visible_ids", "applied", "terrain_version", "platform_version", "advisory_version") ||
      ("advisory_version" in c && c.advisory_version !== 1) ||
      (c.platform_version != null && c.platform_version !== 1) || (c.terrain_version != null && !terrain(c.terrain_version)) ||
      ("battlefield" in p && (!("support" in p) || !validBattlefield(p.battlefield, c.terrain_version))) ||
      ("intent" in p && !validIntent(p.intent, c, p.support, p.battlefield)) ||
      c.schema !== 2 || c.sample_seq !== seq || c.character_id !== bot.characterId || !oneOf(c.policy, ["auto", "off"]) ||
      typeof c.eligible !== "boolean" || !oneOf(c.party_status, ["joined", "none", "unknown"]) ||
      [c.request_id, c.goal_id, c.reason].some(x => x != null && !id(x)) ||
      [c.party_id, c.party_generation].some(x => x != null && !positive(x)) ||
      [c.terrain_left, c.terrain_right].some(x => x != null && !Number.isSafeInteger(x)) ||
      (c.players_complete != null && typeof c.players_complete !== "boolean") ||
      (c.party_member_ids != null && (!Array.isArray(c.party_member_ids) || c.party_member_ids.length > 6 || !c.party_member_ids.every(positive))) ||
      (c.visible_ids != null && (!Array.isArray(c.visible_ids) || !c.visible_ids.every(positive)))) return false;
  const ack = c.applied;
  return ack == null || (record(ack) && only(ack, ...planKeys, "result", "reason", "hunt_version") && plan(ack) &&
    (!("advisory" in ack) || c.advisory_version === 1) &&
    oneOf(ack.result, ["hold", "positioning", "active", "released", "expired", "rejected"]) &&
    (ack.reason == null || id(ack.reason)) && (ack.hunt_version == null || positive(ack.hunt_version)));
}

// The caller owns authenticated bindings and the committed high-water mark, not the socket.
export function validateEvent<E extends CoopEvent>(event: E, raw: unknown, options: ValidationOptions): Decision<E>;
export function validateEvent(event: string, raw: unknown, options: ValidationOptions): Decision<CoopEvent>;
export function validateEvent(event: string, raw: unknown, options: ValidationOptions): Decision<CoopEvent> {
  const down = oneOf(event, DOWNSTREAM_EVENTS);
  if (!down && !oneOf(event, UPSTREAM_EVENTS)) return reject("unsupported_event");
  if (!record(raw)) return reject("invalid_payload");
  if (raw.v !== 1) return reject("unsupported_version");
  const { source, context, payload: p, sequence, observedAt, expiresAt } = raw;
  const { binding, now, capabilities } = options;
  const handshake = event === "session.hello" || event === "sync.snapshot";
  const timed = !handshake && event !== "telemetry.samples";
  if (!only(raw, "v", "messageId", "source", "context", "sequence", "observedAt", "payload",
      ...(down ? ["target"] : []), ...(timed ? ["expiresAt"] : [])) || !id(raw.messageId) || !record(source) ||
      !record(context) || !record(p) || !positive(sequence) || !positive(observedAt) || observedAt > now) return reject("invalid_payload");
  const bot = down ? raw.target : source;
  if (down && (!only(source, "environment", "serverId") || !id(source.serverId) || source.serverId !== options.serverId ||
      source.environment !== binding.environment)) return reject("identity_mismatch");
  if (!record(bot) || !only(bot, "environment", "workbench", "runId", "instanceId", "characterId", "sessionId") ||
      !oneOf(bot.environment, ["dev", "live"]) || typeof bot.workbench !== "string" || !/^[\p{L}\p{N}][\p{L}\p{N}_.-]*$/u.test(bot.workbench) ||
      !id(bot.runId) || ("instanceId" in bot && !id(bot.instanceId)) || ("characterId" in bot && !positive(bot.characterId)) ||
      ("sessionId" in bot && !id(bot.sessionId))) return reject("invalid_payload");
  if (!same(bot, binding) || (!oneOf(event, connection) && (!binding.instanceId || !binding.characterId || !binding.sessionId))) {
    return reject("identity_mismatch");
  }
  if (timed) {
    if (!positive(expiresAt) || expiresAt <= observedAt || (event === "state.update" && expiresAt - observedAt > FRESH) ||
        (event === "presence.heartbeat" && expiresAt - observedAt > 5000)) return reject("invalid_payload");
    if (expiresAt <= now) return reject("expired");
  }
  if (!handshake && capabilities && !capabilities.includes(event)) return reject("unsupported_capability");
  if (oneOf(event, connection) || event === "state.update") {
    if (!only(context)) return reject("invalid_payload");
  } else {
    if (!only(context, "missionId", "stageId", "attempt", "groupId", "rosterVersion", "sceneId", "partyRef") ||
        ![context.missionId, context.stageId, context.groupId, context.sceneId].every(id) || !positive(context.attempt) ||
        !positive(context.rosterVersion) || ("partyRef" in context && !id(context.partyRef))) return reject("invalid_payload");
    if (!options.context || !same(context, options.context) || context.partyRef !== options.context.partyRef) return reject("stale_attempt");
  }
  if (handshake) {
    if (!only(p, "capabilities", ...(down ? ["cursors"] : [])) || !Array.isArray(p.capabilities) || !p.capabilities.every(id) ||
        ("cursors" in p && (!record(p.cursors) || !Object.entries(p.cursors).every(([k, v]) => id(k) && natural(v))))) return reject("invalid_payload");
    if (p.capabilities.some(c => !CAPABILITIES.includes(c) || (capabilities && !capabilities.includes(c)))) return reject("unsupported_capability");
  } else if (event === "presence.heartbeat") {
    if (!only(p)) return reject("invalid_payload");
  } else if (event === "state.update") {
    if (!state(p, bot, sequence)) return reject("invalid_payload");
  } else if (event === "telemetry.samples") {
    if (!only(p, "samples") || !batch(p.samples, now)) return reject("invalid_payload");
    if (bot.characterId !== undefined && bot.characterId !== p.samples[0].character_id) return reject("identity_mismatch");
  } else if (event === "fact.observed" || event === "barrier.ready") {
    if (!natural(p.mapId) || !positive(p.sceneGeneration)) return reject("invalid_payload");
    if (event === "barrier.ready") {
      if (!only(p, "mapId", "sceneGeneration", "barrierId", "ready") || !id(p.barrierId) || typeof p.ready !== "boolean") return reject("invalid_payload");
    } else if (!only(p, "mapId", "sceneGeneration", "kind", "subject", "value", "basis") || !id(p.subject) || !natural(p.value) ||
        !oneOf(p.basis, ["direct", "reported", "inferred"]) || !(p.kind === "puzzle.clue" ||
        (p.kind === "scene.map" && p.basis === "direct" && p.value === p.mapId))) return reject("invalid_payload");
  } else {
    const a = p.assignment;
    const extra = event === "assignment.result" ? ["result"] : event === "fault.reported" ? ["code"] : [];
    if (!only(p, "assignmentId", "assignment", ...extra) || !id(p.assignmentId) || !record(a) || !plan(a) ||
        !only(a, ...planKeys, "schema", "bot_id", "issued_ms") || a.schema !== ("platforms" in a ? 3 : 2) ||
        !positive(a.issued_ms) || a.issued_ms > observedAt || !positive(expiresAt) || expiresAt !== a.lease_until_ms ||
        expiresAt - a.issued_ms > LEASE || (down && (event === "assignment.cancel") !== (a.phase === "release")) ||
        (event === "assignment.result" && !oneOf(p.result, results)) || (event === "fault.reported" && !id(p.code))) return reject("invalid_payload");
    const expected = options.assignment;
    if (a.bot_id !== `${bot.environment}/${bot.workbench}` || a.character_id !== bot.characterId || a.session_id !== bot.sessionId ||
        !expected || expected.assignmentId !== p.assignmentId || !same(a, expected.assignment) || !same(expected.assignment, a)) return reject("identity_mismatch");
  }
  if (raw.messageId === options.lastMessageId) return reject("duplicate");
  if (sequence <= (options.lastSequence ?? 0)) return reject("stale_sequence");
  return { ok: true, code: "accept", message: raw as CoopMessage };
}
