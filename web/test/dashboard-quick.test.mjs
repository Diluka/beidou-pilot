import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const endpoint = "/api/workbenches/dev/probe";
const quick = { runId: "run1", instanceId: "client1", characterId: 22, mapId: 100, hp: 0 };

async function dashboard(t, bot = { ready: true, reason: null }, targets = null) {
  const page = formFixture("dashboard");
  const requests = [];
  let current = quick;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    const request = init.body && JSON.parse(init.body);
    requests.push(request ? [url, request] : url);
    const body = {
      "/api/session": { authenticated: true, configured: true },
      "/api/workbenches": { workbenches: [{ id: "dev/probe", environment: "dev", name: "probe", running: true, containerId: "1" }] },
      [`${endpoint}/status`]: { quick: current, bot, targets },
      [`${endpoint}/actions`]: { job: { role: "dev/probe", action: request?.action, status: "succeeded" } },
      [`${endpoint}/quests`]: { quests: { available: [{ id: 123, name: "入门" }], accepted: [], incomplete: false } },
    }[url];
    return { ok: !!body, json: async () => body };
  });
  const click = (label) => nodes(page.render(), "button").find(({ props }) => props.children === label).props.onClick();
  page.render();
  t.after(page.mountEffect(0));
  await setImmediate();
  click("开发服");
  click("刷新列表");
  await setImmediate();
  click("刷新状态");
  await setImmediate();
  requests.length = 0;
  return { click, requests, render: page.render, update(next) { current = next; } };
}

test("LLM 日志从当前分区独立打开，不要求选中角色", async t => {
  const page = await dashboard(t);
  const link = () => nodes(page.render(), "a").find(node => node.props.className === "log-link").props;
  assert.equal(link().href, "/llm-logs/dev");
  assert.equal(link().target, "_blank");
  page.click("常驻服");
  assert.equal(link().href, "/llm-logs/live");
});

test("独立目标跨标签显示，切区后清除；命令输出默认收起", async t => {
  const targets = { characterId: 22, mapId: 100, options: [], skills: [], mobs: [], huntSupported: true,
    hunt: { requestId: "h", phase: "fight", attacks: 7, hits: 4, version: 2, count: 3, skillId: 0, targetId: 0 } };
  const page = await dashboard(t, { ready: true, reason: null }, targets);
  for (const tab of ["狩猎", "战斗", "补给", "移动"]) {
    page.click(tab);
    const view = page.render();
    const panel = nodes(view, "./goal-panel");
    assert.equal(panel.length, 1);
    assert.equal(panel[0].props.goal.progress.attacks, 7);
    const commands = nodes(view, "section").find(node => node.props.className === "panel command-panel");
    assert.equal(nodes(commands, "./goal-panel").length, 0);
    const terminal = nodes(view, "details").find(node => nodes(node, "summary").some(s => JSON.stringify(s).includes("命令与作业输出")));
    assert.equal(terminal.props.open, undefined);
    assert.equal(nodes(view, "./runtime-logs")[0].props.endpoint, endpoint);
  }
  page.click("常驻服");
  assert.equal(nodes(page.render(), "./goal-panel").length, 0);
});

test("创建入口只在工作台列表内，管理入口针对点击的角色", async t => {
  const page = await dashboard(t);
  const view = page.render();
  const list = nodes(view, "nav")[0];
  assert.equal(nodes(view, "./create-workbench").length, 1);
  assert.equal(nodes(list, "./create-workbench")[0].props.environment, "dev");
  nodes(list, "button").find(node => node.props["aria-label"] === "管理工作台 dev/probe").props.onClick();
  assert.equal(nodes(page.render(), "./workbench-maintenance")[0].props.role.id, "dev/probe");
});

test("任务选择只查询工作台，复核后提交选中的任务 ID", async (t) => {
  const page = await dashboard(t, { ready: false, reason: null });
  page.click("任务");
  const picker = formFixture("quest-picker");
  const render = () => picker.render(nodes(page.render(), "./quest-picker")[0].props);
  const click = (label) => nodes(render(), "button").find(({ props }) => props.children === label).props.onClick();
  click("读取任务列表");
  await setImmediate();
  nodes(render(), "select")[0].props.onChange({ target: { value: "123" } });
  click("执行所选任务");
  await setImmediate();
  assert.deepEqual(page.requests, [`${endpoint}/quests`, `${endpoint}/status`, [`${endpoint}/actions`, { action: "quest", questId: 123 }]]);
});

test("旧版主控或未知脚本占用时，快捷区仅保留停止并提示核对", async (t) => {
  const bot = { ready: false, reason: "legacy_bot_running" };
  const page = await dashboard(t, bot);
  for (const [reason, message] of [
    ["legacy_bot_running", /旧版机器人仍在运行/], ["unknown_script_running", /无法确认脚本占用/],
    ["native_script_ambiguous", /无法确认脚本占用/], ["native_scripts_invalid", /无法确认脚本占用/],
  ]) {
    bot.reason = reason;
    page.click("刷新状态");
    await setImmediate();
    const panel = nodes(page.render(), "section").find(({ props }) => props.className === "panel command-panel");
    assert.match(JSON.stringify(panel), message);
    assert.deepEqual(nodes(panel, "button").map(({ props }) => [props.children, props.disabled]), [["停止", false]]);
  }
});

test("主控在补给前失去就绪状态时不投递，仍允许查询任务", async (t) => {
  const bot = { ready: true, reason: null };
  const page = await dashboard(t, bot);
  page.click("补给");
  bot.ready = false;
  page.click("开始补给");
  await setImmediate();
  assert.deepEqual(page.requests, [`${endpoint}/status`]);
  assert.equal(nodes(page.render(), "button").find(({ props }) => props.children === "开始补给").props.disabled, true);
  page.click("任务");
  assert.equal(nodes(page.render(), "./quest-picker")[0].props.disabled, false);
});

test("复核发现运行、实例或角色变化以及失去读数时中止，刷新后才能发起新操作", async (t) => {
  const page = await dashboard(t);
  page.click("补给");
  for (const change of [{ runId: "run2" }, { instanceId: "client2" }, { characterId: 24 }, null]) {
    page.update(change && { ...quick, ...change });
    page.click("开始补给");
    await setImmediate();
    assert.deepEqual(page.requests.splice(0), [`${endpoint}/status`]);
    page.update(quick);
    page.click("刷新状态");
    await setImmediate();
    page.requests.length = 0;
  }
  page.click("开始补给");
  await setImmediate();
  assert.deepEqual(page.requests, [`${endpoint}/status`, [`${endpoint}/actions`, { action: "supply" }]]);
});

test("角色已恢复、队伍操作前换图或复核期间切换工作台时不提交旧选择", async (t) => {
  const page = await dashboard(t);
  page.click("复活");
  page.update({ ...quick, hp: 120 });
  nodes(page.render(), "button").find(({ props }) => props.children === "复活" && props.role !== "tab").props.onClick();
  await setImmediate();
  page.click("队伍");
  page.update({ ...quick, mapId: 102 });
  nodes(page.render(), "./party-panel")[0].props.run({ action: "party-leave", sceneGeneration: 1, partyGeneration: 2 });
  await setImmediate();
  page.click("补给");
  page.click("开始补给");
  page.click("常驻服");
  await setImmediate();
  assert.deepEqual(page.requests, Array(3).fill(`${endpoint}/status`));
});
