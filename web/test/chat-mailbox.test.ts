import assert from "node:assert/strict";
import fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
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
  assert.equal(box.reply({ ...message, actor: actors.find(a => !a.enabled)! }, "别处", now + 600), false);
  assert.equal(box.reply(message, "在这儿", now + 600), true);
  assert.equal(box.reply(message, "第二次", now + 700), false);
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
  assert.equal(box.reply(messages[0], "一起走吧", now + 700), true);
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
    assert.equal(box.reply(m, "不要发", now + 600), false);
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
  publish(folder, { ...state, map_id: 0, chat_actor: { ...actor, job: 231, channel: 20, map_name: "村庄", party_role: "member" } });
  const [known] = box.poll(now).actors;
  assert.deepEqual([known.mapId, known.mapName, known.channel], [0, "村庄", 20]);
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
  assert.equal(box.reply(message, "来了", now + 4100), true);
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
    assert.equal(box.reply(message, "来了", now + 600), false);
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
  assert.equal(box.reply(messages[0], "晚了", now + 20_000), false);
  send(folder, 4, { ...request, created_ms: now + 19_000 });
  assert.deepEqual(new ChatMailbox(store).poll(now + 20_000).messages, []);
  assert.deepEqual(box.poll(now + 21_000).actors, []);
});

test("槽位复用撤销旧消息；不覆盖待收回复，不写多行、危险前缀或超长文本", t => {
  const { box, folder } = workspace(t);
  send(folder, 3, { ...request, id: "previous" });
  const [delayed] = box.poll(now).messages;
  send(folder, 3, { ...request, id: "new" });
  assert.equal(box.reply(delayed, "迟到的回复", now), false);
  assert.equal(box.poll(now).messages[0].id, "new");
  send(folder, 1, request);
  const [original] = box.poll(now).messages;
  send(folder, 1, team);
  const [next] = box.poll(now).messages;
  assert.equal(box.reply(original, "旧私聊", now), false);
  fs.writeFileSync(join(folder, "director1.reply"), "previous");
  assert.equal(box.reply(next, "新队聊", now), false);
  assert.equal(fs.readFileSync(join(folder, "director1.reply"), "utf8"), "previous");
  for (const [i, text] of ["", "一\n二", "a\0b", " #stop", "@角色", "/命令", "!指令", "哈".repeat(61)].entries()) {
    send(folder, 2, { ...request, id: `unsafe_${i}` });
    assert.equal(box.reply(box.poll(now).messages[0], text, now), false);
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
  assert.equal(box.reply(message, "迟到的台词", now + 1000), false);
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
  assert.equal(box.reply(messages[0], "不要写入", now), false);
  assert.equal(fs.readFileSync(target, "utf8"), JSON.stringify(request));
  assert.throws(() => store.chat("live/甲"));
  assert.throws(() => store.chat("dev/../live/甲"));
  assert.throws(() => store.chat("dev/甲")!.deliver(9, "越界"));
});
