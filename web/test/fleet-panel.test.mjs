import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const group = {
  partyId: 17, mapId: 100, phase: "steady", reason: null, generation: 2, renewals: 4, durationMs: 12000,
  candidates: ["dev/秋叶", "dev/星星"], waiting: ["dev/星星"], retryInMs: null,
};
const fleet = {
  environment: "dev", service: "online", owner: "web", ageMs: 120, validForMs: 2100,
  error: null, partyNames: { 17: "星星" }, groups: [group], bots: group.candidates.map((id, i) => ({
    id, characterId: i + 1, partyId: 17, mapId: 100, ageMs: 300, reason: null, result: "active", leaseMs: 3500,
    band: { x_min: i ? 0 : -500, x_max: i ? 500 : 0, x_max_inclusive: !!i, assist_px: 20 },
  })),
};

function text(node) {
  if (Array.isArray(node)) return node.map(text).join("");
  if (typeof node === "string" || typeof node === "number") return String(node);
  return node?.props ? text(node.props.children) : "";
}

async function panel(t, initial = fleet) {
  let current = initial, now = 0, delay = 0;
  const timers = new Map();
  const requests = [];
  t.mock.method(Date, "now", () => now);
  t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push({ url, ...options });
    if (current === "pending") return new Promise((_, reject) => {
      options.signal.addEventListener("abort", () => reject(options.signal.reason));
    });
    const generatedAt = now;
    now += delay;
    return { ok: !!current, json: async () => ({ ok: !!current, fleet: current, generatedAt, serverAt: generatedAt, version: 0 }) };
  });
  const fixture = formFixture("fleet-panel", {
    setTimeout(callback, ms) { timers.set(callback, now + ms); return callback; },
    clearTimeout(callback) { timers.delete(callback); },
  });
  const render = (props) => fixture.render({ environment: "dev", roles: [], selectedId: "", ...props });
  render();
  const cleanup = fixture.mountEffect();
  t.after(cleanup);
  await setImmediate();
  return {
    render, requests, cleanup, timers,
    async advance(ms, next = current, latency = 0) {
      current = next;
      delay = latency;
      now += ms;
      for (const [callback, due] of timers) {
        if (due > now) continue;
        timers.delete(callback);
        callback();
      }
      await setImmediate();
    },
  };
}

test("无需选中工作台也能查看各队同图候选、已确认的主区边界、补位、续租和等待者", async (t) => {
  const page = await panel(t, { ...fleet, groups: [group, {
    ...group, mapId: 101, candidates: ["dev/月亮"], waiting: [], phase: "standby", reason: "member_count", generation: null,
  }] });
  const view = page.render();
  assert.equal(page.requests[0].url, "/api/fleet/dev");
  assert.equal(page.requests[0].method ?? "GET", "GET");
  assert.equal(page.requests[0].cache, "no-store");
  assert.deepEqual(nodes(view, "button").map(text), ["星星"]);
  assert.match(text(nodes(view, "summary")[0]), /开发服.*心跳正常.*运行方：Web.*1 \/ 2 组稳定协同/);
  const [left, right] = nodes(view, "section").map(text);
  assert.match(left, /队伍 #17 · 地图 100.*稳定协同.*续租 4 次/);
  const rows = nodes(view, "li");
  assert.doesNotMatch(text(rows[0]), /等待回执/);
  assert.match(text(rows[1]), /星星.*等待回执/);
  assert.match(left, /秋叶.*主区 \[-500, 0\).*补位 20 px.*星星.*主区 \[0, 500\]/);
  assert.match(right, /地图 101.*待命.*需 2–6 名候选.*月亮/);
  const selected = nodes(page.render({ selectedId: "dev/星星" }), "li").filter((li) => li.props["aria-current"]);
  assert.equal(selected.length, 1);
  assert.match(text(selected), /星星 · 当前/);
});

test("按队号切页，刷新和换队长保留手选，切角色时定位到新角色的队伍", async t => {
  const second = { ...group, partyId: 18, candidates: ["dev/春雨"], phase: "standby", reason: "member_count" };
  const current = { ...fleet, partyNames: { 17: "星星", 18: "春雨" }, groups: [group, second], bots: [
    ...fleet.bots, { id: "dev/春雨", partyId: 18 }, { id: "dev/冬雪", partyId: 18, reason: "disabled" },
    { id: "dev/孤舟", partyId: null, reason: "not_joined" }, { id: "dev/旧角色", partyId: null, reason: "observation_stale" },
  ] };
  const page = await panel(t, current);
  const render = (selectedId = "dev/冬雪") => page.render({ selectedId });
  const tabs = view => nodes(view, "button").filter(node => node.props.role === "tab");
  const selected = view => tabs(view).filter(node => node.props["aria-selected"]).map(text);
  const body = view => text(nodes(view, "div").find(node => node.props.role === "tabpanel"));
  const view = render();
  assert.deepEqual(tabs(view).map(text), ["星星", "春雨", "未分组"]);
  assert.deepEqual(selected(view), ["春雨"]);
  assert.match(body(view), /队伍 #18.*春雨.*未参与.*冬雪 · 当前.*已关闭自动协同/);
  assert.doesNotMatch(body(view), /秋叶|孤舟|旧角色/);
  assert.doesNotMatch(text(nodes(view, "summary")[0]), /稳定协同/);
  tabs(view)[0].props.onClick();
  assert.deepEqual(selected(render()), ["星星"]);
  await page.advance(1000, { ...current, groups: [second, group], partyNames: { 17: "秋叶" } });
  assert.deepEqual(selected(render()), ["秋叶"]);
  assert.match(body(render()), /队伍 #17.*秋叶.*星星/);
  assert.doesNotMatch(body(render()), /春雨|冬雪|孤舟|旧角色/);
  assert.deepEqual(selected(render("dev/春雨")), ["队伍 #18"]);
  tabs(render())[2].props.onClick();
  assert.match(body(render()), /孤舟未组队.*其他工作台.*旧角色/);
  assert.doesNotMatch(body(render()), /秋叶|星星|春雨|冬雪/);
  assert.deepEqual(selected(page.render({ selectedId: "dev/孤舟", roles: [{ id: "dev/孤舟", running: true }] })), ["未分组"]);
  await page.advance(1000, fleet);
  assert.deepEqual(selected(render("dev/秋叶")), ["星星"]);
  assert.equal(page.requests.length, 3);
});

test("没有狩猎候选时仍按队伍展示，手选的队伍消失后不留下空页", async t => {
  const current = { ...fleet, groups: [], bots: [
    { id: "dev/星星", partyId: 17, reason: "not_hunting" }, { id: "dev/春雨", partyId: 19, reason: "paused" },
  ] };
  const page = await panel(t, current);
  const view = page.render();
  assert.deepEqual(nodes(view, "button").map(text), ["星星", "队伍 #19"]);
  assert.match(text(nodes(view, "summary")[0]), /本队未参与协同/);
  assert.match(text(nodes(view, "li")), /星星未执行狩猎/);
  nodes(view, "button")[1].props.onClick();
  assert.equal(text(nodes(page.render(), "li")), "春雨已暂停");
  await page.advance(1000, fleet);
  assert.match(text(nodes(page.render(), "li")), /秋叶.*星星/);
  await page.advance(1000, current);
  assert.equal(text(nodes(page.render(), "li")), "星星未执行狩猎");
});

test("确认建议不显示到位或补位，等宽和平台均标作建议", async t => {
  const page = await panel(t, { ...fleet, bots: [
    { ...fleet.bots[0], advisory: true },
    { ...fleet.bots[1], advisory: true, band: null, platform: { platforms: "1:20:90", terrain_version: "t1-11223344" } },
  ] });
  const members = text(nodes(page.render(), "li"));
  assert.match(members, /秋叶.*已确认建议.*建议区 \[-500, 0\).*星星.*已确认建议.*建议平台 1:20:90/);
  assert.doesNotMatch(members, /已到位|补位|主区|责任平台/);
});

test("运行中、当前和未参与的角色直接显示原因，其他过期角色收起", async (t) => {
  const page = await panel(t, { ...fleet, groups: [], owner: "cli", bots: [
    { id: "dev/新手", reason: "not_joined" }, { id: "dev/小雪", reason: "observation_stale" },
    { id: "dev/秋叶", reason: "observation_stale" }, { id: "dev/旧角色", reason: "observation_stale" },
  ] });
  const roles = ["小雪", "无状态"].map((name) => ({ id: `dev/${name}`, running: true }));
  const view = page.render({ roles, selectedId: "dev/秋叶" });
  assert.match(text(nodes(view, "summary")[0]), /心跳正常.*运行方：CLI.*暂无协同组/);
  const visible = text(nodes(view, "section"));
  assert.match(visible, /新手未组队/);
  assert.match(visible, /小雪机器人状态缺失或过期/);
  assert.match(visible, /秋叶 · 当前机器人状态缺失或过期/);
  assert.match(visible, /无状态未收到机器人状态/);
  assert.doesNotMatch(visible, /旧角色/);
  const other = nodes(view, "details")[1];
  assert.ok(!other.props.open);
  assert.match(text(other), /旧角色/);
});

test("仅把订阅中的战术交给同队同图，失去心跳即撤下控件和责任平台", async t => {
  const team = { partyId: 17, mapId: 100, policy: "auto", partyRef: "t1" };
  const current = { ...fleet, tactics: [team], groups: [group,
    { ...group, mapId: 101, candidates: [] }, { ...group, partyId: 18, candidates: [] }],
    bots: [{ ...fleet.bots[0], band: null, platform: { platforms: "1:-70:100", terrain_version: "t1-12345678" } }],
  };
  const page = await panel(t, current);
  const view = page.render();
  const sections = nodes(view, "section");
  const [tactics] = nodes(view, "./tactics-panel");
  assert.deepEqual(sections.map(s => nodes(s, "./tactics-panel").length), [1, 0]);
  assert.deepEqual(tactics.props.team, team);
  assert.equal(tactics.props.bots.get("dev/秋叶").platform.platforms, "1:-70:100");
  assert.match(text(view), /秋叶.*已到位.*责任平台.*1:-70:100/);
  nodes(view, "button")[1].props.onClick();
  assert.equal(nodes(page.render(), "./tactics-panel").length, 0);
  assert.doesNotMatch(text(page.render()), /责任平台|已到位/);
  nodes(view, "button")[0].props.onClick();
  await page.advance(1000, { ...current, service: "stale", validForMs: 0 });
  assert.equal(nodes(page.render(), "./tactics-panel").length, 0);
  assert.doesNotMatch(text(page.render()), /责任平台|已到位/);
});

test("接管、入区、退避与未启动时的候选均不算稳定协同", async (t) => {
  const page = await panel(t, { ...fleet, groups: [{ ...group, phase: "attaching" }],
    bots: fleet.bots.map((bot) => ({ ...bot, result: "hold", band: null })) });
  assert.match(text(page.render()), /等待放键.*已放键/);
  assert.doesNotMatch(text(page.render()), /主区|稳定协同/);
  await page.advance(1000, { ...fleet, groups: [{ ...group, phase: "positioning" }],
    bots: fleet.bots.map((bot) => ({ ...bot, result: "positioning" })) });
  assert.match(text(page.render()), /正在入区.*入区中.*主区/);
  assert.doesNotMatch(text(page.render()), /稳定协同/);
  await page.advance(1000, { ...fleet, groups: [{ ...group, phase: "standby", reason: "backoff", retryInMs: 2500 }] });
  assert.match(text(page.render()), /失败后等待重试.*2\.5 秒后重试/);
  assert.doesNotMatch(text(page.render()), /主区|稳定协同/);
  await page.advance(1000, { ...fleet, service: "absent", owner: null, ageMs: null, validForMs: 0 });
  assert.match(text(page.render()), /暂无心跳.*仅候选.*秋叶/);
  assert.doesNotMatch(text(page.render()), /主区|稳定协同|续租/);
});

test("失去心跳、状态未知、请求失败或切换分区时撤下稳定结论和旧主区", async (t) => {
  const page = await panel(t);
  assert.doesNotMatch(text(page.render({ environment: "live" })), /稳定协同|主区|秋叶/);
  for (const [next, expected] of [
    [{ ...fleet, service: "stale", validForMs: 0 }, /心跳过期.*仅候选/],
    [{ ...fleet, groups: [{ ...group, phase: "unknown", reason: "lease_expired" }] }, /协同状态未知.*租期已失效/],
    [{ ...fleet, environment: "live" }, /读取失败/],
    [null, /读取失败/],
  ]) {
    await page.advance(1000, next);
    assert.match(text(page.render()), expected);
    assert.doesNotMatch(text(page.render()), /稳定协同|主区|已到位|补位/);
    await page.advance(1000, fleet);
    assert.match(text(page.render()), /稳定协同/);
  }
});

test("续租等待和临时过期不卸载成员及预演，过期立即撤回确认，切区不沿用", async t => {
  const team = { partyId: 17, mapId: 100, partyRef: "t1" };
  const current = { ...fleet, tactics: [team] };
  const page = await panel(t, current);
  const slots = view => nodes(view, "li").map(row => nodes(row, "span").map(slot => slot.props.className));
  const before = slots(page.render());
  await page.advance(1000, { ...current, groups: [{ ...group, waiting: [] }] });
  assert.deepEqual(slots(page.render()), before);
  assert.doesNotMatch(text(page.render()), /等待回执/);
  await page.advance(1000, "pending");
  await page.advance(1100);
  const expired = page.render();
  assert.deepEqual(slots(expired), before);
  assert.equal(nodes(expired, "./tactics-panel")[0].props.expired, true);
  assert.match(text(expired), /状态已过期.*秋叶/);
  assert.doesNotMatch(text(expired), /稳定协同|已到位|主区|租期剩余|心跳正常/);
  assert.doesNotMatch(text(page.render({ environment: "live" })), /秋叶/);
});

test("扣除传输耗时，后续请求阻塞期间也按期失效，超时中断并重试", async (t) => {
  const page = await panel(t);
  await page.advance(1000, fleet, 400);
  await page.advance(1000, "pending");
  assert.match(text(page.render()), /稳定协同/);
  await page.advance(700);
  assert.match(text(page.render()), /状态已过期/);
  assert.doesNotMatch(text(page.render()), /稳定协同|主区/);
  await page.advance(2300);
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.match(text(page.render()), /读取超时/);
  await page.advance(1000, fleet, fleet.validForMs);
  assert.match(text(page.render()), /状态已过期/);
  await page.advance(1000, fleet);
  assert.match(text(page.render()), /稳定协同/);
  await page.advance(1000, "pending");
  page.cleanup();
  await setImmediate();
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.equal(page.timers.size, 0);
});
