import assert from "node:assert/strict";
import test from "node:test";
import { ChatLog } from "../lib/coop/chat-log.ts";
import { chatSessions } from "../lib/coop/chat-log-view.ts";

test("状态查询仅在所属轮详情返回，不进入会话消息、摘要正文或发言统计", () => {
  const log = new ChatLog();
  function begin(id: string, seq: number) {
    const line = { seq, time: seq, sender: "玩家", text: `问题 ${seq}`, source: "chat", outgoing: false };
    return log.begin({
      channel: "whisper", actors: [{ name: "小白", level: 30, job: 230, voice: "" }],
      history: [{ ...line, role: "player", canSpeak: false, focus: true }],
    }, "", seq, { id, history: [line] });
  }
  const round = begin("a", 1);
  assert.equal(round.queries.length, 0);
  assert.equal(round.queryCount, 0);
  round.firstStep = { elapsedMs: 20, text: "先查背包" };
  round.queries.push({ id: "q1", name: "getInventory", actor: "小白", arguments: '{"actor":"小白"}',
    state: "ok", elapsedMs: 8, result: "红色药水 42" });
  round.queryCount = round.queries.length;
  const reply = begin("a", 2);
  reply.calls.push({ id: "c1", name: "sendMessage", arguments: "{}", state: "sent" });
  reply.callCount = reply.sentCount = 1;
  begin("b", 3);

  const view = log.view(undefined, "a");
  assert.doesNotMatch(JSON.stringify(view), /queries|firstStep|先查背包|getInventory|arguments|红色药水/);
  assert.deepEqual(view.session?.messages.map(m => m.text), ["问题 1", "问题 2"]);
  assert.deepEqual(view.rows.map(r => [r.queryCount, r.callCount, r.sentCount]), [[0, 0, 0], [0, 1, 1], [1, 0, 0]]);
  assert.deepEqual(chatSessions(view.rows).map(s => [s.id, s.queries, s.calls, s.sent]), [["b", 0, 0, 0], ["a", 1, 1, 1]]);
  assert.equal(log.view(round.id, "a").detail?.queries[0].result, "红色药水 42");
  assert.equal(log.view(round.id, "b").detail, undefined);
});
