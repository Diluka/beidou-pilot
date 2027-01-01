import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { chatConfig } from "../lib/coop/chat-config.ts";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import { chatSessions } from "../lib/coop/chat-log-view.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";

const alice: ChatActor = { bot: "dev/A", name: "小白", level: 30, job: 230, characterId: 1, sessionId: "aaa", enabled: true,
  party: { id: 77, generation: 9, members: [1, 2, 3] } };
const bob: ChatActor = { ...alice, bot: "dev/B", name: "阿强", characterId: 2, sessionId: "bbb",
  party: { id: 77, generation: 2, members: [3, 2, 1] } };
function message(actor: ChatActor, created_ms: number, text: string, sender = "玩家", channel: ChatMessage["channel"] = "party"): ChatMessage {
  return { actor, slot: 1, id: `chat_${created_ms}`, created_ms, channel, sender, text, kind: "heard", source: "chat" };
}
function outgoing(actor: ChatActor, time: number, text: string, target?: string, reply_to?: string): ChatMessage {
  return { ...message(actor, time, text, actor.name, target ? "whisper" : "party"), kind: "sent", target,
    source: reply_to ? "director" : "command", reply_to };
}
const first = { actor: "小白", text: "在呀" }, second = { actor: "阿强", text: "我也在" };
type Generation = Awaited<ReturnType<ReturnType<typeof chatModel>>>;
const lines = (...messages: unknown[]): Generation => ({
  text: "", toolCalls: messages.map((input, i) => ({ toolCallId: `call_${i}`, toolName: "sendMessage", input })),
});

type Scene = Parameters<ReturnType<typeof chatModel>>[0];
function stage(generate: (signal: AbortSignal) => Promise<Generation>, pending = () => true, deliver = true) {
  const scenes: Scene[] = [], sent: [ChatMessage, string][] = [], inbox: ChatMessage[] = [];
  const log = new ChatLog();
  const director = new ChatDirector({
    poll: () => ({ actors: [alice, bob], messages: inbox.splice(0) }),
    pending,
    reply: (message, text) => { sent.push([message, text]); return deliver ? "web_submitted" : "web_occupied"; },
  }, (scene, signal) => { scenes.push(scene); return generate(signal); }, log);
  return { scenes, sent, log, poll(now: number, ...messages: ChatMessage[]) { inbox.push(...messages); director.poll(now); }, director };
}

test("同队不同接收时间只导演一次，按人分槽；演员回声不递归，真人重复发言仍可触发", async () => {
  const { poll, scenes, sent, log } = stage(async () => lines(first, second));
  const a = message(alice, 100, "在吗"), b = message(bob, 150, "在吗");
  poll(100, a);
  poll(600, b);
  await Promise.resolve();
  poll(1100);
  poll(1600, outgoing(alice, 1300, "在呀", undefined, a.id), message(bob, 1400, "在呀", "小白"));
  assert.deepEqual(sent, [[a, "在呀"]]);
  poll(2600);
  poll(3100, message(alice, 2800, "我也在", "阿强"), outgoing(bob, 2850, "我也在", undefined, b.id));
  poll(4000);
  assert.deepEqual(sent, [[a, "在呀"], [b, "我也在"]]);
  assert.equal(scenes.length, 1);
  assert.deepEqual(scenes[0].actors.map(a => a.name), ["小白", "阿强"]);
  assert.deepEqual(scenes[0].history, [{ sender: "玩家", role: "player", canSpeak: false, text: "在吗", source: "chat", focus: true }]);
  assert.equal(log.view().rows[0].sentCount, 2);
  const sessionId = log.view().rows[0].sessionId;
  assert.deepEqual(log.view(undefined, sessionId).session?.messages.map(m => [m.sender, m.text, m.outgoing]), [
    ["玩家", "在吗", false], ["小白", "在呀", true], ["阿强", "我也在", true],
  ]);
  poll(4100, message(alice, 4100, "在吗"), message(alice, 4170, "在吗"));
  poll(4600);
  assert.deepEqual(scenes[1].history.map(h => h.text), ["在吗", "在呀", "我也在", "在吗", "在吗"]);
  assert.deepEqual(scenes[1].history.map(h => h.source), ["chat", "director", "director", "chat", "chat"]);
  assert.deepEqual(scenes[1].history.map(h => h.role), ["player", "actor", "actor", "player", "player"]);
  assert.deepEqual(scenes[1].history.map(h => h.canSpeak), [false, true, false, false, false]);
  assert.doesNotMatch(JSON.stringify(scenes), /chat_100|chat_150|reply_to/);
  const sessions = chatSessions(log.view().rows);
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].sent, 2);
  assert.deepEqual(sessions[0].rounds.map(r => r.startedAt), [600, 4600]);
  const session = log.view(undefined, sessionId).session!;
  assert.deepEqual(session.messages.map(m => m.text), ["在吗", "在呀", "我也在", "在吗", "在吗"]);
  assert.deepEqual(session.messages.filter(m => m.roundId).map(m => m.roundId), sessions[0].rounds.map(r => r.id));
  assert.doesNotMatch(JSON.stringify(session), /listeners|characterId|instructions|arguments|chat_100/);
});

test("问候后的全队确认只推理一次，三人可分别回复，也可按人设不参与", async () => {
  const third: ChatActor = { ...bob, name: "阿绿", characterId: 3, bot: "dev/C", sessionId: "ccc" };
  const people = [alice, bob, third].map(actor => ({ ...actor, party: { ...actor.party!, members: [1, 2, 3, 4] } }));
  const scenes: Scene[] = [];
  for (const [order, speakers] of [[people, people], [people.toReversed(), [people[2], people[0]]]]) {
    const inbox = [message(people[0], 0, "大家好"), ...order.map(actor => message(actor, 35_000, "都在么？"))];
    const delivered: ChatActor[] = [];
    const director = new ChatDirector({
      poll: () => ({ actors: people, messages: inbox.splice(0) }), pending: () => true,
      reply: msg => { delivered.push(msg.actor); return "web_submitted"; },
    }, async scene => {
      scenes.push(scene);
      return lines(...speakers.map(({ name }) => ({ actor: name, text: "在" })));
    });
    director.poll(35_000);
    director.poll(35_500);
    await Promise.resolve();
    for (const now of [36_000, 37_500, 39_000]) director.poll(now);
    assert.deepEqual(delivered, speakers);
  }
  assert.equal(scenes.length, 2);
  assert.deepEqual(scenes[0].history.map(h => [h.text, !!h.focus]), [["大家好", false], ["都在么？", true]]);
  assert.deepEqual(scenes[0].actors, scenes[1].actors.toReversed());
  assert.equal(new Set(scenes[0].actors.map(a => a.voice)).size, 3);
});

test("以已发生的对话为前提，只对最后的反问推理，原话归属与本轮候选相互独立", () => {
  const greeting = "你好呀！初次见面，你也在组队里吗？";
  const question = "这不废话么？不然你怎么在组队消息里面看见我说话";
  for (const present of [true, false]) {
    const { poll, scenes } = stage(async () => lines());
    const history = [message(alice, 0, "大家好"), message(bob, 2900, greeting, alice.name),
      outgoing(alice, 3000, greeting, undefined, "chat_0")];
    poll(61_100, ...history, message(bob, 61_000, question), ...(present ? [message(alice, 61_050, question)] : []));
    poll(61_600);
    assert.equal(scenes.length, 1);
    assert.deepEqual(scenes[0].history.map(h => [h.sender, h.role, h.source, h.text, !!h.focus]), [
      ["玩家", "player", "chat", "大家好", false],
      [alice.name, "actor", "director", greeting, false],
      ["玩家", "player", "chat", question, true],
    ]);
    assert.deepEqual(scenes[0].actors.map(a => a.name), present ? [bob.name, alice.name] : [bob.name]);
    assert.deepEqual(scenes[0].history.map(h => h.canSpeak), [false, present, false]);
  }
});

test("私聊按玩家与收件人隔离；队伍更换成员不继承；无关发言可沉默", async () => {
  const { poll, scenes, sent, log } = stage(async () => lines());
  poll(0, message(alice, 0, "私密", "甲", "whisper"), message(alice, 0, "普通", "乙", "whisper"),
    message(bob, 0, "你好", "甲", "whisper"), message(bob, 0, "队聊", "甲"));
  poll(500);
  await Promise.resolve();
  poll(1000, message(alice, 1000, "还在吗", "甲", "whisper"),
    message({ ...bob, party: { ...bob.party!, members: [2, 3] } }, 1000, "重新组队", "甲"));
  poll(1500);
  assert.deepEqual(scenes.map(s => s.history.map(h => h.text)), [["私密"], ["普通"], ["你好"], ["队聊"], ["私密", "还在吗"], ["重新组队"]]);
  const sessions = chatSessions(log.view().rows);
  assert.equal(sessions.length, 5);
  const whisper = sessions.find(s => s.rounds.length === 2)!;
  assert.equal(whisper.title, "甲 ↔ 小白");
  assert.equal(whisper.latest.startedAt, 1500);
  assert.doesNotMatch(JSON.stringify(log.view()), /私密|重新组队|还在吗/);
  const other = sessions.find(s => s.id !== whisper.id)!;
  const selected = log.view(other.latest.id, whisper.id);
  assert.equal(selected.detail, undefined);
  assert.deepEqual(selected.session?.messages.map(m => m.text), ["私密", "还在吗"]);
  assert.equal(log.view(whisper.latest.id, whisper.id).detail?.scene.history.length, 2);
  assert.deepEqual(sent, []);
});

test("合并收件期间撤销聊天授权，既不调用模型也不把未提交的私聊带到下一轮", () => {
  let active = true;
  const { poll, scenes } = stage(async () => lines(), () => active);
  poll(0, message(alice, 0, "撤销前", "甲", "whisper"));
  active = false;
  poll(500);
  active = true;
  poll(1000, message(alice, 1000, "重开", "甲", "whisper"));
  poll(1500);
  assert.deepEqual(scenes.map(scene => scene.history.map(line => line.text)), [["重开"]]);
});

test("队聊指令与私聊回执分别留在原对话，只有普通玩家发言能触发", () => {
  const { poll, scenes } = stage(async () => lines());
  poll(100, { ...message(alice, 0, "#位置"), kind: "context", source: "command" },
    { ...message(bob, 80, "#位置"), kind: "context", source: "command" });
  poll(600, outgoing(alice, 400, "我在村庄（频道 1）", "玩家"), outgoing(bob, 450, "我在码头", "玩家"));
  poll(1200, { ...message(alice, 1100, "where", "甲", "whisper"), kind: "context", source: "command" }, outgoing(alice, 1200, "我在村庄", "甲"));
  poll(1800);
  assert.equal(scenes.length, 0);
  poll(2000, message(alice, 2000, "我刚才发了什么？"), message(alice, 2000, "你刚才说几线？", "玩家", "whisper"),
    message(alice, 2000, "刚才说了啥？", "甲", "whisper"));
  poll(2500);
  assert.deepEqual(scenes[2].history.map(h => h.source), ["command", "command", "chat"]);
  assert.deepEqual(scenes[2].history.map(h => h.role), ["player", "actor", "player"]);
  assert.deepEqual(scenes.map(s => s.history.map(h => [h.sender, h.text])), [
    [["玩家", "#位置"], ["玩家", "我刚才发了什么？"]],
    [["小白", "我在村庄（频道 1）"], ["玩家", "你刚才说几线？"]],
    [["甲", "where"], ["小白", "我在村庄"], ["甲", "刚才说了啥？"]],
  ]);
});

test("收件合并期间的背景发言不改变问题和可回答的角色", () => {
  const { poll, scenes } = stage(async () => lines());
  poll(100, message(alice, 100, "谁在？"));
  poll(600, outgoing(alice, 200, "正在准备"), message(bob, 250, "谁在？"),
    { ...message(alice, 260, "#状态"), kind: "context" }, { ...message(bob, 280, "#状态"), kind: "context" });
  assert.equal(scenes.length, 1);
  assert.deepEqual(scenes[0].actors.map(a => a.name), ["小白", "阿强"]);
  assert.deepEqual(scenes[0].history.map(h => h.text), ["谁在？", "正在准备", "#状态"]);
  assert.deepEqual(scenes[0].history.filter(h => h.focus).map(h => h.text), ["谁在？"]);
});

test("写入槽但未实际发出的草稿不进入下一轮历史", async () => {
  const { poll, scenes, sent } = stage(async () => lines(first));
  poll(0, message(alice, 0, "在吗", "甲", "whisper"));
  poll(500);
  await Promise.resolve();
  poll(1000);
  assert.equal(sent.length, 1);
  poll(1500, message(alice, 1500, "怎么不说话？", "甲", "whisper"));
  poll(2000);
  assert.deepEqual(scenes[1].history.map(h => h.text), ["在吗", "怎么不说话？"]);
});

test("历史限三十二条，五分钟后新消息不带旧上下文", async () => {
  const { poll, scenes, log } = stage(async () => lines());
  for (let i = 0; i < 35; i++) poll(i, message(alice, i, String(i)));
  poll(600);
  await Promise.resolve();
  assert.equal(scenes[0].history.length, 32);
  assert.equal(scenes[0].history[0].text, "3");
  poll(301000, message(alice, 301000, "新的"));
  poll(301500);
  assert.deepEqual(scenes[1].history, [{ sender: "玩家", role: "player", canSpeak: false, text: "新的", source: "chat", focus: true }]);
  const sessions = chatSessions(log.view().rows);
  assert.equal(sessions.length, 2);
  assert.deepEqual(log.view(undefined, sessions[0].id).session?.messages.map(m => m.text), ["新的"]);
});

test("同队换人提问仍是同一会话；滚动上下文不截断之前的轮次，同文同时间不误合并", async () => {
  const { poll, log } = stage(async () => lines());
  for (let i = 0; i < 34; i++) {
    poll(i * 1000, message(alice, i * 1000, "相同", i % 2 ? "甲" : "乙"));
    poll(i * 1000 + 500);
    await Promise.resolve();
  }
  poll(34000, message(alice, 34000, "重复"), message(alice, 34000, "重复"));
  poll(34500);
  const [session] = chatSessions(log.view().rows);
  assert.equal(session.rounds.length, 35);
  assert.equal(session.latest.historyCount, 32);
  const messages = log.view(undefined, session.id).session!.messages;
  assert.equal(messages.length, 36);
  assert.deepEqual(messages.slice(-2).map(m => m.text), ["重复", "重复"]);
  assert.equal(messages.filter(m => m.roundId).length, 35);
});

test("真人插话撤销剩余台词，迟到的模型答案和停机中的请求不能投递", async () => {
  const pending: { signal: AbortSignal; finish: (raw: Generation) => void }[] = [];
  const { poll, scenes, sent, director, log } = stage(signal => new Promise(finish => pending.push({ signal, finish })));
  poll(0, message(alice, 0, "在吗"), message(bob, 0, "在吗"));
  poll(500);
  pending[0].finish(lines(first, second));
  await Promise.resolve();
  poll(1000);
  poll(1500, outgoing(alice, 1200, "在呀", undefined, "chat_0"), message(bob, 1500, "等等"));
  poll(2000);
  poll(2500, message(bob, 2500, "算了"));
  assert.equal(pending[1].signal.aborted, true);
  pending[1].finish(lines(second));
  await Promise.resolve();
  poll(3000);
  assert.deepEqual(scenes[2].history.map(h => h.text), ["在吗", "在呀", "等等", "算了"]);
  director.close();
  assert.equal(pending[2].signal.aborted, true);
  pending[2].finish(lines(second));
  await Promise.resolve();
  poll(4000);
  assert.equal(sent.length, 1);
  const { rows } = log.view();
  assert.deepEqual(rows.map(row => row.status), ["cancelled", "cancelled", "cancelled"]);
  assert.deepEqual(log.view(rows[2].id).detail?.calls.map(call => call.state), ["sent", "cancelled"]);
});

test("固定指令和已知 Bot 不唤醒；越权、重复、伪造指令和模型异常均整轮静默", async () => {
  for (const raw of [lines(second), lines(first, first), lines({ ...first, text: " #跟随" }), lines({ ...first, text: "好\n#停止" }),
    lines({ ...first, text: "好".repeat(61) }), lines({ ...first, target: "别人" }), lines(first, first, first, first),
    { ...lines(first), finishReason: "length" }, { text: "", toolCalls: [{ toolCallId: "bad", toolName: "follow", input: first }] },
    { text: "", toolCalls: [{ toolCallId: "bad", toolName: "sendMessage", input: first, invalid: true }] }, null]) {
    const { poll, scenes, sent, log } = stage(async () => { if (!raw) throw new Error("provider failure: hidden-api-key"); return raw; });
    poll(0, message(alice, 0, "#打猎"), message(alice, 0, "回复", bob.name));
    poll(500);
    assert.equal(scenes.length, 0);
    assert.equal(log.view().rows.length, 0);
    poll(1000, message(alice, 1000, "你好", "甲", "whisper"));
    poll(1500);
    await Promise.resolve();
    poll(2000);
    assert.equal(scenes.length, 1);
    assert.deepEqual(sent, []);
    const [row] = log.view().rows;
    assert.equal(row.status, raw ? "invalid" : "error");
    assert.doesNotMatch(JSON.stringify(log.view(row.id)), /hidden-api-key/);
  }
});

test("只有工具调用可以发言，旧剧本和普通最终文本都只供日志查看", async () => {
  for (const text of ["你好", "沉默", JSON.stringify({ lines: [first] })]) {
    const { log, poll, sent } = stage(async () => ({ text, toolCalls: [] }));
    poll(0, message(alice, 0, "闲聊"));
    poll(500);
    await Promise.resolve();
    poll(1000);
    const [row] = log.view().rows;
    assert.equal(row.status, "silent");
    assert.equal(log.view(row.id).detail?.finalText, text);
    assert.equal(sent.length, 0);
  }
});

test("列表不含正文；详情按来源、角色、会话、对端和原收件编号确认，同文回执不算", async () => {
  const { log, poll, sent } = stage(async () => ({ ...lines(first), inputTokens: 150, outputTokens: 22, text: "不发这句" }));
  poll(0, message(alice, 0, "保密问题", "甲", "whisper"));
  poll(500);
  const [row] = log.view().rows;
  assert.equal(row.status, "generating");
  await Promise.resolve();
  assert.equal(log.view().rows[0].status, "dispatching");
  poll(1000);
  assert.deepEqual(sent.map(([, text]) => text), ["在呀"]);
  const receipt = outgoing(alice, 1700, "在呀", "甲", "chat_0");
  poll(1500, outgoing(alice, 1100, "在呀", "甲"), outgoing(alice, 1100, "在呀", "乙", "chat_0"),
    outgoing(bob, 1100, "在呀", "甲", "chat_0"), outgoing(alice, 1100, "在呀", undefined, "chat_0"),
    outgoing({ ...alice, sessionId: "other" }, 1100, "在呀", "甲", "chat_0"), outgoing(alice, 1100, "在呀", "甲", "chat_other"),
    { ...receipt, created_ms: 1200, source: "script" });
  assert.equal(log.view().rows[0].status, "submitted");
  poll(2000, receipt, receipt);
  assert.doesNotMatch(JSON.stringify(log.view()), /保密问题|不发这句|在呀|instructions|arguments/);
  assert.equal(log.view("wrong").detail, undefined);
  const detail = log.view(row.id).detail!;
  assert.equal(detail.status, "sent");
  assert.equal(detail.sentCount, 1);
  assert.equal(detail.scene.history[0].text, "保密问题");
  assert.equal(detail.inputTokens, 150);
  assert.equal(detail.outputTokens, 22);
  assert.deepEqual(detail.calls, [{ id: "call_0", name: "sendMessage", arguments: JSON.stringify(first),
    state: "sent", replyTo: "chat_0", submittedAt: 1000, sentAt: 1700, trace: [
      { at: 1000, code: "web_submitted", slot: 1 },
      { at: 1500, code: "web_conversation", slot: 1 },
      { at: 1500, code: "web_source", slot: 1 },
      { at: 2000, code: "web_confirmed", slot: 1 },
    ] }]);
});

test("队友听到回声不能确认实发；本端凭原收件编号确认，不靠两端时钟排序或台词比对", async () => {
  const { log, poll } = stage(async () => lines(first));
  poll(0, message(alice, 0, "在吗"));
  poll(500);
  await Promise.resolve();
  poll(1000);
  poll(1500, message(bob, 1050, "在呀", alice.name), outgoing({ ...alice, party: { ...alice.party!, generation: 10 } }, 1100, "在呀", undefined, "chat_0"));
  assert.equal(log.view().rows[0].sentCount, 0);
  poll(2000, outgoing(alice, 999, "在呀", undefined, "chat_0"));
  assert.equal(log.view().rows[0].status, "sent");
});

test("投递失败终止后续发言，缺少原生记录只标为未确认", async () => {
  for (const deliver of [true, false]) {
    const { poll, log } = stage(async () => lines(first, second), () => true, deliver);
    poll(0, message(alice, 0, "在吗"), message(bob, 0, "在吗"));
    poll(500);
    await Promise.resolve();
    poll(1000); poll(2500); poll(23000);
    const [row] = log.view().rows;
    assert.equal(row.status, deliver ? "unconfirmed" : "failed");
    assert.deepEqual(log.view(row.id).detail?.calls.map(c => c.state), deliver ? ["unconfirmed", "unconfirmed"] : ["failed", "cancelled"]);
    const calls = log.view(row.id).detail!.calls;
    assert.deepEqual(calls[0].trace?.map(s => s.code), deliver ? ["web_submitted", "web_timeout"] : ["web_occupied"]);
    if (!deliver) {
      assert.equal(calls[0].submittedAt, undefined);
      assert.equal(calls[1].trace, undefined);
      continue;
    }
    poll(24000, outgoing(alice, 23900, "在呀", undefined, "chat_0"));
    assert.equal(calls[0].trace?.at(-1)?.code, "web_late");
    assert.equal(calls[1].trace?.at(-1)?.code, "web_timeout");
    assert.equal(log.view(row.id).detail!.sentCount, 0);
  }
});

test("日志最多保留一百轮且三十分钟清理，不改变五分钟的对话窗口", () => {
  const log = new ChatLog();
  const scene: Scene = { channel: "party", actors: [], history: [{ sender: "甲", role: "player", canSpeak: false, text: "你好", source: "chat", focus: true }] };
  const history = [{ ...scene.history[0], time: 0, seq: 1, outgoing: false }];
  const first = log.begin(scene, "提示", 0, { id: "previous", history });
  for (let i = 1; i <= 100; ++i) log.begin(scene, "提示", i, { id: `session-${i}`, history });
  assert.equal(log.view().rows.length, 100);
  assert.equal(log.view(first.id).detail, undefined);
  assert.equal(log.view(undefined, first.sessionId).session, undefined);
  log.prune(1_800_099);
  assert.deepEqual(log.view().rows.map(row => row.startedAt), [100]);
  log.prune(1_800_100);
  assert.equal(log.view().rows.length, 0);
  assert.equal(log.view(undefined, "session-100").session, undefined);
});

test("AI SDK 区分游戏图鉴和收件人查询，直接发言不追加请求；未填思考强度则省略", async t => {
  const calls: { url?: string; auth?: string; body: Record<string, unknown> }[] = [];
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req.setEncoding("utf8")) body += chunk;
    calls.push({ url: req.url, auth: req.headers.authorization, body: JSON.parse(body) });
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ choices: [{ index: 0, finish_reason: "tool_calls", message: { role: "assistant", content: null,
      tool_calls: [first, second].map((input, i) => ({ id: `call_${i}`, type: "function",
        function: { name: "sendMessage", arguments: JSON.stringify(input) } })) } }] }));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => { server.close(); });
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const env = { ...process.env, BEIDOU_CHAT_ENVIRONMENTS: "dev", BEIDOU_CHAT_BASE_URL: `http://127.0.0.1:${address.port}/v1`,
    BEIDOU_CHAT_API_KEY: "fake-key", BEIDOU_CHAT_MODEL: "demo", BEIDOU_CHAT_REASONING: "none" };
  assert.equal(chatConfig("live", env), undefined);
  assert.equal(chatConfig("dev", { ...env, BEIDOU_CHAT_ENVIRONMENTS: "" }), undefined);
  assert.equal(chatConfig("dev", { ...env, BEIDOU_CHAT_API_KEY: "" }), undefined);
  const actors = [alice, bob].map(({ name, level, job }) => ({ name, level, job, voice: "直爽" }));
  const scene: Scene = { channel: "party", actors, history: [
    { sender: alice.name, role: "actor", canSpeak: true, source: "director", text: "我喜欢雨天。" },
    { sender: "玩家", role: "player", canSpeak: false, source: "chat", text: "为什么？", focus: true },
  ] };
  for (const [effort, prompt] of [["none"], [""], ["none", "对照提示"]] as const) {
    const config = chatConfig("dev", { ...env, BEIDOU_CHAT_REASONING: effort });
    assert.ok(config);
    const result = await chatModel(config, prompt)(scene, AbortSignal.timeout(8000));
    assert.equal(result.finishReason, "tool-calls");
    assert.deepEqual(result.toolCalls.map(c => [c.toolName, c.input]), [["sendMessage", first], ["sendMessage", second]]);
  }
  assert.equal(calls.length, 3);
  const messages = calls[0].body.messages;
  assert.ok(Array.isArray(messages) && messages.length === 2 && messages[0].role === "system");
  assert.notEqual(messages[0].content, "对照提示");
  assert.equal(messages[1].content, JSON.stringify(scene));
  assert.deepEqual(calls[2].body, { ...calls[0].body, messages: [{ ...messages[0], content: "对照提示" }, messages[1]] });
  assert.equal(calls[0].url, "/v1/chat/completions");
  assert.equal(calls[0].auth, "Bearer fake-key");
  assert.equal(calls[0].body.model, "demo");
  assert.equal(calls[0].body.reasoning_effort, "none");
  assert.equal("reasoning_effort" in calls[1].body, false);
  const tools = calls[0].body.tools;
  assert.ok(Array.isArray(tools));
  assert.deepEqual(tools.map(t => t.function.name).sort(),
    ["getAppearance", "getCharacterStats", "getCurrentActivity", "getEquipment", "getInventory", "getItemInfo", "getLocation", "getMapInfo", "getMonsterInfo",
      "getNearbyMonsters", "getNearbyPlayers", "getParty", "getQuests", "getSkills", "sendMessage"]);
  for (const tool of tools) {
    assert.equal(tool.function.parameters.additionalProperties, false);
    if (tool.function.name.endsWith("Info")) {
      assert.deepEqual(Object.keys(tool.function.parameters.properties), ["query"]);
      assert.deepEqual(tool.function.parameters.required, ["query"]);
      assert.equal(tool.function.parameters.properties.query.maxLength, 64);
      continue;
    }
    assert.deepEqual(tool.function.parameters.properties.actor.enum, [alice.name, bob.name]);
    const field = tool.function.name === "sendMessage" ? "text" :
      ["getLocation", "getCharacterStats", "getParty", "getCurrentActivity"].includes(tool.function.name) ? undefined : "query";
    assert.deepEqual(Object.keys(tool.function.parameters.properties).sort(), field ? ["actor", field] : ["actor"]);
    if (field === "query") {
      assert.deepEqual(tool.function.parameters.required, ["actor"]);
      assert.equal(tool.function.parameters.properties.query.maxLength, 64);
    }
  }
  assert.equal(calls[0].body.tool_choice, "auto");
});
