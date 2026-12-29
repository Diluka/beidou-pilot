import { randomUUID } from "node:crypto";
import type { ChatCall, ChatDetail, ChatSummary, Scene } from "./chat-log-view.ts";
import type { ChatMessage } from "./chat-mailbox.ts";

type Dispatch = { round: ChatDetail; call: ChatCall; key: string; at: number };

// Native sent events have their own ids, not the id of the incoming chat request.
function matchKey(message: ChatMessage, text: string) {
  const { actor, channel, sender, target } = message;
  return JSON.stringify([actor.bot, actor.sessionId, actor.characterId, channel,
    channel === "whisper" ? target ?? sender : actor.party?.generation, text]);
}

// Owned by one environment's chat worker. Never publish chat bodies to the fleet stream or disk.
export class ChatLog {
  private readonly rounds: ChatDetail[] = [];
  private readonly pending = new Set<Dispatch>();

  begin(scene: Scene, instructions: string, now: number) {
    const round: ChatDetail = {
      id: randomUUID(), startedAt: now, status: "generating", channel: scene.channel,
      sender: scene.history.find(row => row.focus)!.sender, actors: scene.actors.map(actor => actor.name),
      historyCount: scene.history.length, instructions, scene, calls: [], callCount: 0, sentCount: 0,
    };
    this.rounds.unshift(round);
    if (this.rounds.length > 100) this.rounds.pop();
    return round;
  }

  submitted(round: ChatDetail, call: ChatCall, message: ChatMessage, text: string, now: number) {
    call.state = "submitted";
    call.submittedAt = now;
    if (!round.calls.some(c => c.state === "pending")) round.status = "submitted";
    this.pending.add({ round, call, key: matchKey(message, text), at: now });
  }

  observe(message: ChatMessage) {
    const key = matchKey(message, message.text);
    for (const item of this.pending) {
      if (item.key !== key || item.at > message.created_ms || message.created_ms - item.at >= 20_000) continue;
      item.call.state = "sent";
      item.call.sentAt = message.created_ms;
      if (++item.round.sentCount === item.round.callCount) item.round.status = "sent";
      this.pending.delete(item);
      break;
    }
  }

  prune(now: number) {
    while (this.rounds.length && now - this.rounds.at(-1)!.startedAt >= 30 * 60_000) this.rounds.pop();
    for (const item of this.pending) {
      if (now - item.at < 20_000 && this.rounds.includes(item.round)) continue;
      this.pending.delete(item);
      item.call.state = "unconfirmed";
      if (item.round.status === "submitted") item.round.status = "unconfirmed";
    }
  }

  view(id?: string) {
    const rows = this.rounds.map<ChatSummary>(({ id, startedAt, elapsedMs, channel, sender, actors,
      historyCount, status, callCount, sentCount, inputTokens, outputTokens }) => ({
      id, startedAt, elapsedMs, channel, sender, actors, historyCount, status, callCount, sentCount, inputTokens, outputTokens,
    }));
    return { rows, detail: id ? this.rounds.find(row => row.id === id) : undefined };
  }
}
