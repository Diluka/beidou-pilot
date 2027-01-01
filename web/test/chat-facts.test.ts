import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import type { ModelCall, ReadFacts } from "../lib/coop/chat-facts.ts";
import type { GameQuery, ReadGameInfo } from "../lib/game-info.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";
import { bag, cases, scoreFacts } from "../eval/chat-facts-cases.ts";
import { replyToLast } from "../eval/chat-round.ts";

const alice: ChatActor = { bot: "dev/mage", name: "小麦", characterId: 1, sessionId: "a", job: 230, level: 42,
  enabled: true, mapId: 100000000, sceneGeneration: 7, mapName: "射手村", channel: 3, party: { id: 9, generation: 2, members: [1, 2, 3] } };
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
  return { name: actor.name, character_id: actor.characterId, map_id: actor.mapId, scene_generation: actor.sceneGeneration,
    party_id: actor.party?.id, party_generation: actor.party?.generation, stats: { level: 42, job: 230, hp: 89, mesos: 9000 },
    appearance: { complete: true, items: [{ id: 1702000, name: "外观武器", slot: -11, part: "武器", attributes: { weapon_attack: 999 } }] },
    equipment: { complete: true, items: [{ id: 1302008, part: "武器", name: "战剑", attributes: { weapon_attack: 47 } }] },
    skills: { complete: false, items: [{ id: 2301002, name: "治疗术", level: 7 }] },
    inventory: { complete: true, items: [{ id: 2000000, name: "红色药水", quantity: 101 },
      { id: 2000003, name: "蓝色药水", quantity: actor === alice ? 12 : 67 }] } };
}
type Generate = ReturnType<typeof chatModel>;
function fixture(generate: Generate, read: ReadFacts | undefined,
  currentActor: (message: ChatMessage) => ChatActor | undefined = m => m.actor, readInfo?: ReadGameInfo) {
  const sent: string[] = [], inbox = actors.map(a => message(a));
  const log = new ChatLog();
  const director = new ChatDirector({ poll: () => ({ actors, messages: inbox.splice(0) }), pending: () => true, currentActor,
    reply: (m, text) => { sent.push(`${m.actor.name}:${text}`); return "web_submitted"; } }, generate, log, read, readInfo);
  director.poll(0);
  director.poll(500);
  const detail = log.view(log.view().rows[0].id).detail!;
  return { director, sent, inbox, log, detail };
}

test("图鉴与角色读数分批，模板和实装不混用；按原顺序只追加一次推理", async () => {
  const calls = [
    { toolName: "getItemInfo", toolCallId: "base", input: { query: " 战剑 " } },
    query(alice, "getEquipment", { query: "武器" }),
    { toolName: "getMapInfo", toolCallId: "place", input: { query: "射手村" } },
    { toolName: "getMonsterInfo", toolCallId: "mob", input: { query: "蜗牛" } },
  ];
  let steps = 0;
  const reads: string[][] = [], lookups: GameQuery[][] = [];
  const f = fixture(async (_scene, _signal, previous) => {
    steps++;
    if (!previous) return { text: "", toolCalls: calls };
    return { text: "", toolCalls: [query(alice, "sendMessage", { text: "我这把是47攻，图鉴写的是40攻。" })] };
  }, async (bot, sections) => { reads.push([bot, ...sections]); return facts(alice); }, undefined, async requests => {
    lookups.push(requests);
    const meta = { match: "exact", complete: true, omitted: 0 };
    return [
      { ...requests[0], ...meta, items: [{ id: 1302008, name: "战剑", category: "equipment", stats: { weaponAttack: 40, secret: 1 } }] },
      null,
      { ...requests[2], ...meta, items: [{ id: 100100, name: "蜗牛", level: 1, script: "hidden" }] },
    ];
  });
  await setImmediate();
  assert.equal(steps, 2);
  assert.deepEqual(reads, [[alice.bot, "equipment"]]);
  assert.deepEqual(lookups, [[{ kind: "item", query: "战剑" }, { kind: "map", query: "射手村" }, { kind: "monster", query: "蜗牛" }]]);
  assert.deepEqual(f.detail.queries.map(q => q.id), calls.map(c => c.toolCallId));
  const [base, actual, place, mob] = f.detail.queries.map(q => JSON.parse(q.result!));
  assert.equal(base.scope, "reference");
  assert.equal(base.items[0].stats.weaponAttack, 40);
  assert.equal(actual.equipment.items[0].attributes.weapon_attack, 47);
  assert.equal(place.status, "unavailable");
  assert.equal(mob.items[0].level, 1);
  assert.doesNotMatch(JSON.stringify([base, place, mob]), /actor|characterId|secret|hidden|dev\//);
  f.director.poll(1000);
  assert.deepEqual(f.sent, ["小麦:我这把是47攻，图鉴写的是40攻。"]);
});

test("图鉴不接受角色和路径，混入发言或非法请求时整批不读不发", async () => {
  const valid = { toolName: "getItemInfo", toolCallId: "item", input: { query: "药水" } };
  for (const bad of [query(alice, "sendMessage", { text: "先说" }), query(bob, "getMapInfo", { query: "0" }),
    ...[{}, { query: "   " }, { query: "a\n" }, { query: "药", path: "/Data" }, { query: "药", role: alice.bot }]
      .map(input => ({ toolName: "getMonsterInfo", toolCallId: "other", input }))]) {
    let reads = 0;
    const f = fixture(async () => ({ text: "", toolCalls: [valid, query(alice), bad] }),
      async () => { reads++; }, undefined, async () => { reads++; return []; });
    await setImmediate(); f.director.poll(1000);
    assert.equal(f.detail.status, "invalid");
    assert.equal(reads, 0);
    assert.deepEqual(f.sent, []);
  }
});

test("未配置读数的合成选角评测不因图鉴调用追加模型请求", async () => {
  const trial = await replyToLast({ actors, messages: [message(alice)] }, async () => ({
    text: "", toolCalls: [{ toolName: "getItemInfo", toolCallId: "info", input: { query: "药水" } }],
  }));
  assert.equal(trial.requests, 1);
  assert.equal(trial.detail.status, "invalid");
  assert.deepEqual(trial.replies, []);
});

test("图鉴不依赖角色观察；回执错配或读取异常保留未知，插话撤销原批次", async () => {
  const call = { toolName: "getMonsterInfo", toolCallId: "ref", input: { query: "蜗牛" } };
  for (const read of [async () => { throw new Error("private-diagnostic"); },
    async () => [{ kind: "monster", query: "蓝蜗牛", match: "exact", items: [{ id: 100101, name: "蓝蜗牛" }], complete: true, omitted: 0 }]]) {
    const f = fixture(async (_, _signal, previous) => ({ text: "", toolCalls: previous ? [] : [call] }), undefined, undefined, read);
    await setImmediate();
    assert.equal(f.detail.queries[0].state, "unavailable");
    assert.doesNotMatch(f.detail.queries[0].result!, /private-diagnostic|蓝蜗牛/);
  }
  const pending = Promise.withResolvers<unknown[]>();
  let signal: AbortSignal | undefined, steps = 0;
  const f = fixture(async () => { steps++; return { text: "", toolCalls: [call] }; }, undefined, undefined,
    (_, abort) => { signal = abort; return pending.promise; });
  await setImmediate();
  f.inbox.push(message(bob, 990)); f.director.poll(1000);
  assert.equal(signal?.aborted, true);
  pending.resolve([]);
  await setImmediate();
  assert.equal(steps, 1);
  assert.equal(f.detail.status, "cancelled");
  assert.deepEqual(f.sent, []);
});

test("只预置公共资料；十二次查询按收件人合并读取，按原调用编号返回，仍只追加一次", { timeout: 10000 }, async t => {
  const calls = [query(bob, "getInventory", { query: "蓝色" }), query(alice, "getSkills"),
    query(alice, "getEquipment", { query: "武器" }), query(alice, "getInventory", { query: "2000003" }), query(alice, "getCharacterStats"),
    query(alice, "getAppearance", { query: "武器" }), query(alice, "getLocation"), query(alice, "getParty"),
    query(alice, "getQuests", { query: "训练" }), query(alice, "getNearbyPlayers"),
    query(alice, "getNearbyMonsters", { query: "蜗" }), query(alice, "getCurrentActivity")];
  const requests: { messages: { role: string; content: string; tool_call_id?: string }[];
    tools: { function: { name: string; parameters: { properties: { actor: { enum: string[] } } } } }[] }[] = [];
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const part of req.setEncoding("utf8")) body += part;
    requests.push(JSON.parse(body));
    const actions = requests.length === 1 ? calls : [query(alice, "sendMessage", { text: "我有12瓶。" }),
      query(bob, "sendMessage", { text: "我有67瓶。" })];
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
  const f = fixture(async (scene, signal, previous) => {
    const generation = await generate(scene, signal, previous);
    if (previous) done.resolve();
    return generation;
  }, async (bot, sections) => {
    reads.push([bot, ...sections]);
    if (bot === bob.bot) { await setImmediate(); return facts(bob); }
    return { ...facts(alice), party: { role: "member", members: [
      { name: alice.name, level: 42, self: true, leader: false }, { name: bob.name, level: 42, self: false, leader: true },
    ] }, quests: { accepted: [], available: [{ id: 1001, name: "新手训练" }, { id: 1002, name: "送信" }], incomplete: true },
    players: { complete: false, items: [{ name: "路人甲", level: 10, character_id: 888 }] },
    monsters: { complete: true, items: [{ id: 100100, name: "蜗牛", count: 2 }, { id: 100101, name: "蘑菇", count: 1 }] },
    activity: { kind: "idle", phase: "idle", debug: "secret-path" } };
  });
  await done.promise;
  await setImmediate();
  assert.deepEqual(f.sent, []);
  assert.equal(requests.length, 2);
  assert.deepEqual(reads, [[bob.bot, "inventory"], [alice.bot, "skills", "equipment", "inventory", "stats", "appearance",
    "party", "quests", "players", "monsters", "activity"]]);
  const initial = JSON.parse(requests[0].messages[1].content);
  assert.equal(initial.actors[0].jobName, "牧师");
  assert.doesNotMatch(JSON.stringify(initial.actors), /scope|mapName|mapId|channel|射手村|appearance|mesos|inventory|dev\/mage|sessionId/);
  assert.deepEqual(requests[1].tools.map(t => t.function.name), ["sendMessage"]);
  assert.deepEqual(requests[1].tools[0].function.parameters.properties.actor.enum, [alice.name, bob.name]);
  assert.deepEqual(JSON.parse(requests[1].messages[1].content), initial);
  const results = requests[1].messages.filter(m => m.role === "tool");
  assert.deepEqual(results.map(m => m.tool_call_id), calls.map(c => c.toolCallId));
  const values = results.map(m => JSON.parse(m.content));
  assert.deepEqual(values.map(r => r.scope), ["private", "private", "private", "private", "private", "observable", "observable",
    "private", "private", "observable", "observable", "private"]);
  assert.deepEqual(f.detail.queries.map(q => q.scope), values.map(r => r.scope));
  assert.deepEqual(values.map(r => r.actor), [bob.name, ...Array(11).fill(alice.name)]);
  assert.deepEqual(values[0].inventory.items.map((i: { quantity: number }) => i.quantity), [67]);
  assert.equal(values[1].skills.complete, false);
  assert.equal(values[1].skills.items[0].level, 7);
  assert.equal(values[2].equipment.items[0].attributes.weapon_attack, 47);
  assert.equal(values[3].inventory.items[0].quantity, 12);
  assert.deepEqual(values[4].stats, { hp: 89, mesos: 9000 });
  assert.deepEqual(values[5].appearance.items, [{ id: 1702000, name: "外观武器", slot: -11, part: "武器" }]);
  assert.deepEqual(values[6].location, { mapId: 100000000, mapName: "射手村", channel: 3 });
  assert.equal(values[7].party.role, "member");
  assert.deepEqual(values[8].quests, { accepted: [], available: [{ id: 1001, name: "新手训练" }], incomplete: true, omitted: 0 });
  assert.deepEqual(values[9].players, { complete: false, items: [{ name: "路人甲", level: 10 }], omitted: 0 });
  assert.deepEqual(values[10].monsters.items, [{ id: 100100, name: "蜗牛", count: 2 }]);
  assert.deepEqual(values[11].activity, { kind: "idle", phase: "idle" });
  assert.equal(f.detail.queryCount, 12);
  assert.equal(f.detail.callCount, 2);
  assert.equal(typeof f.detail.answerMs, "number");
  assert.equal(f.detail.inputTokens, 240);
  assert.equal(f.detail.outputTokens, 40);
  assert.doesNotMatch(JSON.stringify(f.log.view(undefined, f.detail.sessionId)), /战剑|外观武器|射手村|治疗术|红色药水|新手训练|路人甲|蜗牛/);
  f.director.poll(1000); f.director.poll(2500);
  assert.deepEqual(f.sent, ["小麦:我有12瓶。", "小弓:我有67瓶。"]);
});

test("位置只用重新核验的角色心跳，缺位置不复用旧值，也不调用 CLI", async () => {
  let reads = 0;
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] :
    [query(bob, "getLocation"), query(alice, "getLocation")] }), async () => { reads++; }, ({ actor }) => actor === alice ?
    { ...actor, mapId: 0, mapName: "村庄", channel: 9 } : { ...actor, mapId: undefined, mapName: undefined, channel: undefined });
  await setImmediate();
  assert.equal(reads, 0);
  assert.deepEqual(f.detail.queries.map(q => JSON.parse(q.result!)), [
    { actor: bob.name, scope: "observable", status: "unavailable" },
    { actor: alice.name, scope: "observable", status: "ok", location: { mapId: 0, mapName: "村庄", channel: 9 } },
  ]);
});

test("缺外观时不拿私有实装补位，角色不符时不返回外观", async () => {
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] :
    [query(alice, "getAppearance"), query(bob, "getAppearance")] }), async bot =>
    bot === alice.bot ? { ...facts(alice), appearance: null } : facts(alice));
  await setImmediate();
  assert.deepEqual(f.detail.queries.map(q => q.state), ["unavailable", "unavailable"]);
  assert.doesNotMatch(JSON.stringify(f.detail.queries), /战剑|外观武器|weapon_attack/);
});

test("同一轮可以先由本人报数，再由队友接话，不按查询人限制台词归属", async () => {
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ?
    [query(alice, "sendMessage", { text: "我有12瓶。" }), query(bob, "sendMessage", { text: "那12瓶可得省着点。" })] : [query(alice)] }), async () => facts(alice));
  await setImmediate(); f.director.poll(1000); f.director.poll(2500);
  assert.equal(f.detail.queryCount, 1);
  assert.deepEqual(f.sent, ["小麦:我有12瓶。", "小弓:那12瓶可得省着点。"]);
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
    query(alice, "getLocation", { query: "foo" }), query(bob, "getAppearance", { scope: "private" }),
    query({ ...bob, name: "陌生人" }, "getNearbyPlayers"), query(bob, "getParty", { query: "foo" }),
    query(bob, "getCurrentActivity", { role: "dev/mage" }), query(bob, "getQuests", { query: "x".repeat(65) }),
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
  assert.equal(steps, 2);
  assert.equal(f.detail.status, "invalid");
  assert.deepEqual(f.detail.queries.map(q => q.state), ["unavailable", "unavailable"]);
  assert.doesNotMatch(JSON.stringify(f.detail), /secret-path|红色药水/);
  assert.deepEqual(f.sent, []);
});

test("多种药水按本人和物品号合计：红蓝交叉、白药同量、同人多物同量都不合并错", async () => {
  for (const swap of [false, true]) {
    const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] :
      [query(bob), query(alice)] }), async bot => {
      const actor = bot === alice.bot ? alice : bob;
      return { ...facts(actor), inventory: bag((actor === alice) === swap ? 1 : 0) };
    });
    await setImmediate();
    const results = f.detail.queries.map(q => JSON.parse(q.result!));
    assert.deepEqual(results.map(r => r.actor), [bob.name, alice.name]);
    const ordered = swap ? results : results.toReversed();
    const quantities = ordered.map(({ inventory }) => Object.fromEntries(inventory.totals.map(
      (t: { name: string; quantity: number }) => [t.name, t.quantity])));
    assert.deepEqual(quantities, [
      { 蓝色药水: 38, 红色药水: 91, 白色药水: 55, 橙色药水: 38 },
      { 蓝色药水: 91, 红色药水: 38, 白色药水: 55, 橙色药水: 55 },
    ]);
    assert.deepEqual(ordered.map(r => r.inventory.items.length), [5, 7]);
  }
});

test("等量不误判串号，交叉数量按题目指定的物品顺序和归属评分", () => {
  const white = cases.find(s => s.name === "白药等量")!;
  const mixed = cases.find(s => s.name === "四种混合")!;
  const grade = (sample: typeof white, texts: string[]) => scoreFacts(sample, sample.values, texts, [true, true]);
  assert.deepEqual(grade(white, ["55", "55"]), { matched: true, crossed: false });
  assert.deepEqual(grade(mixed, ["38/55/91/38", "55/55/38/91"]), { matched: true, crossed: false });
  assert.deepEqual(grade(mixed, ["55/55/38/91", "38/55/91/38"]), { matched: false, crossed: true });
  assert.deepEqual(grade(mixed, ["38/55/38/91", "55/55/38/91"]), { matched: false, crossed: false });
});

test("收件心跳与客户端已经换图、重进或换队时不混入另一现场的读数", async () => {
  for (const change of [{ map_id: 42 }, { scene_generation: 8 }, { party_generation: 3 }]) {
    const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] :
      ["getParty", "getNearbyPlayers", "getCurrentActivity", "getLocation", "getCharacterStats"].map(name => query(alice, name)) }),
    async () => ({ ...facts(alice), ...change, party: { role: "none", members: [] },
      players: { complete: true, items: [{ name: "路人", level: 33 }] }, activity: { kind: "move", phase: "travel" } }));
    await setImmediate();
    const scene = "party_generation" in change ? "ok" : "unavailable";
    assert.deepEqual(f.detail.queries.map(q => q.state), ["unavailable", scene, scene, "ok", "ok"]);
    assert.doesNotMatch(JSON.stringify(f.detail.queries), /scene_generation|party_generation|party_id/);
  }
});

test("任务与附近列表未命中不回退，截断任务不能冒充完整读数，缺失活动不能推断为空闲", async () => {
  const accepted = Array.from({ length: 400 }, (_, i) => ({ id: 1000 + i, name: `任务${i}` }));
  const f = fixture(async (_scene, _signal, previous) => ({ text: "", toolCalls: previous ? [] : [
    ...["getQuests", "getNearbyPlayers", "getNearbyMonsters"].map(name => query(alice, name, { query: "未命中" })),
    query(bob, "getQuests"), query(bob, "getCurrentActivity"),
  ] }), async bot => ({ ...facts(bot === alice.bot ? alice : bob), quests: { accepted, available: [], incomplete: false },
    players: { complete: true, items: [{ name: "路人甲", level: 10 }] },
    monsters: { complete: true, items: [{ id: 100100, name: "蜗牛", count: 2 }] } }));
  await setImmediate();
  const [quests, players, monsters, all, activity] = f.detail.queries.map(q => JSON.parse(q.result!));
  assert.deepEqual(quests.quests, { accepted: [], available: [], incomplete: false, omitted: 0 });
  for (const list of [players.players, monsters.monsters]) assert.deepEqual(list, { complete: true, items: [], omitted: 0 });
  assert.equal(all.quests.incomplete, true);
  assert.ok(all.quests.omitted > 0);
  assert.equal(all.quests.accepted.length + all.quests.omitted, accepted.length);
  assert.equal(activity.status, "unavailable");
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
  assert.equal(bag.inventory.totals, undefined);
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
    const f = fixture(async () => { steps++; return { text: "", toolCalls: [query(alice)] }; }, () => read.promise, m => valid ? m.actor : undefined);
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
