import { FRESH } from "../fleet/protocol.ts";
import type { FleetStore } from "../fleet/store.ts";
import type { ReceiptIssue, Submission } from "./chat-trace.ts";

export type ChatActor = {
  bot: string; name: string; level: number; job: number; characterId: number; sessionId: string; enabled: boolean;
  party?: { id: number; generation: number; members: number[] };
  mapId?: number; sceneGeneration?: number; mapName?: string; channel?: number; partyRole?: "队长" | "队员";
};
export type ChatMessage = {
  actor: ChatActor; slot: number; id: string; created_ms: number; channel: "whisper" | "party"; sender: string; text: string;
  kind: "heard" | "context" | "sent"; source: string; reply_to?: string; target?: string;
};

const lifetime = 20_000, leaseMs = 5000;
type Lease = {
  session: string; character: number; start: number; expires: number;
  pending: Map<number, ChatMessage>;
};

function record(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function positive(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

function line(value: unknown): value is string {
  return typeof value === "string" && !!value.trim() && !/[\p{Cc}\u2028\u2029]/u.test(value);
}

function actorFrom(bot: string, state: { stamp: number; content: string } | undefined, now: number): ChatActor | undefined {
  if (!state || state.stamp > now || now - state.stamp >= FRESH) return;
  const data: unknown = JSON.parse(state.content);
  if (!record(data) || data.mode !== "agent" || !line(data.session_id) || /[\s=]/u.test(data.session_id)) return;
  const c = data.coordination, a = data.chat_actor;
  if (!record(c) || !positive(c.character_id) || !record(a) || !line(a.name) || !positive(a.level) ||
      !(a.job === 0 || positive(a.job)) || typeof a.enabled !== "boolean") return;
  const actor: ChatActor = { bot, name: a.name, level: a.level, job: a.job, characterId: c.character_id,
    sessionId: data.session_id, enabled: a.enabled };
  if (data.map_id === 0 || (positive(data.map_id) && data.map_id <= 2147483647)) actor.mapId = data.map_id;
  if (positive(data.scene_generation)) actor.sceneGeneration = data.scene_generation;
  if (line(a.map_name) && a.map_name.length <= 128) actor.mapName = a.map_name;
  if (positive(a.channel) && a.channel <= 20) actor.channel = a.channel;
  const members = c.party_member_ids;
  if (c.party_status === "joined" && positive(c.party_id) && positive(c.party_generation) && Array.isArray(members) &&
      members.length <= 6 && members.every(positive) && new Set(members).size === members.length && members.includes(c.character_id)) {
    Object.freeze(members);
    actor.party = Object.freeze({ id: c.party_id, generation: c.party_generation, members });
    if (a.party_role === "leader") actor.partyRole = "队长";
    if (a.party_role === "member" && members.length > 1) actor.partyRole = "队员";
  }
  return Object.freeze(actor);
}

function parseMessage(data: Record<string, unknown>, actor: ChatActor, slot: number, start: number, now: number): ChatMessage | ReceiptIssue {
  if (data.session_id !== actor.sessionId || data.character_id !== actor.characterId ||
      (data.kind === "sent" && data.sender !== actor.name)) return "web_identity";
  if (typeof data.id !== "string" || !/^[\w.-]{1,128}$/.test(data.id) || !positive(data.created_ms) ||
      !line(data.sender) || !line(data.text) ||
      (data.kind !== "heard" && data.kind !== "context" && data.kind !== "sent")) return "web_invalid";
  if (data.created_ms < start) return "web_before_lease";
  if (data.created_ms > now) return "web_future";
  if (now - data.created_ms >= lifetime) return "web_expired";
  // Older clients have no local attribution. Their sent history cannot confirm a tool call.
  const source = data.source === undefined ? { heard: "chat", context: "context", sent: "script" }[data.kind] : data.source;
  const { reply_to } = data;
  if (typeof source !== "string" || !/^[\w.-]{1,32}$/.test(source) || (data.kind === "heard" && source !== "chat")) return "web_invalid";
  if (reply_to !== undefined && (data.kind !== "sent" || typeof reply_to !== "string" || !/^[\w.-]{1,128}$/.test(reply_to))) return "web_invalid";
  if (source === "director" && !reply_to) return "web_invalid";
  let target: string | undefined;
  if (data.kind === "sent" && data.channel === "whisper") {
    if (!line(data.target)) return "web_invalid";
    target = data.target;
  } else if ("target" in data) return "web_invalid";
  if (data.channel === "party") {
    if (!actor.party || data.party_id !== actor.party.id || data.party_generation !== actor.party.generation) return "web_party";
  } else if (data.channel !== "whisper" || "party_id" in data || "party_generation" in data) return "web_invalid";
  return Object.freeze({ actor, slot, id: data.id, created_ms: data.created_ms, channel: data.channel,
    kind: data.kind, source, reply_to, sender: data.sender, target, text: data.text });
}

function current(message: ChatMessage, actor: ChatActor, now: number) {
  const old = message.actor, party = actor.party;
  return message.created_ms <= now && now - message.created_ms < lifetime && actor.enabled &&
    old.sessionId === actor.sessionId && old.characterId === actor.characterId && old.name === actor.name &&
    (message.channel === "whisper" || (party && old.party?.id === party.id &&
      old.party.generation === party.generation && old.party.members.length === party.members.length &&
      old.party.members.every(id => party.members.includes(id))));
}

// A missing publication or a malformed document invalidates only this slot or role. Never log chat bodies.
function publicationError(error: unknown) {
  if (!(error instanceof SyntaxError || (error as NodeJS.ErrnoException).code)) throw error;
}

export class ChatMailbox {
  private readonly store: FleetStore;
  private leases = new Map<string, Lease>();
  private readonly seen = new Map<string, number>();

  constructor(store: FleetStore) {
    this.store = store;
  }

  poll(now: number, discard?: (bot: string, id: string, issue: ReceiptIssue, slot: number) => void): { actors: ChatActor[]; messages: ChatMessage[] } {
    const actors: ChatActor[] = [], messages: ChatMessage[] = [];
    const active = new Map<string, Lease>();
    for (const [key, expiry] of this.seen) if (expiry <= now) this.seen.delete(key);
    for (const bot of this.store.discover("state.json")) {
      try {
        const files = this.store.chat(bot);
        if (!files) continue;
        const actor = actorFrom(bot, files.state, now);
        if (!actor) continue;
        actors.push(actor);
        let lease = this.leases.get(bot);
        if (!actor.enabled) {
          files.configure();
          lease = undefined;
        } else {
          // Never replay the previous worker's requests after restart or a change of controller.
          if (!lease || lease.session !== actor.sessionId || lease.character !== actor.characterId || lease.expires <= now) {
            lease = { session: actor.sessionId, character: actor.characterId, start: now, expires: 0, pending: new Map() };
          }
          if (lease.expires - now <= leaseMs / 2) {
            if (!files.configure(`session_id=${actor.sessionId}\nexpires_ms=${now + leaseMs}\n`)) continue;
            lease.expires = now + leaseMs;
          }
          active.set(bot, lease);
          for (const [slot, message] of lease.pending) if (!current(message, actor, now)) lease.pending.delete(slot);
        }
        for (let slot = 1; slot <= 8; slot++) {
          try {
            const raw = files.take(slot);
            if (raw === undefined) continue;
            lease?.pending.delete(slot);
            const data: unknown = JSON.parse(raw);
            if (!record(data)) continue;
            const message = lease ? parseMessage(data, actor, slot, lease.start, now) : "web_disabled";
            if (typeof message === "string") {
              if (data.kind === "sent" && typeof data.reply_to === "string") discard?.(bot, data.reply_to, message, slot);
              continue;
            }
            const key = `${bot}/${message.id}`;
            if (this.seen.has(key)) {
              if (message.reply_to) discard?.(bot, message.reply_to, "web_duplicate", slot);
              continue;
            }
            this.seen.set(key, message.created_ms + lifetime);
            if (message.kind === "heard") lease!.pending.set(slot, message);
            messages.push(message);
          } catch (error) {
            publicationError(error);
          }
        }
      } catch (error) {
        publicationError(error);
      }
    }
    this.leases = active;
    return { actors, messages };
  }

  pending(message: ChatMessage) {
    return this.leases.get(message.actor.bot)?.pending.get(message.slot) === message;
  }

  currentActor(message: ChatMessage, now: number): ChatActor | undefined {
    const lease = this.leases.get(message.actor.bot);
    if (!lease || lease.pending.get(message.slot) !== message || lease.expires <= now) return;
    try {
      const bot = message.actor.bot;
      const actor = actorFrom(bot, this.store.chat(bot)?.state, now);
      if (actor && current(message, actor, now)) return actor;
    } catch (error) {
      publicationError(error);
    }
  }

  reply(message: ChatMessage, text: string, now: number): Submission {
    const { actor: { bot }, slot } = message;
    const lease = this.leases.get(bot);
    if (!lease || lease.pending.get(slot) !== message) return "web_revoked";
    lease.pending.delete(slot);
    if (lease.expires <= now) return "web_lease";
    if (!line(text) || /^\s*[#/@!]/u.test(text) ||
        Array.from(text).reduce((size, ch) => size + (ch.charCodeAt(0) < 128 ? 1 : 2), 0) > 120) return "web_text";
    try {
      const files = this.store.chat(bot);
      const actor = actorFrom(bot, files?.state, now);
      if (!files || !actor) return "web_heartbeat";
      if (!current(message, actor, now)) return "web_changed";
      return files.deliver(slot, `id=${message.id}\ntext=${text}\n`) ? "web_submitted" : "web_occupied";
    } catch (error) {
      publicationError(error);
      return "web_write_failed";
    }
  }
}
