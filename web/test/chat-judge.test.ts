import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import test from "node:test";
import { chatJudge, judgeConfig, summarizeJudgments, type Judgment } from "../eval/chat-judge.ts";
import { replyToLast } from "../eval/chat-round.ts";
import type { ChatActor, ChatMessage } from "../lib/coop/chat-mailbox.ts";

const director = { baseURL: "http://127.0.0.1:1", model: "director", apiKey: "director-only", reasoning: "none" } as const;

test("裁判可用独立模型与思考档位，替换地址时不得把导演密钥送往别处", () => {
  const env = { NODE_ENV: "test" } as const;
  assert.deepEqual(judgeConfig(director, env), { ...director, reasoning: undefined });
  assert.deepEqual(judgeConfig(director, { ...env, BEIDOU_JUDGE_MODEL: "other", BEIDOU_JUDGE_REASONING: "low" }),
    { ...director, model: "other", reasoning: "low" });
  assert.throws(() => judgeConfig(director, { ...env, BEIDOU_JUDGE_BASE_URL: "http://127.0.0.1:2" }), /成对/);
  assert.throws(() => judgeConfig(director, { ...env, BEIDOU_JUDGE_API_KEY: "other-key" }), /成对/);
});

test("一轮多人共用一次盲评，输入按发言顺序且不含场景标签、答案、导演提示或草稿", { timeout: 10000 }, async t => {
  const requests: { model: string; messages: { role: string; content: string }[];
    tools: { function: { name: string; parameters: { properties: Record<string, { enum?: number[] }> } } }[] }[] = [];
  const marks = { facts: 10, roles: 10, context: 10, intent: 10, style: 10 };
  const rating = { ...marks, reason: "按顺序回应，符合各自身份。" };
  let grades: unknown[] = [rating];
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const part of req.setEncoding("utf8")) body += part;
    requests.push(JSON.parse(body));
    res.setHeader("content-type", "application/json");
    if (!grades.length) {
      res.statusCode = 503;
      res.end(JSON.stringify({ error: { message: "不得记录此内容" } }));
      return;
    }
    res.end(JSON.stringify({ usage: { prompt_tokens: 2, completion_tokens: 3, total_tokens: 5 }, choices: [{ index: 0,
      finish_reason: "tool_calls", message: { role: "assistant", content: null, tool_calls: grades.map((input, i) => ({
        id: `grade_${i}`, type: "function", function: { name: "grade", arguments: JSON.stringify(input) },
      })) } }] }));
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => { server.close(); });
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const judge = chatJudge(judgeConfig(director, { NODE_ENV: "test", BEIDOU_JUDGE_MODEL: "reviewer",
    BEIDOU_JUDGE_BASE_URL: `http://127.0.0.1:${address.port}/v1`, BEIDOU_JUDGE_API_KEY: "local" }));
  const actors: ChatActor[] = ["甲", "乙"].map((name, i) => ({ name, bot: `dev/t${i}`, characterId: i + 1,
    sessionId: name, level: 30, job: 100, enabled: true, party: { id: 1, generation: 2, members: [1, 2, 3] } }));
  const messages: ChatMessage[] = actors.map(actor => ({ actor, slot: 2, id: `m${actor.characterId}`, created_ms: 4000,
    sender: "玩家", channel: "party", text: "还有多少啊", kind: "heard", source: "chat" }));
  messages.unshift({ ...messages[0], slot: 1, id: "earlier", created_ms: 1000, text: "蓝药呢" });
  const lines = [{ actor: "乙", text: "我有六瓶。" }, { actor: "甲", text: "那先留着吧。" }];
  const { detail, replies, requests: generated } = await replyToLast({ actors, messages }, async (_scene, _signal, previous) => ({
    text: "未发出的草稿", toolCalls: previous ? lines.map((input, i) => ({ toolName: "sendMessage", toolCallId: `s${i}`, input })) :
      [{ toolName: "getInventory", toolCallId: "read", input: { actor: "乙" } }],
  }), async bot => {
    assert.equal(bot, actors[1].bot);
    return { character_id: 2, name: "乙", inventory: { complete: true, items: [{ id: 3, name: "蓝药", quantity: 6 }] } };
  });
  assert.equal(generated, 2);
  assert.deepEqual(replies, lines);
  const turn = { ...detail, sample: "隐藏场景", expected: "隐藏答案", variant: "隐藏版本", instructions: "隐藏提示" };
  assert.deepEqual(await judge(turn, replies), { status: "graded", marks, score: 10, pass: true, reason: rating.reason });
  assert.equal(requests.length, 1);
  const first = requests[0];
  assert.equal(first.model, "reviewer");
  assert.deepEqual(first.tools.map(t => t.function.name), ["grade"]);
  for (const key of Object.keys(marks)) {
    assert.deepEqual(first.tools[0].function.parameters.properties[key].enum, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
  }
  assert.deepEqual(first.messages.map(m => m.role), ["system", "user"]);
  assert.doesNotMatch(JSON.stringify(first), /未发出的草稿|隐藏|director-only/);
  assert.doesNotMatch(first.messages[0].content, /甲|乙|蓝药|还有多少/);
  assert.deepEqual(JSON.parse(first.messages[1].content), { channel: "party", actors: detail.scene.actors, replies,
    history: [
      { sender: "玩家", role: "player", canSpeak: false, text: "蓝药呢", source: "chat" },
      { sender: "玩家", role: "player", canSpeak: false, text: "还有多少啊", source: "chat", focus: true },
    ],
    observations: [{ tool: "getInventory", result: JSON.parse(detail.queries[0].result!) }] });

  // Silence is still graded by the same rubric. A failed director is not silence.
  grades = [{ ...rating, facts: 0 }];
  const zero = await judge({ scene: detail.scene, queries: [], status: "silent" }, []);
  assert.ok(zero.status === "graded" && zero.score === 8 && !zero.pass);
  assert.equal(requests[1].messages[0].content, first.messages[0].content);
  assert.deepEqual(JSON.parse(requests[1].messages[1].content).replies, []);
  assert.deepEqual(await judge({ ...turn, status: "timeout" }, []), { status: "director_failed" });
  assert.equal(requests.length, 2);
  grades = [{ ...rating, roles: 4 }];
  const severe = await judge(turn, replies);
  assert.ok(severe.status === "graded" && severe.score === 8.8 && !severe.pass);
  grades = [{ ...rating, roles: 9, context: 8, intent: 5, style: 8 }];
  const eight = await judge(turn, replies);
  assert.ok(eight.status === "graded" && eight.score === 8 && eight.pass);
  grades = [{ ...rating, roles: 9, context: 8, intent: 5, style: 7 }];
  const below = await judge(turn, replies);
  assert.ok(below.status === "graded" && below.score === 7.8 && !below.pass);
  const summary = summarizeJudgments([eight, below]);
  assert.ok(summary && "pass" in summary);
  assert.equal(summary.mean, 7.9);
  assert.equal(summary.byAxis.style, 7.5);
  assert.equal(summary.pass.hits, 1);
  for (grades of [[{ ...rating, roles: -1 }], [{ ...rating, facts: 11 }], [{ ...rating, style: "9" }], [{ ...rating, intent: 1.5 }],
    [{ ...rating, reason: " " }], [marks], [{ ...rating, pass: true }], [rating, rating]]) {
    assert.equal((await judge(turn, replies)).status, "invalid_grade");
  }
  grades = [];
  const before = requests.length;
  assert.deepEqual(await judge(turn, replies), { status: "judge_failed" });
  assert.equal(requests.length, before + 1);
});

test("按有效评分计算区间，缺失不能变成低分或肯定达标", () => {
  const good: Judgment = { status: "graded", marks: { facts: 10, roles: 10, context: 10, intent: 10, style: 10 },
    reason: "有依据", score: 10, pass: true };
  const samples = Array.from({ length: 24 }, () => good);
  assert.equal(summarizeJudgments([]), undefined);
  assert.equal(summarizeJudgments([good])?.verdict, "样本不足");
  assert.equal(summarizeJudgments(samples.slice(0, 8))?.verdict, "不确定");
  assert.equal(summarizeJudgments(samples)?.verdict, "支持");
  const missing: Judgment[] = [{ status: "judge_failed" }, { status: "director_failed" },
    { status: "invalid_grade", finishReason: "length", calls: 0 }];
  assert.deepEqual(summarizeJudgments(missing), { total: 3, graded: 0, judgeFailed: 1, directorFailed: 1,
    invalidGrade: 1, verdict: "无有效评分" });
  const mixed = summarizeJudgments([...samples, ...missing]);
  assert.ok(mixed && "pass" in mixed);
  assert.equal(mixed.verdict, "评分不全");
  assert.equal(mixed.mean, 10);
  assert.equal(mixed.pass.total, 24);
  assert.equal(mixed.total, 27);
});
