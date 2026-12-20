import { createHash } from "node:crypto";
import fs from "node:fs";
import type { IncomingMessage } from "node:http";
import path from "node:path";
import type { BotSource, CoopMessage } from "./protocol.ts";

function fields(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// All these files are replaced during normal startup, close and role changes.
// A missing, torn or redirected publication cannot attest to an identity.
function publication(file: string) {
  try {
    const stat = fs.lstatSync(file, { throwIfNoEntry: false });
    if (!stat?.isFile() || fs.realpathSync(file) !== file) return;
    const data: unknown = JSON.parse(fs.readFileSync(file, "utf8"));
    if (fields(data)) return { data, stamp: stat.mtimeMs };
  } catch (error) {
    if (!(error instanceof SyntaxError || (error as NodeJS.ErrnoException).code)) throw error;
  }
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
  function matches(source: BotSource, now: number, state?: CoopMessage<"state.update">) {
    if (source.instanceId === undefined && source.characterId === undefined && source.sessionId === undefined) return true;
    if (!source.instanceId || !source.sessionId || source.characterId !== characterId || !characterId) return false;
    const native = publication(bridge)?.data;
    const bot = publication(path.join(role, "bot/state.json"));
    return !!native && native.run_id === runId && native.instance_id === source.instanceId && native.ready === true &&
      typeof native.observed_at_ms === "number" && native.observed_at_ms <= now && now - native.observed_at_ms <= 1000 &&
      fields(native.character) && native.character.id === characterId && Array.isArray(native.scripts) &&
      native.scripts.some(s => fields(s) && s.id === source.sessionId && s.status === "running") &&
      !!bot && now - bot.stamp < 2500 && bot.data.mode === "agent" && bot.data.session_id === source.sessionId &&
      fields(bot.data.coordination) && bot.data.coordination.character_id === characterId &&
      (!state || (native.map_id === state.payload.mapId && native.scene_generation === state.payload.sceneGeneration &&
        bot.data.coordination.sample_seq === state.sequence && bot.data.coordination.eligible === true &&
        bot.data.coordination.request_id === state.payload.coordination.request_id &&
        bot.data.coordination.goal_id === state.payload.coordination.goal_id));
  }
  return { binding, characterId, current, matches };
}
