import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const role = "dev/alpha";
const endpoint = `/api/workbenches/${role}`;
const agent = { role, source: "agent", action: "hunt", label: "狩猎", createdAt: "2026-01-02T03:04:00Z",
  id: "agent-id", status: "accepted", canCancel: true, resultMessage: "已收到狩猎请求" };
const web = { ...agent, id: "web-id", source: "web", action: "move", status: "unknown", canCancel: false, resultMessage: "结果未确认" };
const button = (tree, label) => nodes(tree, "button").find(node => node.props.children === label)?.props;
const text = node => Array.isArray(node) ? node.map(text).join("") : node?.props ? text(node.props.children) : String(node ?? "");

function panel(props) {
  let tick;
  const view = formFixture("job-panel", { setTimeout(fn) { tick = fn; }, clearTimeout() { tick = undefined; } });
  return { render: () => view.render(props), mount: view.mountEffect, poll: () => tick() };
}

test("共享作业按接口顺序呈现，按需读取输出，取消后重查原作业，不用停止回执替代", async t => {
  const calls = [];
  let rows = [agent, web, { ...web, role: "live/alpha", id: "private" }];
  const page = panel({ role, endpoint, onBusy() {}, async request(url, init) {
    calls.push([url, init?.method]);
    if (url === `${endpoint}/jobs`) return { jobs: rows };
    if (url === "/api/jobs/agent-id") return { job: { ...agent, output: "狩猎日志" } };
    return { job: { ...web, id: "stop-id", status: "succeeded", resultMessage: "停止已提交" } };
  } });
  page.render();
  const cleanup = page.mount(0);
  await setImmediate();
  const articles = nodes(page.render(), "article");
  assert.equal(articles.length, 2);
  assert.match(text(articles[0]), /Agent · MCP.*hunt.*已受理.*agent-id.*已收到狩猎请求/);
  assert.match(text(articles[1]), /Web.*move.*结果未知.*web-id.*不可取消/);
  assert.equal(calls.length, 1);
  button(articles[0], "查看输出").onClick();
  page.render();
  t.after(page.mount(1));
  await setImmediate();
  assert.equal(text(nodes(page.render(), "pre")), "狩猎日志");
  button(page.render(), "取消作业").onClick();
  cleanup();
  page.render();
  const pending = page.mount(0);
  await setImmediate();
  assert.deepEqual(calls.at(-1), ["/api/jobs/agent-id/cancel", "POST"]);
  assert.match(text(page.render()), /stop-id.*停止已提交.*agent-id/);
  rows = [{ ...agent, status: "superseded", canCancel: false }];
  pending();
  t.after(page.mount(0));
  await setImmediate();
  assert.match(text(page.render()), /已被替代.*agent-id/);
  assert.equal(button(page.render(), "取消作业"), undefined);
});

test("阻断日志只列本角色的失败、未知及部分完成，并直接显示原因、时间和请求号", async t => {
  const draw = { ...web, id: "draw", action: "gacha", status: "failed", finishedAt: "2027-01-01T04:35:49Z",
    errorCode: "window_blocked", resultMessage: "请先关闭游戏窗口。", requestId: "c".repeat(32) };
  let latest;
  const page = panel({ role, endpoint, onBusy() {}, onGacha(row) { latest = row; }, async request() {
    return { jobs: [{ ...draw, role: "live/alpha", id: "other" }, agent, draw, web,
      { ...web, id: "partial", status: "partial" }, { ...web, id: "done", status: "succeeded" }] };
  } });
  page.render();
  t.after(page.mount(0));
  await setImmediate();
  assert.equal(latest.id, draw.id);
  nodes(page.render(), "button").find(node => text(node) === "阻断日志（3）").props.onClick();
  const rows = nodes(page.render(), "article");
  assert.equal(rows.length, 3);
  assert.match(text(rows[0]), /请先关闭游戏窗口.*window_blocked.*cccc/);
  assert.equal(nodes(rows[0], "time").at(-1).props.dateTime, draw.finishedAt);
  assert.doesNotMatch(text(rows), /agent-id|other|done/);
  button(page.render(), "全部作业").onClick();
  assert.equal(nodes(page.render(), "article").length, 5);
});

test("控制台轮询发现 Agent 忙碌，切换角色后迟到的旧列表不能恢复忙碌或输出", async t => {
  const page = formFixture("dashboard");
  const workbenches = ["alpha", "beta"].map(name => ({ id: `dev/${name}`, environment: "dev", name, running: false }));
  let rows = [];
  t.mock.method(globalThis, "fetch", async url => ({ ok: true, json: async () => {
    if (url === "/api/session") return { authenticated: true, configured: true };
    if (url === "/api/workbenches") return { workbenches };
    if (url === `${endpoint}/jobs`) return { jobs: await rows };
    return { jobs: [] };
  } }));
  page.render();
  t.after(page.mountEffect(0));
  await setImmediate();
  button(page.render(), "开发服").onClick();
  button(page.render(), "刷新列表").onClick();
  await setImmediate();
  const props = () => nodes(page.render(), "./job-panel")[0].props;
  assert.equal(props().role, role);
  const first = panel(props());
  first.render();
  const cleanup = first.mount(0);
  await setImmediate();
  assert.equal(button(page.render(), "发送").disabled, false);
  rows = [{ ...agent, status: "running" }];
  await first.poll();
  assert.equal(button(page.render(), "发送").disabled, true);
  assert.match(text(first.render()), /agent-id/);
  const delayed = Promise.withResolvers();
  rows = delayed.promise;
  const oldPoll = first.poll();
  nodes(page.render(), "button").find(node => node.props.className === "role" && text(node).includes("beta")).props.onClick();
  cleanup();
  assert.equal(props().endpoint, "/api/workbenches/dev/beta");
  const second = panel(props());
  second.render();
  t.after(second.mount(0));
  await setImmediate();
  delayed.resolve([{ ...agent, status: "running" }]);
  await oldPoll;
  assert.equal(button(page.render(), "发送").disabled, false);
  assert.doesNotMatch(text(second.render()), /agent-id/);
});

test("本页新作业优先于迟到的共享列表；目标变更时保留服务端拒绝原因", async t => {
  const delayed = Promise.withResolvers();
  const busy = [];
  let response = delayed.promise;
  const props = { role, endpoint, onBusy: value => busy.push(value), async request(url) {
    if (url === `${endpoint}/jobs`) return response;
    throw new Error("目标已变化，不能取消。");
  } };
  const page = panel(props);
  page.render();
  const cleanup = page.mount(0);
  cleanup();
  props.localId = web.id;
  props.localStatus = "running";
  response = { jobs: [{ ...web, status: "running", canCancel: true }] };
  page.render();
  t.after(page.mount(0));
  await setImmediate();
  delayed.resolve({ jobs: [{ ...agent, status: "running" }] });
  await setImmediate();
  assert.deepEqual(busy, [null]);
  assert.doesNotMatch(text(page.render()), /agent-id/);
  button(page.render(), "取消作业").onClick();
  await setImmediate();
  assert.match(text(page.render()), /目标已变化，不能取消。.*执行中.*web-id/);
});
