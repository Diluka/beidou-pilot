import { randomUUID } from "node:crypto";
import type { ChatCall, ChatDetail, ChatLine, ChatSession, ChatSummary, Scene } from "./chat-log-view.ts";
import type { ChatMessage } from "./chat-mailbox.ts";
import { withClientTrace, type ReceiptIssue, type Submission } from "./chat-trace.ts";
import type { FleetStore } from "../fleet/store.ts";

type Dispatch = { round: ChatDetail; call: ChatCall; at: number };

// The receiving client binds the original id to its queue entry, independent of model output.
function matchKey(message: ChatMessage, requestId: string) {
  const { actor, channel, sender, target } = message;
  return JSON.stringify([actor.bot, actor.sessionId, actor.characterId, channel, requestId,
    channel === "whisper" ? target ?? sender : [actor.party!.id, actor.party!.generation]]);
}

// Owned by one environment's chat worker. Never publish chat bodies to the fleet stream or disk.
export class ChatLog {
  private readonly rounds: { detail: ChatDetail; messages: ChatLine[]; focus: ChatLine }[] = [];
  private readonly pending = new Map<string, Dispatch>();
  private readonly bindings = new WeakMap<ChatCall, { bot: string; sessionId: string; key: string }>();
  private readonly store?: FleetStore;

  constructor(store?: FleetStore) {
    this.store = store;
  }

  begin(scene: Scene, instructions: string, now: number, conversation: { id: string; history: ChatLine[] }) {
    const focus = conversation.history[scene.history.findIndex(row => row.focus)];
    const round: ChatDetail = {
      id: randomUUID(), sessionId: conversation.id, startedAt: now, status: "generating", channel: scene.channel,
      sender: focus.sender, actors: scene.actors.map(actor => actor.name),
      historyCount: scene.history.length, instructions, scene, calls: [], callCount: 0, sentCount: 0,
      queries: [], queryCount: 0,
    };
    this.rounds.unshift({ detail: round, messages: conversation.history.slice(), focus });
    if (this.rounds.length > 100) this.rounds.pop();
    return round;
  }

  dispatch(round: ChatDetail, call: ChatCall, message: ChatMessage, now: number, result: Submission) {
    call.replyTo = message.id;
    call.trace = [{ at: now, code: result, slot: message.slot }];
    if (result !== "web_submitted") {
      call.state = "failed";
      return;
    }
    call.state = "submitted";
    call.submittedAt = now;
    if (!round.calls.some(c => c.state === "pending")) round.status = "submitted";
    const key = matchKey(message, message.id);
    this.bindings.set(call, { bot: message.actor.bot, sessionId: message.actor.sessionId, key });
    this.pending.set(key, { round, call, at: now });
  }

  // A rejected receipt may explain a gap, but never changes the call state or enters the transcript.
  discard(bot: string, id: string, issue: ReceiptIssue, slot: number, now: number, key?: string) {
    for (const { detail } of this.rounds) {
      for (const call of detail.calls) {
        if (call.replyTo !== id || (call.state !== "submitted" && call.state !== "unconfirmed")) continue;
        const binding = this.bindings.get(call);
        if (binding?.bot !== bot) continue;
        const code = key === binding.key ? "web_late" : issue;
        if (!call.trace?.some(step => step.code === code)) call.trace?.push({ at: now, code, slot });
        return;
      }
    }
  }

  observe(message: ChatMessage, line: ChatLine, now: number) {
    if (message.kind !== "sent" || !message.reply_to) return;
    const { actor, reply_to, slot } = message;
    if (message.source !== "director") return this.discard(actor.bot, reply_to, "web_source", slot, now);
    const key = matchKey(message, message.reply_to);
    const item = this.pending.get(key);
    if (!item) return this.discard(actor.bot, reply_to, "web_conversation", slot, now, key);
    item.call.state = "sent";
    item.call.sentAt = message.created_ms;
    item.call.trace?.push({ at: now, code: "web_confirmed", slot });
    // A final reply need not appear in any subsequent prompt.
    this.rounds.find(entry => entry.detail === item.round)?.messages.push(line);
    if (++item.round.sentCount === item.round.callCount) item.round.status = "sent";
    this.pending.delete(key);
  }

  prune(now: number) {
    while (this.rounds.length && now - this.rounds.at(-1)!.detail.startedAt >= 30 * 60_000) this.rounds.pop();
    for (const [key, item] of this.pending) {
      if (now - item.at < 20_000 && this.rounds.some(entry => entry.detail === item.round)) continue;
      this.pending.delete(key);
      item.call.state = "unconfirmed";
      item.call.trace?.push({ at: now, code: "web_timeout" });
      if (item.round.status === "submitted") item.round.status = "unconfirmed";
    }
  }

  private session(id: string): ChatSession | undefined {
    // Overlapping 32-line prompts share the same observations, not necessarily unique text or timestamps.
    const lines = new Map<number, ChatLine>();
    const triggers = new Map<number, string>();
    for (const { detail, messages, focus } of this.rounds) {
      if (detail.sessionId !== id) continue;
      triggers.set(focus.seq, detail.id);
      for (const line of messages) lines.set(line.seq, line);
    }
    if (!lines.size) return;
    const messages = [...lines.values()].sort((a, b) => a.seq - b.seq).map(({ seq, time, sender, source, text, outgoing }) =>
      ({ seq, time, sender, source, text, outgoing, roundId: triggers.get(seq) }));
    return { id, messages };
  }

  view(id?: string, sessionId?: string) {
    const rows = this.rounds.map<ChatSummary>(({ detail: { id, sessionId, startedAt, elapsedMs, channel, sender, actors,
      historyCount, status, callCount, sentCount, queryCount, inputTokens, outputTokens } }) => ({
      id, sessionId, startedAt, elapsedMs, channel, sender, actors, historyCount, status, callCount, sentCount, queryCount, inputTokens, outputTokens,
    }));
    let detail = id ? this.rounds.find(row => row.detail.id === id && (!sessionId || row.detail.sessionId === sessionId))?.detail : undefined;
    const store = this.store;
    if (detail && store) {
      const { channel, calls } = detail;
      detail = { ...detail, calls: calls.map(call => {
        const binding = this.bindings.get(call);
        return binding ? withClientTrace(store, call, binding.bot, binding.sessionId, channel) : call;
      }) };
    }
    return { rows, detail, session: sessionId ? this.session(sessionId) : undefined };
  }
}
