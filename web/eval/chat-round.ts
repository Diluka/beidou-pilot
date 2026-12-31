import { setImmediate } from "node:timers/promises";
import { ChatDirector, type chatModel } from "../lib/coop/chat-director.ts";
import type { ReadFacts } from "../lib/coop/chat-facts.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";
import { POLL } from "../lib/fleet/protocol.ts";

// A new in-memory conversation per draw. Only the last player message triggers generation.
export async function replyToLast({ actors, messages }: { actors: ChatActor[]; messages: ChatMessage[] },
  generate: ReturnType<typeof chatModel>, read?: ReadFacts) {
  const now = messages.at(-1)!.created_ms;
  const inbox = messages.slice();
  const log = new ChatLog();
  const replies: { actor: string; text: string }[] = [];
  const requests: ReturnType<typeof generate>[] = [];
  const director = new ChatDirector({
    poll: () => ({ actors, messages: inbox.splice(0) }), pending: () => true,
    reply: (message, text) => { replies.push({ actor: message.actor.name, text }); return "web_submitted"; },
  }, (...args) => {
    const request = generate(...args);
    requests.push(request);
    return request;
  }, log, read);
  director.poll(now);
  director.poll(now + POLL);
  // The director consumes failures and records them in the log. A lookup can append one continuation.
  for (const request of requests) {
    await Promise.allSettled([request]);
    await setImmediate();
  }
  for (let step = 1; step <= 3; step++) director.poll(now + POLL + step * 1500);
  const { rows } = log.view();
  if (rows.length !== 1 || !requests.length || requests.length > (read ? 2 : 1)) throw new Error("评测应只生成最后一轮");
  const detail = log.view(rows[0].id).detail!;
  director.close();
  return { detail, replies, requests: requests.length };
}
