import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { currentGoal, parseMoveTargets } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

test("没有专项进度时，显示主控确认的活动、阶段、位置和查询时间", () => {
  const panel = formFixture("goal-panel");
  const view = (kind, phase, fields) => JSON.stringify(panel.render({ goal: null, ready: true,
    activity: { kind, phase, checkedAt: 100000, mapId: 0, ...fields } }));
  assert.match(view("idle", "idle", { mapName: "彩虹村", channel: 2 }), /更新于.*待命中.*彩虹村.*频道.*2/);
  assert.match(view("move", "travel"), /移动.*正在赶路.*地图 0/);
  assert.match(view("maintenance", "paused"), /角色维护.*已暂停/);
  assert.match(view("kpq", "starting"), /废都组队任务.*准备中/);
  assert.match(view("lpq", "active"), /时空裂缝组队任务.*进行中/);
  assert.match(view("dead", "wait"), /角色已死亡.*等待复活/);
  assert.match(view("busy", "blocked"), /操作受阻.*机器人事件/);
  const target = { id: 100100, name: "蓝蜗牛" };
  assert.match(view("hunt", "fight", { target }), /全图狩猎.*交战.*蓝蜗牛/);
  assert.doesNotMatch(view("hunt", "travel", { target }), /蓝蜗牛/);
  const unknown = JSON.stringify(panel.render({ ready: true, goal: null, activity: null }));
  assert.match(unknown, /活动未知/);
  assert.doesNotMatch(unknown, /待命|已停止/);
});

test("专项进度不覆盖实际活动；历史狩猎和待确认的请求单独展示", () => {
  const panel = formFixture("goal-panel");
  const activity = { kind: "maintenance", phase: "active", mapId: 3, checkedAt: 100000 };
  const view = (goal, props) => panel.render({ ready: true, goal, activity, ...props });
  const hunt = { request_id: "h", phase: "fight", skill_id: 0, target_id: 0, hits: 1, attacks: 3, version: 1, count: 2 };
  const progress = phase => currentGoal({ characterId: 22, mapId: 3 }, parseMoveTargets({
    character_id: 22, map_id: 3, platforms: [], hunt_supported: true, hunt: { ...hunt, phase } }));
  const active = JSON.stringify(view(progress("fight")));
  assert.match(active, /角色维护/);
  assert.doesNotMatch(active, /清理当前区域|请求攻击/);
  const history = view(progress("stopped"));
  assert.match(JSON.stringify(history), /角色维护.*上次目标.*狩猎已停止/);
  assert.equal(nodes(history, "details")[0].props.open, undefined);
  assert.match(JSON.stringify(view({ kind: "pending" })), /角色维护.*已受理.*尚未读到进展/);
  const pending = JSON.stringify(view({ kind: "pending" }, { activity: { ...activity, kind: "hunt", phase: "fight",
    target: { id: 100100, name: "蓝蜗牛" } } }));
  assert.match(pending, /狩猎请求已受理.*地图 3/);
  assert.doesNotMatch(pending, /蓝蜗牛|交战|攻击/);
  for (const props of [{ stale: true }, { ready: false, reason: "state_stale" }]) {
    assert.doesNotMatch(JSON.stringify(view(progress("stopped"), props)), /上次目标|角色维护|地图 3|更新于/);
  }
});

test("当前战斗与跟随优先于历史狩猎；采样失效时隐藏目标和计数", () => {
  const panel = formFixture("goal-panel");
  const quick = { characterId: 22, mapId: 1 };
  const combat = { request_id: "fight", phase: "engaged", skill_id: 4001344, target_id: 7, attacks: 6, hits: 3 };
  const scene = { map_id: 1, character_id: 22, platforms: [], hunt_supported: true,
    skills: [{ id: 4001344, name: "双飞斩", level: 10 }], mobs: [{ object_id: 7, label: "蓝蜗牛" }],
    hunt: { ...combat, request_id: "last", phase: "stopped", count: 0, version: 4 } };
  const view = (changes, props) => JSON.stringify(panel.render({ ready: true,
    goal: currentGoal(quick, parseMoveTargets({ ...scene, ...changes })), ...props }));
  assert.match(view({ combat }), /当前活动.*正在攻击.*双飞斩.*蓝蜗牛.*请求攻击 6 次.*掉血 3 次/);
  const follow = { target: "Aurora", phase: "crossing", map_id: 1, goal: 100000000 };
  assert.match(view({ follow }), /跨图跟随.*Aurora.*目标地图 100000000/);
  assert.match(view({ follow: { ...follow, phase: "planning" } }), /规划跨图路线.*Aurora/);
  assert.match(view({ follow: { ...follow, phase: "confirming" } }), /重新确认队友位置.*Aurora/);
  assert.match(view({ follow: { ...follow, phase: "teleport" } }), /使用超级传送.*目标地图 100000000/);
  assert.match(view({ follow: { ...follow, phase: "scroll" } }), /使用回城卷.*目标地图 100000000/);
  assert.doesNotMatch(view({ follow }), /狩猎已停止/);
  assert.doesNotMatch(view({ follow: { ...follow, phase: "stopped" } }), /Aurora/);
  assert.doesNotMatch(view({ follow: { ...follow, map_id: 2 } }), /Aurora/);
  for (const props of [{ stale: true }, { ready: false }]) {
    assert.doesNotMatch(view({ combat }, props), /正在攻击|蓝蜗牛|请求攻击/);
  }
  assert.doesNotMatch(view({ combat, character_id: 99 }), /正在攻击|蓝蜗牛/);
});

test("运行日志仅在展开时读取，折叠时不受作业更新影响", async t => {
  const logs = formFixture("runtime-logs");
  const endpoint = "/api/workbenches/dev/probe";
  const render = finishedAt => logs.render({ endpoint, finishedAt });
  const fetch = t.mock.method(globalThis, "fetch", async url => ({ ok: true, text: async () => url }));
  const toggle = open => render().props.onToggle({ currentTarget: { open } });
  assert.equal(render().type, "details");
  assert.equal(render().props.open, undefined);
  logs.mountEffect();
  assert.equal(fetch.mock.callCount(), 0);
  toggle(true);
  render();
  const cleanup = logs.mountEffect();
  await setImmediate();
  assert.match(nodes(render(), "pre")[0].props.children, /source=container/);
  cleanup();
  nodes(render(), "button").find(node => node.props.children === "机器人事件").props.onClick();
  render();
  const close = logs.mountEffect();
  await setImmediate();
  assert.match(nodes(render(), "pre")[0].props.children, /source=bot/);
  toggle(false);
  close();
  assert.equal(nodes(render("finished"), "pre").length, 0);
  logs.mountEffect();
  assert.equal(fetch.mock.callCount(), 2);
});
