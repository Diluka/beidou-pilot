// Manual and billable. Only synthetic data: never invoke a workbench or send a game message.
import { chatConfig } from "../lib/coop/chat-config.ts";
import { chatModel } from "../lib/coop/chat-director.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";
import { bag, cases, conversations, potions, scoreFacts } from "./chat-facts-cases.ts";
import { chatJudge, judgeConfig, summarizeJudgments, type Judgment } from "./chat-judge.ts";
import { replyToLast } from "./chat-round.ts";

if (process.env.CI) throw new Error("真实模型评测只能在本地手动运行");
const args = process.argv.slice(2);
const judging = args.includes("--judge"), natural = args.includes("--natural");
const [count, ...names] = args.filter(a => a !== "--judge" && a !== "--natural");
const repeats = Number(count ?? 1);
if (!Number.isInteger(repeats) || repeats < 1 || repeats > 30) throw new Error("每场景重复次数应为 1～30");
const suite = natural ? conversations : cases;
const examples = names.length ? suite.filter(s => names.includes(s.name)) : suite;
if (names.length && examples.length !== names.length) throw new Error(`请使用不重复的场景名：${suite.map(s => s.name).join("、")}`);
const config = chatConfig("dev", process.env);
if (!config) throw new Error("需要配置开发服聊天模型");
const generate = chatModel(config);
const referee = judging ? judgeConfig(config, process.env) : undefined;
const judge = referee && chatJudge(referee);
const roster: ChatActor[] = ["小麦", "小雨"].map((name, i) => ({ name, bot: `dev/test${i}`, characterId: i + 1,
  sessionId: name, level: 41 + i, job: 230, enabled: true, party: { id: 7, generation: 1, members: [1, 2, 3] } }));
const towns = [{ mapId: 100000000, mapName: "射手村", channel: 2 }, { mapId: 102000000, mapName: "勇士部落", channel: 5 }];
const rounds = examples.length * repeats;
console.error(`${config.model} / ${config.reasoning ?? "default"}：${rounds} 轮，最多 ${rounds * 2} 次导演请求`);
if (referee) console.error(`裁判 ${referee.model} / ${referee.reasoning ?? "default"}，另加最多 ${rounds} 次请求`);
for (const sample of examples) {
  const judgments: Judgment[] = [];
  let matched = 0, crossed = 0;
  for (let i = 0; i < repeats; i++) {
    // Vary data ownership independently of recipient order, keeping names fixed.
    const probe = "values" in sample ? sample : undefined;
    const swap = (!probe || probe.tool || probe.recall === "unknown") && i % 2 === 1;
    const expected = swap ? probe?.values.toReversed() : probe?.values;
    const outing = "outing" in sample && sample.outing;
    const places = swap ? towns.toReversed() : towns;
    const actors = outing ? roster.map((actor, j) => ({ ...actor, job: j ? 230 : 110,
      ...places[outing === "apart" ? j : 0] })) : roster;
    const attack = swap ? 49 : 47;
    const order = i % 4 >= 2 ? actors.toReversed() : actors;
    const blue = potions[0].stacks[swap ? 1 : 0].reduce((a, b) => a + b);
    const before = "before" in sample ? sample.before : sample.history ? [[actors[0].name, sample.history]] : [];
    const messages: ChatMessage[] = before.map(([sender, text], j) => {
      const actor = actors.find(a => a.name === sender);
      return { actor: actor ?? actors[0], slot: j + 1, id: `prior_${j}`, created_ms: j * 3000, channel: "party", sender,
        text: text.replace("{blue}", String(blue)).replace("{attack}", String(attack)),
        kind: actor ? "sent" : "heard", source: actor ? "director" : "chat",
        reply_to: actor && `old_${j}` };
    });
    const question = sample.text + (probe && !probe.recall ? "每人只用阿拉伯数字报自己的。" : "");
    for (const actor of order) messages.push({ actor, slot: before.length + 1, id: `msg_${actor.characterId}`,
      created_ms: before.length * 3000 + 1000, channel: "party", sender: "小舟", text: question, kind: "heard", source: "chat" });
    const { detail, replies, requests } = await replyToLast({ actors, messages }, generate, async bot => {
      const index = actors.findIndex(a => a.bot === bot), actor = actors[index];
      const value = (tool: string) => tool === probe?.tool ? expected?.[index][0] : 5;
      const sword = outing && index === 0;
      const weapon = { slot: -11, part: "武器", ...(sword ? { id: 1302008, name: "战剑" } : { id: 1372000, name: "魔法短杖" }) };
      const attributes = sword ? { weapon_attack: attack, remaining_upgrade_slots: 7, upgrade_count: 0 } :
        { magic_attack: outing ? 54 : value("getEquipment") };
      return { name: actor.name, character_id: actor.characterId, stats: { hp: value("getCharacterStats"), max_hp: 920 },
        skills: { complete: true, items: sword ? [] : [{ id: 2301002, name: "治疗术", level: value("getSkills") }] },
        appearance: { complete: true, items: [weapon] },
        equipment: { complete: true, items: [{ ...weapon, attributes }] },
        inventory: bag(swap ? 1 - index : index) };
    });
    const { queries, scene, status, elapsedMs, inputTokens, outputTokens } = detail;
    const judgment = judge && await judge(detail, replies);
    if (judgment) judgments.push(judgment);
    const lines = Object.fromEntries(replies.map(r => [r.actor, r.text]));
    const score = probe && expected && scoreFacts(probe, expected, actors.map(a => lines[a.name]), actors.map(a =>
      queries.some(q => q.actor === a.name && (!probe.tool || q.name === probe.tool) && q.state === "ok")));
    const hit = score && score.matched && (status === "submitted" || status === "silent");
    if (hit) matched++;
    if (score?.crossed) crossed++;
    console.log(JSON.stringify({ sample: sample.name, iteration: i, judgment, hit, crossed: score?.crossed, question: sample.text,
      history: natural ? scene.history.slice(0, -1) : probe?.history, expected, actors: actors.map(a => a.name), cast: detail.actors, requests,
      elapsedMs, inputTokens, outputTokens, status, queries: queries.map(q => [q.actor, q.name, q.arguments]), replies: lines }));
  }
  console.log(JSON.stringify({ summary: sample.name, repeats, ...(natural ? {} : { matched, crossed }),
    judge: summarizeJudgments(judgments) }));
}
