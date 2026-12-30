// Manual and billable. Only synthetic data: never invoke a workbench or send a game message.
import { setImmediate } from "node:timers/promises";
import { chatConfig } from "../lib/coop/chat-config.ts";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";
import { POLL } from "../lib/fleet/protocol.ts";
import { bag, cases, scoreFacts } from "./chat-facts-cases.ts";

if (process.env.CI) throw new Error("真实模型评测只能在本地手动运行");
const repeats = Number(process.argv[2] ?? 1);
if (!Number.isInteger(repeats) || repeats < 1 || repeats > 30) throw new Error("每场景重复次数应为 1～30");
const config = chatConfig("dev", process.env);
if (!config) throw new Error("需要配置开发服聊天模型");
const generate = chatModel(config);
const actors: ChatActor[] = ["小麦", "小雨"].map((name, i) => ({ name, bot: `dev/test${i}`, characterId: i + 1,
  sessionId: name, level: 41 + i, job: 230, enabled: true, party: { id: 7, generation: 1, members: [1, 2, 3] } }));
console.error(`${config.model} / ${config.reasoning ?? "default"}：${cases.length * repeats} 轮，最多 ${cases.length * repeats * 2} 次模型请求`);
for (const sample of cases) {
  let matched = 0, crossed = 0;
  for (let i = 0; i < repeats; i++) {
    // Vary data ownership independently of recipient order, keeping names fixed.
    const swap = (sample.tool || sample.recall === "unknown") && i % 2 === 1;
    const expected = swap ? sample.values.toReversed() : sample.values;
    const order = i % 4 >= 2 ? actors.toReversed() : actors;
    const inbox: ChatMessage[] = order.map(actor => ({ actor, slot: 1, id: `msg_${actor.characterId}`, created_ms: 1000,
      channel: "party", sender: "小舟", text: sample.text + (sample.recall ? "" : "每人只用阿拉伯数字报自己的。"), kind: "heard", source: "chat" }));
    if (sample.history) inbox.unshift({ actor: actors[0], slot: 2, id: "spoken", created_ms: 0, channel: "party",
      sender: actors[0].name, text: sample.history, kind: "sent", source: "director", reply_to: "earlier" });
    const replies = new Map<string, string>();
    const log = new ChatLog();
    const requests: ReturnType<typeof generate>[] = [];
    const director = new ChatDirector({ poll: () => ({ actors, messages: inbox.splice(0) }), pending: () => true,
      reply: (m, text) => { replies.set(m.actor.name, text); return true; } }, (...args) => {
      const request = generate(...args);
      requests.push(request);
      return request;
    }, log, async bot => {
      const index = actors.findIndex(a => a.bot === bot), actor = actors[index];
      const value = (tool: string) => tool === sample.tool ? expected[index][0] : 5;
      return { name: actor.name, character_id: actor.characterId, stats: { hp: value("getCharacterStats"), max_hp: 920 },
        skills: { complete: true, items: [{ id: 2301002, name: "治疗术", level: value("getSkills") }] },
        equipment: { complete: true, items: [{ id: 1372000, part: "武器", name: "魔法短杖", attributes: { magic_attack: value("getEquipment") } }] },
        inventory: bag(swap ? 1 - index : index) };
    });
    director.poll(1000);
    director.poll(1000 + POLL);
    for (const request of requests) {
      await Promise.allSettled([request]);
      await setImmediate();
    }
    for (let step = 1; step <= 3; step++) director.poll(1000 + POLL + step * 1500);
    const [row] = log.view().rows;
    const { queries } = log.view(row.id).detail!;
    const score = scoreFacts(sample, expected, actors.map(a => replies.get(a.name)), actors.map(a =>
      queries.some(q => q.actor === a.name && (!sample.tool || q.name === sample.tool) && q.state === "ok")));
    const hit = score.matched && (row.status === "submitted" || row.status === "silent");
    if (hit) matched++;
    if (score.crossed) crossed++;
    console.log(JSON.stringify({ sample: sample.name, iteration: i, hit, crossed: score.crossed, question: sample.text, history: sample.history,
      expected, actors: actors.map(a => a.name), requests: requests.length,
      elapsedMs: row.elapsedMs, inputTokens: row.inputTokens, outputTokens: row.outputTokens, status: row.status,
      queries: queries.map(q => [q.actor, q.name, q.arguments]), replies: Object.fromEntries(replies) }));
  }
  console.log(JSON.stringify({ summary: sample.name, repeats, matched, crossed }));
}
