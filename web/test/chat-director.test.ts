import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { chatConfig } from "../lib/coop/chat-config.ts";
import { ChatDirector, chatModel } from "../lib/coop/chat-director.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";

const alice: ChatActor = { bot: "dev/A", name: "小白", level: 30, job: 230, characterId: 1, sessionId: "aaa", enabled: true,
  party: { id: 77, generation: 9, members: [1, 2, 3] } };
const bob: ChatActor = { ...alice, bot: "dev/B", name: "阿强", characterId: 2, sessionId: "bbb",
  party: { id: 77, generation: 2, members: [3, 2, 1] } };
function message(actor: ChatActor, created_ms: number, text: string, sender = "玩家", channel: ChatMessage["channel"] = "party"): ChatMessage {
  return { actor, slot: 1, id: `chat_${created_ms}`, created_ms, channel, sender, text, kind: "heard" };
}
function outgoing(actor: ChatActor, time: number, text: string, target?: string): ChatMessage {
  return { ...message(actor, time, text, actor.name, target ? "whisper" : "party"), kind: "sent", target };
}
const first = { actor: "小白", text: "在呀" }, second = { actor: "阿强", text: "我也在" };
const lines = (...lines: unknown[]) => JSON.stringify({ lines });

type Scene = Parameters<ReturnType<typeof chatModel>>[0];
function stage(generate: (signal: AbortSignal) => Promise<string>, pending = () => true) {
  const scenes: Scene[] = [], sent: [ChatMessage, string][] = [], inbox: ChatMessage[] = [];
  const director = new ChatDirector({
    poll: () => ({ actors: [alice, bob], messages: inbox.splice(0) }),
    pending,
    reply: (message, text) => { sent.push([message, text]); return true; },
  }, (scene, signal) => { scenes.push(scene); return generate(signal); });
  return { scenes, sent, poll(now: number, ...messages: ChatMessage[]) { inbox.push(...messages); director.poll(now); }, director };
}

test("同队不同接收时间只导演一次，按人分槽；演员回声不递归，真人重复发言仍可触发", async () => {
  const { poll, scenes, sent } = stage(async () => lines(first, second));
  const a = message(alice, 100, "在吗"), b = message(bob, 150, "在吗");
  poll(100, a);
  poll(600, b);
  await Promise.resolve();
  poll(1100);
  poll(1600, outgoing(alice, 1300, "在呀"), message(bob, 1400, "在呀", "小白"));
  assert.deepEqual(sent, [[a, "在呀"]]);
  poll(2600);
  poll(3100, message(alice, 2800, "我也在", "阿强"), outgoing(bob, 2850, "我也在"));
  poll(4000);
  assert.deepEqual(sent, [[a, "在呀"], [b, "我也在"]]);
  assert.equal(scenes.length, 1);
  assert.deepEqual(scenes[0].actors.map(a => a.name), ["小白", "阿强"]);
  assert.deepEqual(scenes[0].history, [{ sender: "玩家", text: "在吗", focus: true }]);
  poll(4100, message(alice, 4100, "在吗"), message(alice, 4170, "在吗"));
  poll(4600);
  assert.deepEqual(scenes[1].history.map(h => h.text), ["在吗", "在呀", "我也在", "在吗", "在吗"]);
});

test("私聊按玩家与收件人隔离；队伍更换成员不继承；无关发言可沉默", async () => {
  const { poll, scenes, sent } = stage(async () => lines());
  poll(0, message(alice, 0, "私密", "甲", "whisper"), message(alice, 0, "普通", "乙", "whisper"),
    message(bob, 0, "你好", "甲", "whisper"), message(bob, 0, "队聊", "甲"));
  poll(500);
  await Promise.resolve();
  poll(1000, message(alice, 1000, "还在吗", "甲", "whisper"),
    message({ ...bob, party: { ...bob.party!, members: [2, 3] } }, 1000, "重新组队", "甲"));
  poll(1500);
  assert.deepEqual(scenes.map(s => s.history.map(h => h.text)), [["私密"], ["普通"], ["你好"], ["队聊"], ["私密", "还在吗"], ["重新组队"]]);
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
  poll(100, { ...message(alice, 0, "#位置"), kind: "context" }, { ...message(bob, 80, "#位置"), kind: "context" });
  poll(600, outgoing(alice, 400, "我在村庄（频道 1）", "玩家"), outgoing(bob, 450, "我在码头", "玩家"));
  poll(1200, { ...message(alice, 1100, "where", "甲", "whisper"), kind: "context" }, outgoing(alice, 1200, "我在村庄", "甲"));
  poll(1800);
  assert.equal(scenes.length, 0);
  poll(2000, message(alice, 2000, "我刚才发了什么？"), message(alice, 2000, "你刚才说几线？", "玩家", "whisper"),
    message(alice, 2000, "刚才说了啥？", "甲", "whisper"));
  poll(2500);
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
  const { poll, scenes } = stage(async () => lines());
  for (let i = 0; i < 35; i++) poll(i, message(alice, i, String(i)));
  poll(600);
  await Promise.resolve();
  assert.equal(scenes[0].history.length, 32);
  assert.equal(scenes[0].history[0].text, "3");
  poll(301000, message(alice, 301000, "新的"));
  poll(301500);
  assert.deepEqual(scenes[1].history, [{ sender: "玩家", text: "新的", focus: true }]);
});

test("真人插话撤销剩余台词，迟到的模型答案和停机中的请求不能投递", async () => {
  const pending: { signal: AbortSignal; finish: (raw: string) => void }[] = [];
  const { poll, scenes, sent, director } = stage(signal => new Promise(finish => pending.push({ signal, finish })));
  poll(0, message(alice, 0, "在吗"), message(bob, 0, "在吗"));
  poll(500);
  pending[0].finish(lines(first, second));
  await Promise.resolve();
  poll(1000);
  poll(1500, outgoing(alice, 1200, "在呀"), message(bob, 1500, "等等"));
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
});

test("固定指令和已知 Bot 不唤醒；越权、重复、伪造指令和模型异常均整轮静默", async () => {
  for (const raw of [lines(second), lines(first, first), lines({ ...first, text: " #跟随" }), lines({ ...first, text: "好\n#停止" }),
    lines({ ...first, text: "好".repeat(61) }), lines({ ...first, target: "别人" }), lines(first, first, first, first), "非 JSON", null]) {
    const { poll, scenes, sent } = stage(async () => { if (!raw) throw new Error("provider failure"); return raw; });
    poll(0, message(alice, 0, "#打猎"), message(alice, 0, "回复", bob.name));
    poll(500);
    assert.equal(scenes.length, 0);
    poll(1000, message(alice, 1000, "你好", "甲", "whisper"));
    poll(1500);
    await Promise.resolve();
    poll(2000);
    assert.equal(scenes.length, 1);
    assert.deepEqual(sent, []);
  }
});

test("配置按区启用，AI SDK 向兼容服务只交场景、不交工具；未填思考强度则省略", async t => {
  const calls: { url?: string; auth?: string; body: Record<string, unknown> }[] = [];
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req.setEncoding("utf8")) body += chunk;
    calls.push({ url: req.url, auth: req.headers.authorization, body: JSON.parse(body) });
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: lines(first) } }] }));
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
  for (const effort of ["none", ""]) {
    const config = chatConfig("dev", { ...env, BEIDOU_CHAT_REASONING: effort });
    assert.ok(config);
    const result = await chatModel(config)({ channel: "whisper", actors: [], history: [] }, AbortSignal.timeout(8000));
    assert.equal(result, lines(first));
  }
  assert.equal(calls.length, 2);
  assert.equal(calls[0].url, "/v1/chat/completions");
  assert.equal(calls[0].auth, "Bearer fake-key");
  assert.equal(calls[0].body.model, "demo");
  assert.equal(calls[0].body.reasoning_effort, "none");
  assert.equal("reasoning_effort" in calls[1].body, false);
  assert.equal("tools" in calls[0].body, false);
});
