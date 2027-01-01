import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const endpoint = "/api/workbenches/dev/probe";
const quick = { runId: "run1", instanceId: "client1", characterId: 22, mapId: 100, hp: 0 };

async function dashboard(t, bot = { ready: true, reason: null }, targets = null, activity = null) {
  const page = formFixture("dashboard");
  const requests = [];
  let current = quick;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    const request = init.body && JSON.parse(init.body);
    requests.push(request ? [url, request] : url);
    const body = {
      "/api/session": { authenticated: true, configured: true },
      "/api/workbenches": { workbenches: [{ id: "dev/probe", environment: "dev", name: "probe", running: true, containerId: "1" }] },
      [`${endpoint}/status`]: { quick: current, bot: { ...bot }, targets },
      [`${endpoint}/status?activity=1`]: { quick: current, bot: { ...bot }, targets, activity },
      [`${endpoint}/actions`]: { job: { role: "dev/probe", action: request?.action, status: "succeeded" } },
      [`${endpoint}/quests`]: { quests: { available: [{ id: 123, name: "入门" }], accepted: [{ id: 456, name: "修炼" }], incomplete: false } },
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
  const activity = { kind: "hunt", phase: "fight", checkedAt: 100000, mapId: 100 };
  const page = await dashboard(t, { ready: true, reason: null }, targets, activity);
  for (const tab of ["狩猎", "战斗", "补给", "移动"]) {
    page.click(tab);
    const view = page.render();
    const panel = nodes(view, "./goal-panel");
    assert.equal(panel.length, 1);
    assert.deepEqual(panel[0].props.activity, activity);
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

test("任务列表只读查询一次，按名称和 ID 在本地筛选已接和可接任务", async (t) => {
  const page = await dashboard(t, { ready: false, reason: null });
  page.click("任务");
  const list = formFixture("quest-list");
  const render = () => list.render(nodes(page.render(), "./quest-list")[0].props);
  nodes(render(), "button")[0].props.onClick();
  await setImmediate();
  assert.deepEqual(nodes(render(), "strong").map(node => node.props.children), ["已接", "符合接取条件（静态核验）"]);
  for (const [value, items] of [["修炼", ["修炼（456）"]], ["123", ["入门（123）"]], ["无匹配", []]]) {
    nodes(render(), "input")[0].props.onChange({ target: { value } });
    assert.deepEqual(nodes(render(), "li").map(node => node.props.children.join("")), items);
  }
  assert.deepEqual(page.requests, [`${endpoint}/quests`]);
});

test("时空裂缝只在报名大厅发令，换图撤销旧选择，显示主控确认的关号", async t => {
  const bot = { ready: true, reason: null };
  const page = await dashboard(t, bot);
  page.click("队伍");
  const signup = () => nodes(page.render(), "button").find(node => node.props.children === "报名时空裂缝").props;
  assert.equal(signup().disabled, true);
  const lobby = { ...quick, hp: 100, mapId: 221024500 };
  for (const current of [quick, lobby]) {
    page.update(lobby);
    page.click("刷新状态");
    await setImmediate();
    page.requests.length = 0;
    assert.equal(signup().disabled, false);
    page.update(current);
    signup().onClick();
    await setImmediate();
    assert.deepEqual(page.requests.filter(Array.isArray), current === lobby
      ? [[`${endpoint}/actions`, { action: "bot", kind: "lpq" }]] : []);
  }
  bot.lpq = { level: 8 };
  page.update({ ...lobby, mapId: 922010800 });
  page.click("刷新状态");
  await setImmediate();
  assert.ok(nodes(page.render(), "p").some(node => Array.isArray(node.props.children) &&
    node.props.children.join("").includes("时空裂缝 · 第 8 关")));
});

test("无法确认脚本占用时，快捷区仅保留停止并提示核对", async (t) => {
  const bot = { ready: false, reason: null };
  const page = await dashboard(t, bot);
  for (const reason of ["unknown_script_running", "native_script_ambiguous", "native_scripts_invalid"]) {
    bot.reason = reason;
    page.click("刷新状态");
    await setImmediate();
    const panel = nodes(page.render(), "section").find(({ props }) => props.className === "panel command-panel");
    assert.match(JSON.stringify(panel), /无法确认脚本占用/);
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
  assert.equal(nodes(page.render(), "./quest-list")[0].props.disabled, false);
});

test("交接中可覆盖共享控制作业；无图只发地图目的地、跟随、补给和停止，启停仍互斥", async t => {
  const page = await dashboard(t, { ready: false, canReceive: true, reason: "map_unavailable" });
  page.update({ ...quick, hp: null, mapId: undefined, mapUnavailable: true });
  page.click("刷新状态");
  await setImmediate();
  page.requests.length = 0;
  const busy = action => nodes(page.render(), "./job-panel")[0].props.onBusy({ role: "dev/probe", action });
  busy("combat");
  const destination = nodes(page.render(), "./destination-form")[0].props;
  assert.equal(destination.disabled, false);
  assert.equal(destination.mapOnly, true);
  assert.match(JSON.stringify(page.render()), /排队不代表已执行/);
  destination.run("map", "42");
  await setImmediate();
  assert.deepEqual(page.requests, [[`${endpoint}/actions`, { action: "move", kind: "map", target: "42" }]]);
  page.click("战斗");
  assert.equal(nodes(page.render(), "./combat-form")[0].props.disabled, true);
  page.click("补给");
  const disabled = text => nodes(page.render(), "button").find(node => node.props.children === text).props.disabled;
  assert.equal(disabled("开始补给"), false);
  assert.equal(disabled("停止"), false);
  assert.equal(disabled("退出客户端"), true);
  busy("open");
  assert.equal(disabled("开始补给"), true);
  assert.equal(disabled("停止"), true);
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

test("抽奖禁用有原因，刷新可见同一角色本次运行的阻断回执，不沿用其他工作台或旧实例", async t => {
  const page = await dashboard(t);
  page.click("抽奖");
  const form = formFixture("gacha-form");
  const render = () => form.render(nodes(page.render(), "./gacha-form")[0].props);
  assert.equal(nodes(render(), "button")[0].props.disabled, true);
  assert.match(JSON.stringify(render()), /请先复活/);
  page.update({ ...quick, hp: 100 });
  page.click("刷新状态");
  await setImmediate();
  const { onGacha } = nodes(page.render(), "./job-panel")[0].props;
  const stop = { action: "gacha", role: "dev/probe", runId: quick.runId, status: "failed", errorCode: "window_blocked",
    finishedAt: "2027-01-01T04:35:49Z", resultMessage: "请先关闭窗口。" };
  onGacha(stop);
  assert.equal(nodes(render(), "button")[0].props.disabled, false);
  assert.match(JSON.stringify(render()), /alert.*抽奖已停止.*请先关闭窗口.*window_blocked/);
  for (const other of [{ runId: "older" }, { role: "live/probe" }]) {
    onGacha({ ...stop, ...other });
    assert.doesNotMatch(JSON.stringify(render()), /window_blocked/);
  }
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
