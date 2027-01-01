import assert from "node:assert/strict";
import fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { ChatDirector } from "../lib/coop/chat-director.ts";
import { ChatLog } from "../lib/coop/chat-log.ts";
import { ChatMailbox } from "../lib/coop/chat-mailbox.ts";
import { chatProfile } from "../lib/coop/chat-profile.ts";
import { FleetStore } from "../lib/fleet/store.ts";

const now = 1_800_000_000_000;
const actor = { name: "小明", level: 22, job: 0, enabled: true };
const party = { character_id: 7, party_status: "joined", party_id: 25, party_generation: 4, party_member_ids: [7, 8] };
const state = { mode: "agent", session_id: "main", chat_actor: actor, coordination: { ...party, eligible: false } };
const request = { id: "chat_1", created_ms: now, character_id: 7, session_id: "main", channel: "whisper",
  sender: "玩家", text: "你在哪里？", kind: "heard" };
const team = { ...request, id: "chat_2", channel: "party", party_id: 25, party_generation: 4 };

function publish(folder: string, data: unknown = state, stamp = now) {
  const file = join(folder, "state.json");
  fs.mkdirSync(folder, { recursive: true });
  fs.writeFileSync(file, JSON.stringify(data));
  fs.utimesSync(file, stamp / 1000, stamp / 1000);
}

function send(folder: string, slot: number, data: unknown) {
  fs.writeFileSync(join(folder, `director${slot}.request`), JSON.stringify(data));
}

function workspace(t: TestContext) {
  const root = fs.mkdtempSync(join(tmpdir(), "chat-mailbox-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const store = new FleetStore(root, "dev", "web");
  const box = new ChatMailbox(store);
  const folder = join(store.workbenches, "甲/bot");
  publish(folder);
  box.poll(now);
  return { store, box, folder };
}

test("私聊只回原角色的原槽，不串分区、动作邮箱或同队角色；关闭聊天仍能识别机器人", t => {
  const { store, box, folder } = workspace(t);
  const live = join(store.workbenches, "../live/甲/bot"), other = join(store.workbenches, "乙/bot");
  publish(live);
  publish(other, { ...state, chat_actor: { ...actor, name: "小红", enabled: false }, coordination: { character_id: 8 } });
  send(live, 8, request);
  send(other, 8, { ...request, character_id: 8 });
  send(folder, 8, request);
  fs.writeFileSync(join(folder, "command.request"), "untouched");
  const { actors, messages } = box.poll(now + 500);
  assert.equal(actors.length, 2);
  assert.ok(actors.some(a => a.bot === "dev/乙" && !a.enabled));
  assert.equal(messages.length, 1);
  const [message] = messages;
  assert.equal(message.actor.bot, "dev/甲");
  assert.equal(message.slot, 8);
  assert.equal(message.text, request.text);
  assert.equal(box.reply({ ...message, actor: actors.find(a => !a.enabled)! }, "别处", now + 600), "web_revoked");
  assert.equal(box.reply(message, "在这儿", now + 600), "web_submitted");
  assert.equal(box.reply(message, "第二次", now + 700), "web_revoked");
  assert.equal(fs.readFileSync(join(folder, "director8.reply"), "utf8"), "id=chat_1\ntext=在这儿\n");
  assert.equal(fs.readFileSync(join(folder, "command.request"), "utf8"), "untouched");
  assert.deepEqual(fs.readdirSync(other), ["state.json"]);
  assert.deepEqual(fs.readdirSync(live).sort(), ["director8.request", "state.json"]);
  assert.deepEqual(fs.readdirSync(folder).sort(), ["command.request", "director.conf", "director8.reply", "state.json"]);
});

test("非狩猎队聊核实名册与代次；无效槽、重复消息和单个损坏角色不影响其他收件", t => {
  const { store, box, folder } = workspace(t);
  publish(join(store.workbenches, "坏/bot"), { mode: "agent" });
  fs.writeFileSync(join(folder, "director1.request"), "{");
  send(folder, 2, { ...team, party_id: undefined });
  send(folder, 3, { ...team, party_generation: 3 });
  send(folder, 4, { ...request, party_id: 25 });
  send(folder, 5, { ...request, character_id: 8 });
  send(folder, 6, { ...request, session_id: "old" });
  send(folder, 7, team);
  send(folder, 8, team);
  const { actors, messages } = box.poll(now + 500);
  assert.equal(actors.length, 1);
  assert.deepEqual(actors[0].party, { id: 25, generation: 4, members: [7, 8] });
  assert.deepEqual(messages.map(m => m.slot), [7]);
  assert.deepEqual(fs.readdirSync(folder).sort(), ["director.conf", "state.json"]);
  send(folder, 2, team);
  assert.deepEqual(box.poll(now + 600).messages, []);
  assert.equal(box.reply(messages[0], "一起走吧", now + 700), "web_submitted");
  assert.equal(fs.readFileSync(join(folder, "director7.reply"), "utf8"), "id=chat_2\ntext=一起走吧\n");
});

test("收发历史不能绑定答复；拒绝伪造发件人、收件目标或未知类型", t => {
  const { box, folder } = workspace(t);
  const sent = { ...request, kind: "sent", sender: actor.name, target: "玩家", text: "在村庄" };
  send(folder, 1, { ...team, kind: "context", text: "#位置" });
  send(folder, 2, sent);
  send(folder, 3, { ...team, id: "chat_3", kind: "sent", sender: actor.name });
  send(folder, 4, { ...sent, id: "chat_4", target: undefined });
  send(folder, 5, { ...sent, id: "chat_5", sender: "别人" });
  send(folder, 6, { ...request, id: "chat_6", target: "别人" });
  send(folder, 7, { ...request, id: "chat_7", kind: "command" });
  send(folder, 8, { ...team, kind: "sent", id: "chat_8", sender: actor.name, target: "别人" });
  const { messages } = box.poll(now + 500);
  assert.deepEqual(messages.map(m => [m.slot, m.kind, m.target]), [
    [1, "context", undefined], [2, "sent", "玩家"], [3, "sent", undefined],
  ]);
  for (const m of messages) {
    assert.equal(box.pending(m), false);
    assert.equal(box.reply(m, "不要发", now + 600), "web_revoked");
  }
  assert.deepEqual(fs.readdirSync(folder).sort(), ["director.conf", "state.json"]);
});

test("来源和关联编号只作本端记录，非法元信息或带回复编号的收件不进入对话", t => {
  const { box, folder } = workspace(t);
  const sent = { ...team, kind: "sent", sender: actor.name, source: "director", reply_to: "chat_1" };
  send(folder, 1, { ...request, source: "command" });
  send(folder, 2, { ...request, source: "chat", reply_to: "chat_1" });
  send(folder, 3, { ...sent, reply_to: undefined });
  send(folder, 4, { ...sent, reply_to: "x".repeat(129) });
  send(folder, 5, { ...sent, reply_to: "a\nb" });
  send(folder, 6, { ...sent, source: "bad source" });
  send(folder, 7, sent);
  send(folder, 8, { ...request, source: "coordination", kind: "context" });
  const { messages } = box.poll(now + 500);
  assert.deepEqual(messages.map(m => [m.slot, m.source, m.reply_to]), [[7, "director", "chat_1"], [8, "coordination", undefined]]);
  assert.ok(messages.every(m => !box.pending(m)));
});

test("只投影可信基础资料；旧心跳、未知职业或可选字段损坏时不猜测", t => {
  const { box, folder } = workspace(t);
  const [old] = box.poll(now).actors;
  assert.deepEqual(chatProfile(old), { jobName: "新手", jobStage: 0 });
  assert.deepEqual(chatProfile({ ...old, job: 232 }), { jobName: "主教", jobFamily: "魔法师", jobStage: 4 });
  publish(folder, { ...state, map_id: 0, scene_generation: 3, chat_actor: { ...actor, job: 231, channel: 20, map_name: "村庄", party_role: "member" } });
  const [known] = box.poll(now).actors;
  assert.deepEqual([known.mapId, known.sceneGeneration, known.mapName, known.channel], [0, 3, "村庄", 20]);
  assert.deepEqual(chatProfile(known), { jobName: "祭司", jobFamily: "魔法师", jobStage: 3, partyRole: "队员" });
  publish(folder, { ...state, map_id: -1, coordination: { character_id: 7 },
    chat_actor: { ...actor, job: 299, channel: 21, map_name: "村\n庄", party_role: "leader", gender: "男" } });
  const [unknown] = box.poll(now).actors;
  assert.deepEqual([unknown.mapId, unknown.mapName, unknown.channel], [undefined, undefined, undefined]);
  assert.deepEqual(chatProfile(unknown), {});
});

test("查询复核不消费消息、不续租、不取走其他槽，拒绝过期心跳和租约", t => {
  const { box, folder } = workspace(t);
  send(folder, 1, team);
  const [message] = box.poll(now).messages;
  send(folder, 2, request);
  assert.equal(box.currentActor({ ...message }, now), undefined);
  assert.deepEqual(box.currentActor(message, now), message.actor);
  publish(folder, state, now - 10000);
  assert.equal(box.currentActor(message, now), undefined);
  publish(folder, { ...state, map_id: 0, chat_actor: { ...actor, channel: 7 } }, now + 4000);
  const fresh = box.currentActor(message, now + 4000);
  assert.deepEqual([fresh?.mapId, fresh?.channel], [0, 7]);
  assert.equal(box.currentActor(message, now + 5000), undefined);
  assert.equal(fs.existsSync(join(folder, "director2.request")), true);
  assert.equal(box.reply(message, "来了", now + 4100), "web_submitted");
  assert.equal(box.currentActor(message, now + 4200), undefined);
});

test("回写重读心跳；主控、角色、队伍或开关变化后丢弃", t => {
  const { box, folder } = workspace(t);
  const changes = [
    { ...state, session_id: "other" }, { ...state, mode: "idle" }, { ...state, chat_actor: { ...actor, enabled: false } },
    ...[{ character_id: 8 }, { party_id: 26 }, { party_generation: 5 }, { party_status: "none" },
      { party_member_ids: [7, 9] }, { party_member_ids: [7, 7] }].map(change => ({ ...state, coordination: { ...party, ...change } })),
  ];
  for (const [index, change] of changes.entries()) {
    publish(folder);
    send(folder, 1, { ...team, id: `event_${index}` });
    const [message] = box.poll(now + 500).messages;
    publish(folder, change);
    assert.equal(box.currentActor(message, now + 600), undefined);
    assert.equal(box.pending(message), true);
    assert.equal(box.reply(message, "来了", now + 600), change.mode === "idle" ? "web_heartbeat" : "web_changed");
    assert.equal(box.pending(message), false);
  }
  assert.equal(fs.existsSync(join(folder, "director1.reply")), false);
});

test("仅在本轮租约接收，续租不延长消息寿命；重启、未来、过期、陈旧心跳均不补发", t => {
  const { store, box, folder } = workspace(t);
  const config = join(folder, "director.conf");
  assert.equal(fs.readFileSync(config, "utf8"), `session_id=main\nexpires_ms=${now + 5000}\n`);
  send(folder, 1, request);
  send(folder, 2, { ...request, id: "future", created_ms: now + 501 });
  const { messages } = box.poll(now + 500);
  assert.equal(messages.length, 1);
  for (let delta = 3000; delta <= 18_000; delta += 3000) {
    publish(folder, state, now + delta);
    box.poll(now + delta);
  }
  assert.equal(fs.readFileSync(config, "utf8"), `session_id=main\nexpires_ms=${now + 23_000}\n`);
  send(folder, 3, { ...request, id: "expired" });
  assert.deepEqual(box.poll(now + 20_000).messages, []);
  assert.equal(box.reply(messages[0], "晚了", now + 20_000), "web_revoked");
  send(folder, 4, { ...request, created_ms: now + 19_000 });
  assert.deepEqual(new ChatMailbox(store).poll(now + 20_000).messages, []);
  assert.deepEqual(box.poll(now + 21_000).actors, []);
});

test("槽位复用撤销旧消息；不覆盖待收回复，不写多行、危险前缀或超长文本", t => {
  const { box, folder } = workspace(t);
  send(folder, 3, { ...request, id: "previous" });
  const [delayed] = box.poll(now).messages;
  send(folder, 3, { ...request, id: "new" });
  assert.equal(box.reply(delayed, "迟到的回复", now), "web_occupied");
  assert.equal(box.poll(now).messages[0].id, "new");
  send(folder, 1, request);
  const [original] = box.poll(now).messages;
  send(folder, 1, team);
  const [next] = box.poll(now).messages;
  assert.equal(box.reply(original, "旧私聊", now), "web_revoked");
  fs.writeFileSync(join(folder, "director1.reply"), "previous");
  assert.equal(box.reply(next, "新队聊", now), "web_occupied");
  assert.equal(fs.readFileSync(join(folder, "director1.reply"), "utf8"), "previous");
  for (const [i, text] of ["", "一\n二", "a\0b", " #stop", "@角色", "/命令", "!指令", "哈".repeat(61)].entries()) {
    send(folder, 2, { ...request, id: `unsafe_${i}` });
    assert.equal(box.reply(box.poll(now).messages[0], text, now), "web_text");
  }
  assert.equal(fs.existsSync(join(folder, "director2.reply")), false);
});

test("关闭聊天撤销租约，重新启用不发送旧台词或积压请求", t => {
  const { box, folder } = workspace(t);
  send(folder, 1, request);
  const [message] = box.poll(now).messages;
  publish(folder, { ...state, chat_actor: { ...actor, enabled: false } });
  assert.equal(box.poll(now + 500).actors[0].enabled, false);
  assert.equal(fs.existsSync(join(folder, "director.conf")), false);
  send(folder, 2, team);
  publish(folder);
  assert.deepEqual(box.poll(now + 1000).messages, []);
  assert.equal(box.reply(message, "迟到的台词", now + 1000), "web_revoked");
  assert.deepEqual(fs.readdirSync(folder).sort(), ["director.conf", "state.json"]);
});

test("不沿符号链接读写，不允许跨区路径或非协议槽位", t => {
  const { box, store, folder } = workspace(t);
  const live = join(store.workbenches, "../live/甲/bot");
  publish(live);
  send(live, 1, request);
  const target = join(live, "director1.request");
  fs.symlinkSync(target, join(folder, "director1.request"));
  fs.symlinkSync(target, join(folder, "director2.reply"));
  send(folder, 2, team);
  const { messages } = box.poll(now);
  assert.deepEqual(messages.map(m => m.slot), [2]);
  assert.equal(box.reply(messages[0], "不要写入", now), "web_occupied");
  assert.equal(fs.readFileSync(target, "utf8"), JSON.stringify(request));
  assert.throws(() => store.chat("live/甲"));
  assert.throws(() => store.chat("dev/../live/甲"));
  assert.throws(() => store.chat("dev/甲")!.deliver(9, "越界"));
  assert.throws(() => store.chatTraces("live/甲"));
});

async function dispatch(t: TestContext) {
  const { store, box, folder } = workspace(t);
  const log = new ChatLog(store);
  const director = new ChatDirector(box, async () => ({ text: "", toolCalls: [
    { toolName: "sendMessage", toolCallId: "call_1", input: { actor: actor.name, text: "在这儿" } },
  ] }), log);
  send(folder, 4, team);
  director.poll(now);
  director.poll(now + 500);
  await Promise.resolve();
  director.poll(now + 1000);
  const [row] = log.view().rows;
  const call = () => log.view(row.id, row.sessionId).detail!.calls[0];
  assert.deepEqual(call().trace, [{ at: now + 1000, code: "web_submitted", slot: 4 }]);
  return { director, folder, call, row, log };
}

const receipt = { ...team, id: "sent_1", created_ms: now + 1234, kind: "sent", sender: actor.name,
  source: "director", reply_to: team.id, text: "在这儿" };

test("详情跨轮换按原角色、会话、频道和编号读取独立轨迹；只有原生回执可以确认", async t => {
  const { director, folder, call, row, log } = await dispatch(t);
  const prefix = `${now + 1000} main chat_2 party `;
  fs.writeFileSync(join(folder, "director-lua.log.1"), prefix + "lua_read 4\n" + prefix + "lua_matched 4\n");
  fs.writeFileSync(join(folder, "director-lua.log"), [
    `${now} other chat_2 party lua_party_changed 4`, `${now} main chat_2 whisper lua_expired 4`,
    `${now} main chat_21 party lua_invalid_text 4`, prefix + "lua_write_failed 9", prefix + "native_sent 1",
    prefix + "lua_untrusted 0", prefix + "lua_queued 4 私密正文", prefix + "lua_validated 4", prefix + "lua_queued 4",
    prefix + "lua_receipt 0", prefix + "lua_published 3", prefix + "lua_unavailable 0",
  ].join("\n"));
  fs.writeFileSync(join(folder, "director-native.log"), prefix + "native_queued 1\r\n" +
    `${now + 1234} main chat_2 party native_sent 0\n` + prefix + "native_failed 65\n");
  const other = join(folder, "../../乙/bot");
  fs.mkdirSync(other, { recursive: true });
  fs.writeFileSync(join(other, "director-native.log"), prefix + "native_full 64\n");
  const steps = call().trace!;
  assert.deepEqual(steps.map(e => e.code), ["web_submitted", "lua_read", "lua_matched", "lua_validated", "lua_queued",
    "native_queued", "native_sent", "lua_receipt", "lua_published"]);
  assert.equal(steps[6].depth, 0);
  assert.equal(steps[8].slot, 3);
  assert.equal(call().state, "submitted");
  assert.equal(log.view(row.id, "wrong").detail, undefined);
  assert.doesNotMatch(JSON.stringify(log.view(row.id)), /私密正文|lua_untrusted|director-lua|dev\/甲/);
  assert.doesNotMatch(JSON.stringify(log.view(undefined, row.sessionId)), /trace|native_sent|lua_queued|web_submitted/);
  send(folder, 3, receipt);
  director.poll(now + 1500);
  assert.equal(call().state, "sent");
  assert.deepEqual(call().trace, [...steps, { at: now + 1500, code: "web_confirmed", slot: 3 }]);
  assert.equal(log.view(row.id).detail!.sentCount, 1);
});

test("回执被过滤与确认超时分别留证；下线后仍可查本地记录，不重发、不把轨迹当回执", async t => {
  const { director, folder, call, row, log } = await dispatch(t);
  fs.writeFileSync(join(folder, "director-native.log"), `${now + 1234} main chat_2 party native_sent 2\n`);
  send(folder, 2, { ...receipt, created_ms: now + 1501 });
  send(folder, 3, { ...receipt, party_generation: 8 });
  send(folder, 5, { ...receipt, session_id: "other" });
  send(folder, 6, { ...receipt, reply_to: "other", sender: "无关" });
  director.poll(now + 1500);
  fs.unlinkSync(join(folder, "state.json"));
  fs.unlinkSync(join(folder, "director4.reply"));
  director.poll(now + 21000);
  assert.equal(call().state, "unconfirmed");
  assert.deepEqual(call().trace?.map(s => s.code), ["web_submitted", "native_sent", "web_future", "web_party", "web_identity", "web_timeout"]);
  assert.equal(log.view(row.id).detail!.sentCount, 0);
  assert.equal(log.view(undefined, row.sessionId).session!.messages.length, 1);
  assert.equal(fs.readdirSync(folder).some(name => name.endsWith(".reply")), false);
});

test("诊断文件过大、链接或缺失时保留其他证据，不能影响真实回执", async t => {
  const { director, folder, call } = await dispatch(t);
  const prefix = `${now + 1000} main chat_2 party `;
  fs.writeFileSync(join(folder, "director-lua.log"), prefix + "lua_receipt 0\n");
  fs.writeFileSync(join(folder, "secret"), prefix + "native_failed 0\n");
  fs.symlinkSync(join(folder, "secret"), join(folder, "director-native.log"));
  fs.writeFileSync(join(folder, "director-native.log.1"), prefix + "native_sent 2\n" + "x".repeat(140000));
  assert.equal(call().traceIncomplete, true);
  send(folder, 1, receipt);
  director.poll(now + 1500);
  assert.equal(call().state, "sent");
  assert.deepEqual(call().trace?.map(s => s.code), ["web_submitted", "lua_receipt", "web_confirmed"]);
});
