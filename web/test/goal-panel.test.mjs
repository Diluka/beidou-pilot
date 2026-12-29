import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { currentGoal, parseMoveTargets } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

test("当前战斗与跟随优先于历史狩猎；采样失效时隐藏目标和计数", () => {
  const panel = formFixture("goal-panel");
  const quick = { characterId: 22, mapId: 1 };
  const combat = { request_id: "fight", phase: "engaged", skill_id: 4001344, target_id: 7, attacks: 6, hits: 3 };
  const scene = { map_id: 1, character_id: 22, platforms: [], hunt_supported: true,
    skills: [{ id: 4001344, name: "双飞斩", level: 10 }], mobs: [{ object_id: 7, label: "蓝蜗牛" }],
    hunt: { ...combat, request_id: "last", phase: "stopped", count: 0, version: 4 } };
  const view = (changes, props) => JSON.stringify(panel.render({ ready: true,
    goal: currentGoal(quick, parseMoveTargets({ ...scene, ...changes })), ...props }));
  assert.match(view({ combat }), /当前目标.*正在攻击.*双飞斩.*蓝蜗牛.*请求攻击 6 次.*掉血 3 次/);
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
