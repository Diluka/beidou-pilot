import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import type { ModelCall, ReadFacts } from "../lib/coop/chat-facts.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";

const alice: ChatActor = { bot: "dev/mage", name: "小麦", characterId: 1, sessionId: "a", job: 230, level: 42,
  enabled: true, mapName: "射手村", channel: 3, party: { id: 9, generation: 2, members: [1, 2, 3] } };
const bob = { ...alice, bot: "dev/hunter", name: "小弓", characterId: 2, sessionId: "b", job: 310 };
const actors = [alice, bob];
const question = "你们各有多少蓝色药水？";
function message(actor: ChatActor, time = 0): ChatMessage {
  return { actor, slot: 1, id: `m_${actor.characterId}_${time}`, channel: "party", sender: "小舟", created_ms: time,
    kind: "heard", source: "chat", text: question };
}
function query(actor: ChatActor, toolName = "getInventory", extra = {}): ModelCall {
  return { toolCallId: `${toolName}_${actor.name}`, toolName, input: { actor: actor.name, ...extra } };
}
function facts(actor: ChatActor) {
  return { name: actor.name, character_id: actor.characterId, stats: { hp: 89, mesos: 9000 },
    equipment: { complete: true, items: [{ id: 1302008, part: "武器", name: "战剑", attributes: { weapon_attack: 47 } }] },
    skills: { complete: false, items: [{ id: 2301002, name: "治疗术", level: 7 }] },
    inventory: { complete: true, items: [{ id: 2000000, name: "红色药水", quantity: 101 },
      { id: 2000003, name: "蓝色药水", quantity: actor === alice ? 12 : 67 }] } };
}
type Generate = ReturnType<typeof chatModel>;
function fixture(generate: Generate, read: ReadFacts, current = () => true) {
  const sent: string[] = [], inbox = actors.map(a => message(a));
  const log = new ChatLog();
  const director = new ChatDirector({ poll: () => ({ actors, messages: inbox.splice(0) }), pending: () => true, current,
    reply: (m, text) => { sent.push(`${m.actor.name}:${text}`); return true; } }, generate, log, read);
  director.poll(0);
  director.poll(500);
  const detail = log.view(log.view().rows[0].id).detail!;
  return { director, sent, inbox, log, detail };
}

test("两人查四个领域：真实 SDK 请求按本人分开，工具与发言都只能指向本人", { timeout: 10000 }, async t => {
  const calls = [query(bob, "getInventory", { query: "蓝色" }), query(alice, "getSkills"),
    query(alice, "getEquipment", { query: "武器" }), query(alice, "getInventory", { query: "2000003" }), query(alice, "getCharacterStats")];
  const requests: { messages: { role: string; content: string; tool_call_id?: string }[];
    tools: { function: { name: string; parameters: { properties: { actor: { enum: string[] } } } } }[] }[] = [];
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const part of req.setEncoding("utf8")) body += part;
    requests.push(JSON.parse(body));
    const owner = JSON.parse(requests.at(-1)!.messages[1].content).actors[0].name;
    const actions = requests.length === 1 ? calls : [owner === alice.name ?
      query(alice, "sendMessage", { text: "我有12瓶。" }) : query(bob, "sendMessage", { text: "我有67瓶。" })];
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ usage: { prompt_tokens: 120, completion_tokens: 20, total_tokens: 140 }, choices: [{ index: 0,
      finish_reason: "tool_calls", message: { role: "assistant", content: null, tool_calls: actions.map(c => ({
        id: c.toolCallId, type: "function", function: { name: c.toolName, arguments: JSON.stringify(c.input) },
      })) } }] }));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => { server.close(); });
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const generate = chatModel({ baseURL: `http://127.0.0.1:${address.port}/v1`, apiKey: "local", model: "demo", reasoning: undefined });
  const reads: string[][] = [];
  const done = Promise.withResolvers<void>();
  let completed = 0;
  const f = fixture(async (scene, signal, previous) => {
    const generation = await generate(scene, signal, previous);
    if (previous && ++completed === 2) done.resolve();
    return generation;
  }, async (bot, sections) => {
    reads.push([bot, ...sections]);
    if (bot === bob.bot) await setImmediate();
    return facts(bot === alice.bot ? alice : bob);
  });
  await done.promise;
  await setImmediate();
  assert.deepEqual(f.sent, []);
  assert.equal(requests.length, 3);
  assert.deepEqual(reads, [[bob.bot, "inventory"], [alice.bot, "skills", "equipment", "inventory", "stats"]]);
  const initial = JSON.parse(requests[0].messages[1].content);
  assert.equal(initial.actors[0].jobName, "牧师");
  assert.doesNotMatch(JSON.stringify(initial), /射手村|mesos|inventory|dev\/mage|sessionId/);
  const results = [bob, alice].flatMap(actor => {
    const request = requests.slice(1).find(r => r.tools[0].function.parameters.properties.actor.enum[0] === actor.name)!;
    assert.deepEqual(request.tools.map(t => t.function.name), ["sendMessage"]);
    assert.deepEqual(request.tools[0].function.parameters.properties.actor.enum, [actor.name]);
    const scene = JSON.parse(request.messages[1].content);
    assert.equal(scene.actors.length, 1);
    assert.equal(scene.actors[0].name, actor.name);
    assert.equal(scene.actors[0].mapName, "射手村");
    const payload = JSON.stringify(request.messages);
    if (actor === bob) assert.doesNotMatch(payload, /治疗术|战剑|9000|小麦/);
    else assert.doesNotMatch(payload, /小弓|quantity\\":67/);
    return request.messages.filter(m => m.role === "tool");
  });
  assert.deepEqual(results.map(m => m.tool_call_id), calls.map(c => c.toolCallId));
  const values = results.map(m => JSON.parse(m.content));
  assert.deepEqual(values.map(r => r.actor), [bob.name, alice.name, alice.name, alice.name, alice.name]);
  assert.deepEqual(values[0].inventory.items.map((i: { quantity: number }) => i.quantity), [67]);
  assert.equal(values[1].skills.complete, false);
  assert.equal(values[1].skills.items[0].level, 7);
  assert.equal(values[2].equipment.items[0].attributes.weapon_attack, 47);
  assert.equal(values[3].inventory.items[0].quantity, 12);
  assert.equal(values[4].stats.mesos, 9000);
  assert.equal(f.detail.queryCount, 5);
  assert.equal(f.detail.callCount, 2);
  assert.deepEqual(f.detail.ownerSteps?.map(s => s.actor), [bob.name, alice.name]);
  assert.equal(f.detail.inputTokens, 360);
  assert.equal(f.detail.outputTokens, 60);
  assert.doesNotMatch(JSON.stringify(f.log.view(undefined, f.detail.sessionId)), /战剑|治疗术|红色药水/);
  f.director.poll(1000); f.director.poll(2500);
  assert.deepEqual(f.sent, ["小弓:我有67瓶。", "小麦:我有12瓶。"]);
});

test("甲的查询分支即使要求换成同轮候选乙发言，也不能把甲的数字说出去", async () => {
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ?
    [query(bob, "sendMessage", { text: "小麦有12瓶。" })] : [query(alice)] }), async () => facts(alice));
  await setImmediate(); f.director.poll(1000);
  assert.equal(f.detail.status, "invalid");
  assert.deepEqual(f.sent, []);
});

test("静默、草稿和私聊均不产生队友知识；队聊实际发出多少就共享多少", async () => {
  for (const mode of ["silent", "draft", "whisper", "partial", "public"]) {
    const scenes: Parameters<Generate>[0][] = [];
    const text = mode === "partial" ? "我还有一点。" : "我有12瓶。";
    const f = fixture(async (scene, _signal, previous) => {
      if (previous) return { text: "私有草稿9000", toolCalls: mode === "silent" ? [] : [query(alice, "sendMessage", { text })] };
      scenes.push(scene);
      return { text: "", toolCalls: scenes.length === 1 ? [query(alice)] : [] };
    }, async () => facts(alice));
    await setImmediate(); f.director.poll(1000);
    if (mode !== "silent" && mode !== "draft") f.inbox.push({ ...message(alice, 1200), sender: alice.name,
      channel: mode === "whisper" ? "whisper" : "party", target: mode === "whisper" ? "小舟" : undefined,
      text, kind: "sent", source: "director", reply_to: "m_1_0" });
    f.inbox.push({ ...message(bob, 1500), text: "小弓，她刚才说了多少？" });
    f.director.poll(1500); f.director.poll(2000);
    const followUp = scenes[1];
    assert.deepEqual(followUp.history.filter(h => h.sender === alice.name).map(h => h.text),
      mode === "partial" || mode === "public" ? [text] : []);
    assert.doesNotMatch(JSON.stringify(followUp), /9000|101|私有草稿|inventory|quantity/);
    if (mode !== "public") assert.doesNotMatch(JSON.stringify(followUp), /12瓶/);
  }
});

test("本轮未收件、越权、混合、重复调用编号或参数错误：整批不读也不发", async () => {
  const good = query(alice);
  for (const bad of [query({ ...bob, name: "陌生人" }), query(bob, "sendMessage", { text: "别发" }),
    query(bob, "getSkills", { bot: "live/else" }), query(bob, "getCharacterStats", { query: "foo" }),
    query(bob, "getSkills", { query: "x".repeat(65) }), { ...good, invalid: true }, { ...good, providerExecuted: true },
    { ...query(bob), toolCallId: good.toolCallId }, query(bob, "follow")]) {
    let reads = 0;
    const f = fixture(async () => ({ text: "", toolCalls: [good, bad] }), async () => { reads++; });
    await setImmediate(); f.director.poll(1000);
    assert.equal(reads, 0);
    assert.equal(f.detail.status, "invalid");
    assert.deepEqual(f.sent, []);
  }
});

test("角色不符和读取异常不泄漏结果；第二步不得继续查询", async () => {
  let steps = 0;
  const f = fixture(async () => { steps++; return { text: "", toolCalls: actors.map(a => query(a)) }; }, async bot => {
    if (bot === alice.bot) throw new Error("secret-path");
    return facts(alice);
  });
  await setImmediate();
  assert.equal(steps, 3);
  assert.equal(f.detail.status, "invalid");
  assert.deepEqual(f.detail.queries.map(q => q.state), ["unavailable", "unavailable"]);
  assert.doesNotMatch(JSON.stringify(f.detail), /secret-path|红色药水/);
  assert.deepEqual(f.sent, []);
});

test("简称未匹配时保留可核对的药名，缺名与超长列表不能冒充完整读数", async () => {
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] : [
    query(alice, "getInventory", { query: "蓝药" }), query(bob, "getSkills"),
  ] }), async bot => {
    if (bot === alice.bot) return { ...facts(alice), inventory: { complete: true, items: [
      ...facts(alice).inventory.items, { id: 7, name: null, quantity: 23 },
    ] } };
    return { ...facts(bob), skills: { complete: true, items: Array.from({ length: 200 }, (_, id) => ({ id, name: `技能${id}`, level: 100 })) } };
  });
  await setImmediate();
  const [bag, skills] = f.detail.queries.map(q => JSON.parse(q.result!));
  assert.equal(bag.inventory.complete, false);
  assert.match(bag.inventory.fallback, /未直接匹配/);
  assert.equal(bag.inventory.items[1].name, "蓝色药水");
  assert.equal(skills.skills.complete, false);
  assert.ok(skills.skills.omitted > 0);
  assert.equal(skills.skills.items.length + skills.skills.omitted, 200);
  assert.equal(f.detail.status, "silent");
  assert.equal(f.detail.callCount, 0);
});

test("工具读取中插话或绑定失效，不继续请求模型也不投递迟到的回复", async () => {
  for (const reason of ["interrupted", "expired"]) {
    let steps = 0, valid = true;
    const read = Promise.withResolvers<unknown>();
    const f = fixture(async () => { steps++; return { text: "", toolCalls: [query(alice)] }; }, () => read.promise, () => valid);
    await setImmediate();
    assert.equal(f.detail.queries[0].state, "pending");
    if (reason === "interrupted") {
      f.inbox.push(message(bob, 990));
      f.director.poll(1000);
    } else valid = false;
    read.resolve(facts(alice));
    await setImmediate();
    assert.equal(f.detail.status, "cancelled");
    assert.equal(steps, 1);
    assert.deepEqual(f.sent, []);
  }
});
