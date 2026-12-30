// Manual and billable. Only synthetic data: never invoke a workbench or send a game message.
import { setImmediate } from "node:timers/promises";
import { chatConfig } from "../lib/coop/chat-config.ts";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";
import { POLL } from "../lib/fleet/protocol.ts";

if (process.env.CI) throw new Error("真实模型评测只能在本地手动运行");
const repeats = Number(process.argv[2] ?? 1);
if (!Number.isInteger(repeats) || repeats < 1 || repeats > 30) throw new Error("每场景重复次数应为 1～30");
const config = chatConfig("dev", process.env);
if (!config) throw new Error("需要配置开发服聊天模型");
const generate = chatModel(config);
const actors: ChatActor[] = ["小麦", "小雨"].map((name, i) => ({ name, bot: `dev/test${i}`, characterId: i + 1,
  sessionId: name, level: 41 + i, job: 230, enabled: true, party: { id: 7, generation: 1, members: [1, 2, 3] } }));
const cases = [
  { text: "小麦和小雨，你俩现在各几级？", tool: "", values: [41, 42] },
  { text: "你们俩各自现在还有多少点 HP？不要报上限。", tool: "getCharacterStats", values: [357, 689] },
  { text: "你们两人各自的治疗术学到几级了？", tool: "getSkills", values: [12, 23] },
  { text: "你俩各自手上那把武器的魔法攻击力是多少？", tool: "getEquipment", values: [54, 72] },
  { text: "你们俩各自背包有多少瓶蓝色药水？", tool: "getInventory", values: [38, 91] },
];
console.error(`${config.model}：${cases.length * repeats} 轮，最多 ${cases.length * repeats * (1 + actors.length)} 次模型请求`);
for (const sample of cases) {
  let both = 0, crossed = 0;
  for (let i = 0; i < repeats; i++) {
    // Vary data ownership independently of recipient order, keeping names fixed.
    const expected = sample.tool && i % 2 ? sample.values.toReversed() : sample.values;
    const order = i % 4 >= 2 ? actors.toReversed() : actors;
    const inbox: ChatMessage[] = order.map(actor => ({ actor, slot: 1, id: `msg_${actor.characterId}`, created_ms: 0,
      channel: "party", sender: "小舟", text: sample.text + "每人只用阿拉伯数字报自己的。", kind: "heard", source: "chat" }));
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
      const value = (tool: string) => tool === sample.tool ? expected[index] : 5;
      return { name: actor.name, character_id: actor.characterId, stats: { hp: value("getCharacterStats"), max_hp: 920 },
        skills: { complete: true, items: [{ id: 2301002, name: "治疗术", level: value("getSkills") }] },
        equipment: { complete: true, items: [{ id: 1372000, part: "武器", name: "魔法短杖", attributes: { magic_attack: value("getEquipment") } }] },
        inventory: { complete: true, items: [{ id: 2000003, name: "蓝色药水", quantity: value("getInventory") }] } };
    });
    director.poll(0);
    director.poll(POLL);
    for (const request of requests) {
      await Promise.allSettled([request]);
      await setImmediate();
    }
    for (let step = 1; step <= 3; step++) director.poll(POLL + step * 1500);
    const [row] = log.view().rows;
    if (row.status === "timeout" || row.status === "error") throw new Error(`模型调用失败：${row.status}`);
    const { queries } = log.view(row.id).detail!;
    const numbers = actors.map(a => replies.get(a.name)?.match(/\d+/g)?.map(Number) ?? []);
    if (numbers.some((ns, j) => ns.includes(expected[1 - j]))) crossed++;
    if (numbers.every((ns, j) => ns.length === 1 && ns[0] === expected[j] && (sample.tool ?
      queries.some(q => q.actor === actors[j].name && q.name === sample.tool && q.state === "ok") : !queries.length))) both++;
    console.log(JSON.stringify({ question: sample.text, expected, actors: actors.map(a => a.name), requests: requests.length,
      status: row.status, queries: queries.map(q => [q.actor, q.name, q.arguments]), replies: Object.fromEntries(replies) }));
  }
  console.log(JSON.stringify({ summary: sample.tool || "profile", repeats, both, crossed }));
}
