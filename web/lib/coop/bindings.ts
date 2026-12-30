import { createHash } from "node:crypto";
import fs from "node:fs";
import type { IncomingMessage } from "node:http";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";
import { positiveInt32, validGeneration } from "../quick-actions.ts";
import { seesOnce } from "./advice.ts";
import { validBattlefield, validIntent, validSupport, type BotSource, type CoopMessage } from "./protocol.ts";

function fields(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function sameIds(ids: unknown, expected?: number[] | null) {
  if (!Array.isArray(ids) || !expected || ids.length !== expected.length || !ids.every(Number.isSafeInteger)) return false;
  const sorted = expected.toSorted();
  return ids.toSorted().every((id, i) => id === sorted[i]);
}

// All these files are replaced during normal startup, close and role changes.
// A missing, torn or redirected publication cannot attest to an identity.
export function publication(file: string) {
  try {
    const stat = fs.lstatSync(file, { throwIfNoEntry: false });
    if (!stat?.isFile() || fs.realpathSync(file) !== file) return;
    const data: unknown = JSON.parse(fs.readFileSync(file, "utf8"));
    if (fields(data)) return { data, stamp: stat.mtimeMs };
  } catch (error) {
    if (!(error instanceof SyntaxError || (error as NodeJS.ErrnoException).code)) throw error;
  }
}

// The coordination sample has a roster, but no captain. Only the current
// client's party observation can name one, even for bots not hunting.
export function readFleetParty(root: string, id: string, now: number) {
  const runtime = path.join(root, "private/workbenches", id, "runtime/default");
  const host = publication(path.join(runtime, "host.json"))?.data;
  if (!host || typeof host.run_id !== "string" || !/^[a-zA-Z0-9][\w.-]*$/.test(host.run_id) ||
      !positiveInt32(host.character_id)) return;
  const native = publication(path.join(runtime, host.run_id, "runtime/bridge/state.json"))?.data;
  if (!native || native.run_id !== host.run_id || native.ready !== true ||
      typeof native.observed_at_ms !== "number" || native.observed_at_ms > now || now - native.observed_at_ms > 1000 ||
      !fields(native.character) || native.character.id !== host.character_id) return;
  const party = native.character.party;
  if (!fields(party) || party.status !== "joined" || !positiveInt32(party.id) || !validGeneration(party.generation) ||
      !positiveInt32(party.leader_id) || !Array.isArray(party.member_ids) || party.member_ids.length > 6 ||
      !party.member_ids.every(positiveInt32) || new Set(party.member_ids).size !== party.member_ids.length ||
      !party.member_ids.includes(host.character_id) || !party.member_ids.includes(party.leader_id)) return;
  const visible = Array.isArray(native.players) ? native.players.filter(fields).filter(p => p.character_id === party.leader_id) : [];
  const name = visible.length === 1 ? visible[0].name : null;
  return { characterId: host.character_id, partyId: party.id, generation: party.generation,
    leaderId: party.leader_id, leaderName: typeof name === "string" ? name.trim() : "" };
}

export function botNetwork(request: IncomingMessage) {
  const local = request.socket.localAddress?.replace(/^::ffff:/, "");
  if (local === `${process.env.BEIDOU_COOP_DEV_NET || "10.251.240"}.2`) return "dev";
  if (local === `${process.env.BEIDOU_COOP_LIVE_NET || "10.251.241"}.2`) return "live";
}

export function hasWorkbench(root: string, environment: string, workbench: string) {
  const account = path.join(root, "private/workbenches", environment, workbench, "account.json");
  try {
    return !!fs.lstatSync(account, { throwIfNoEntry: false })?.isFile() && fs.realpathSync(account) === account;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code) return false;
    throw error;
  }
}

export function authenticateBot(root: string, request: IncomingMessage, auth: unknown) {
  const environment = botNetwork(request);
  if (!environment || !fields(auth) || auth.environment !== environment) return;
  const { workbench, runId, token } = auth;
  if (typeof workbench !== "string" || !/^[\p{L}\p{N}][\p{L}\p{N}_.-]*$/u.test(workbench) ||
      typeof runId !== "string" || !/^[a-zA-Z0-9][\w.-]*$/.test(runId) ||
      typeof token !== "string" || !/^[0-9a-f]{64}$/.test(token)) return;
  const hash = createHash("sha256").update(token).digest("hex");
  const peer = request.socket.remoteAddress?.replace(/^::ffff:/, "");
  const role = path.join(root, "private/workbenches", environment, workbench);
  const runtime = path.join(role, "runtime/default");
  const registration = path.join(root, "private/coop-bindings", environment, workbench, "registration.json");
  const binding: BotSource = { environment, workbench, runId };
  const current = () => {
    const record = publication(registration)?.data;
    if (!record || record.runId !== runId || record.address !== peer || record.tokenHash !== hash) return;
    const host = publication(path.join(runtime, "host.json"))?.data;
    if (host?.run_id !== runId || host.container_id !== record.containerId ||
        (host.character_id ?? null) !== record.characterId) return;
    return record;
  };
  const record = current();
  if (!record) return;
  const characterId = record.characterId;
  const bridge = path.join(runtime, runId, "runtime/bridge/state.json");
  function evidence(source: BotSource, now: number) {
    if (!source.instanceId || !source.sessionId || source.characterId !== characterId || !characterId) return;
    const native = publication(bridge)?.data;
    const bot = publication(path.join(role, "bot/state.json"));
    if (native && native.run_id === runId && native.instance_id === source.instanceId && native.ready === true &&
      typeof native.observed_at_ms === "number" && native.observed_at_ms <= now && now - native.observed_at_ms <= 1000 &&
      fields(native.character) && native.character.id === characterId && Array.isArray(native.scripts) &&
      native.scripts.some(s => fields(s) && s.id === source.sessionId && s.status === "running") &&
      !!bot && now - bot.stamp < 2500 && bot.data.mode === "agent" && bot.data.session_id === source.sessionId &&
      fields(bot.data.coordination) && bot.data.coordination.character_id === characterId) {
      return { native, party: native.character.party, bot, sample: bot.data.coordination };
    }
  }
  function matches(source: BotSource, now: number, state?: CoopMessage<"state.update">) {
    if (source.instanceId === undefined && source.characterId === undefined && source.sessionId === undefined) return true;
    const latest = evidence(source, now);
    if (!latest) return false;
    const { native, sample } = latest;
    return !state || (native.map_id === state.payload.mapId && native.scene_generation === state.payload.sceneGeneration &&
      sample.sample_seq === state.sequence && sample.eligible === true &&
      sample.request_id === state.payload.coordination.request_id && sample.goal_id === state.payload.coordination.goal_id);
  }
  function supportVisible(state: CoopMessage<"state.update">, now: number) {
    const latest = evidence(state.source, now);
    if (!latest) return;
    const { native, party, bot, sample } = latest;
    const { mapId, sceneGeneration, coordination: c } = state.payload;
    // Synchronized publishers can be one disk sample ahead of the ACK. The new
    // sample can veto the old observation, but cannot extend or replace it.
    const stamp = Math.floor(bot.stamp);
    const advanced = sample.sample_seq === state.sequence + 1;
    if (advanced) {
      if (stamp <= state.observedAt || stamp > now || !validSupport(bot.data.support)) return;
    } else if (stamp !== state.observedAt || sample.sample_seq !== state.sequence) return;
    // A new local observation can revoke a distress report before the next network update arrives.
    if (state.payload.support?.pressure && (!fields(bot.data.support) || bot.data.support.pressure !== true ||
        bot.data.support.max_hp !== state.payload.support.max_hp || sample.request_id !== c.request_id ||
        sample.goal_id !== c.goal_id)) return;
    const published = sample.visible_ids;
    if (native.map_id !== mapId || native.scene_generation !== sceneGeneration ||
        bot.data.map_id !== mapId || bot.data.scene_generation !== sceneGeneration ||
        sample.policy !== "auto" || sample.party_status !== "joined" || sample.party_id !== c.party_id ||
        sample.party_generation !== c.party_generation || !sameIds(sample.party_member_ids, c.party_member_ids) ||
        sample.players_complete !== true || !Array.isArray(published) ||
        (advanced ? !published.every(id => Number.isSafeInteger(id) && id > 0) : !sameIds(published, c.visible_ids)) ||
        !fields(party) || party.status !== "joined" || party.id !== c.party_id || party.generation !== c.party_generation ||
        !sameIds(party.member_ids, c.party_member_ids) || native.players_complete !== true || !Array.isArray(native.players)) return;
    const ids: number[] = [];
    for (const player of native.players) {
      if (!fields(player) || typeof player.character_id !== "number" ||
          !Number.isSafeInteger(player.character_id) || player.character_id <= 0) return;
      ids.push(player.character_id);
    }
    const field = state.payload.battlefield;
    const battlefield = !!field && sample.terrain_version === field.terrain &&
      (advanced ? validBattlefield(bot.data.battlefield, field.terrain) : isDeepStrictEqual(bot.data.battlefield, field));
    const original = state.payload.intent;
    const currentIntent = bot.data.intent;
    // ETA can move between publications; only the original estimate and deadline are shared.
    const intent = battlefield && !!original && validIntent(currentIntent, sample, bot.data.support, bot.data.battlefield) &&
      isDeepStrictEqual(advanced ? { ...currentIntent, eta_ms: original.eta_ms } : currentIntent, original);
    return { advanced, battlefield, intent, sees: (id: number) => seesOnce(ids, id) && seesOnce(published, id) };
  }
  return { binding, characterId, current, matches, supportVisible };
}
