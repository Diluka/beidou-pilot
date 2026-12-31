import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const metric = (value, coveredMs = 0, perMinute = null) => ({ value, coveredMs, perMinute });
const totals = {
  attempts: 10, effective: 5, empty: 2, allMiss: 3, unknown: 0, hits: 5, misses: 3, unknownSegments: 0,
  damage: 1000, dph: 200, hitRate: 0.625, effectiveRate: 0.5,
};
const run = {
  id: "a", characterId: 23, mapId: 100, job: 300, level: 17, weapon: 1452000, skills: [3001005],
  startMs: 12000, lastMs: 112000, durationMs: 100000, samples: 80, coveredMs: 95000, gapMs: 5000, gaps: 1,
  status: "recent", endReason: null, partial: false, lastPhase: "travel", lastMode: "coordinated",
  combat: { ...totals, coveredMs: 10000, dps: 100, skills: [{ ...totals, skillId: 0 }] },
  phases: { fight: 50000, travel: 35000, wait: 10000, paused: 0, unknown: 0 },
  modes: {
    solo: { durationMs: 60000, exp: metric(120, 60000, 120) }, party: { durationMs: 20000, exp: metric(20, 20000) },
    coordinated: { durationMs: 15000, exp: metric(10, 10000) }, unknown: { durationMs: 0, exp: metric(null) },
  },
  exp: metric(150, 90000, 100), mesos: metric(-42, 95000), rewards: metric(3, 95000), rewardExp: metric(36, 95000),
  attacks: metric(32, 78000), ammo: metric(0, 95000), potions: metric(null), ropeMs: 6000, mobSamples: 4,
  platforms: [
    { id: 21, left: -60, right: 10, y: 50, dwellMs: 50000, avgVisible: 3, spawns: 2 },
    { id: 34, left: 0, right: 50, y: 100, dwellMs: 25000, avgVisible: null, spawns: 1 },
  ],
  monsters: [{ templateId: 111, avgVisible: 2.5, peak: 4 }],
  transfers: [{ from: 21, to: 34, count: 3, elapsedMs: 4500 }],
  track: [-60, -30, 0, 5].map((x, i) => ({ x, y: 55, elapsedMs: i * 1000, breakBefore: i === 2 })),
  trend: [0, 5, null, 140, 150].map((exp, i) => ({ elapsedMs: i * 25000, exp })),
};
const role = "dev/小 雪#1", other = "dev/乙";
const second = { ...run, characterId: 47, combat: { ...run.combat, damage: 1500, dps: 150, dph: 300 } };
const data = {
  generatedAt: 112000, expected: 2, team: "party", round: "a",
  teams: [{ id: "party", label: "队伍 1" }, { id: "solo", label: "单人" }],
  rounds: [run, { ...run, id: "b", status: "ended" }],
  members: [
    { role: other, name: "乙", full: { ...second, exp: metric(360) } },
    { role, name: "小 雪#1", full: run },
  ],
  summary: {
    complete: true, observed: 2, damage: 2500, dps: 250, coveredMs: 10000, expPerMinute: null,
    members: [{ role, share: 0.4, report: run }, { role: other, share: 0.6, report: second }],
  },
};

function text(node) {
  if (Array.isArray(node)) return node.map(text).join("");
  if (typeof node === "string" || typeof node === "number") return String(node);
  return node?.props ? text(node.props.children) : "";
}

async function panel(t, initial = data) {
  let current = initial;
  const requests = [], timers = new Map();
  const document = new EventTarget();
  const fixture = formFixture("hunt-analysis", {
    document,
    setTimeout(callback, ms) { timers.set(callback, ms); return callback; },
    clearTimeout(callback) { timers.delete(callback); },
  });
  t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push({ url, ...options });
    if (current === "pending") return new Promise((_, reject) => {
      options.signal.addEventListener("abort", () => reject(options.signal.reason));
    });
    return { ok: !!current, status: current ? 200 : 404, json: async () => current ?? { error: { message: "时段已过期" } } };
  });
  const render = () => fixture.render({ environment: "dev", initialRole: role });
  render();
  let cleanup = fixture.mountEffect();
  t.after(() => cleanup());
  await setImmediate();
  return {
    render, requests, timers, document,
    members: () => nodes(render(), "button").filter(n => n.props["aria-controls"] === "hunt-detail"),
    async change(index, value, next = data) {
      nodes(render(), "select")[index].props.onChange({ target: { value } });
      cleanup();
      current = next;
      render();
      cleanup = fixture.mountEffect();
      await setImmediate();
    },
    async advance(next) {
      current = next;
      const [callback] = timers.keys();
      timers.delete(callback);
      callback();
      await setImmediate();
    },
    close() { cleanup(); },
  };
}

test("工作台另开分析页：带上当前角色，切区后不沿用旧角色", async t => {
  const page = formFixture("dashboard");
  t.mock.method(globalThis, "fetch", async url => ({ ok: true, json: async () => url === "/api/session"
    ? { authenticated: true, configured: true }
    : { workbenches: [{ id: role, name: "小 雪#1", environment: "dev", running: false }] } }));
  page.render();
  t.after(page.mountEffect(0));
  await setImmediate();
  const click = label => nodes(page.render(), "button").find(n => text(n) === label).props.onClick();
  const link = () => nodes(page.render(), "a").find(n => text(n).includes("狩猎分析")).props;
  click("开发服");
  click("刷新列表");
  await setImmediate();
  assert.equal(link().href, `/hunts/dev?role=${encodeURIComponent(role)}`);
  assert.equal(link().target, "_blank");
  click("常驻服");
  assert.equal(link().href, "/hunts/live");
});

test("按角色定位，按身份对齐同窗成员，点人和切整轮都不重新请求或改变上表", async t => {
  const page = await panel(t);
  const request = page.requests[0];
  assert.equal(request.url, "/api/fleet/dev/hunts?role=dev%2F%E5%B0%8F+%E9%9B%AA%231");
  assert.equal(request.method ?? "GET", "GET");
  assert.equal(request.cache, "no-store");
  assert.match(text(page.render()), /全队显示伤害2,500全队 DPS250.*覆盖 2 \/ 2 人10 秒/);
  const [b, a] = page.members();
  assert.equal(a.props["aria-pressed"], true);
  assert.match(text(a), /1,000.*40%.*DPS100DPH200.*50%.*62.5%/);
  assert.equal(nodes(a, "i").at(-1).props.style.width, "40%");
  assert.equal(nodes(b, "i").at(-1).props.style.width, "60%");
  assert.match(text(page.render()), /实际出手 · 10 次.*有效 5 \/ 10 次.*打空 2 次.*全 MISS 3 次.*命中 5 \/ 8 段.*普通攻击/);
  b.props.onClick();
  assert.match(text(page.render()), /乙 · 对比时段详情.*角色 #47.*角色经验增量150/);
  nodes(page.render(), "button").find(n => text(n) === "个人整轮").props.onClick();
  assert.match(text(page.render()), /全队显示伤害2,500.*乙 · 个人整轮.*角色经验增量360/);
  page.members()[1].props.onClick();
  assert.match(text(page.render()), /小 雪#1 · 对比时段详情.*角色 #23/);
  assert.equal(page.requests.length, 1);
});

test("保留收益、覆盖与未知，图表不跨过缺口", async t => {
  const view = (await panel(t)).render();
  assert.match(text(view), /近期有样本.*角色 #23.*职业 300.*Lv 17.*技能 #3001005.*分区 \/ 移动/);
  assert.match(text(view), /角色经验增量150100 EXP \/ 分.*金币净变化-42.*贡献奖励3 次36 EXP · 有效 1 分 35 秒.*攻击意图32 次有效 1 分 18 秒/);
  assert.match(text(view), /弹药 0 · 药食 —.*不代表确认消耗.*非独占击杀.*在绳 6 秒.*覆盖 1 分 35 秒（95%）.*缺口 1 处 \/ 5 秒.*战斗 50 秒（53%）/);
  const rows = nodes(nodes(view, "table")[1], "tr").map(row => nodes(row, "td").map(text));
  assert.deepEqual(rows.slice(1, 4).map(r => r.slice(2)), [["120", "120"], ["20", "—"], ["10", "—"]]);
  assert.match(text(view), /#111平均可见 2.5峰值 4.*#21 → #34.*平均 1.5 秒/);
  const [hot, cold] = nodes(view, "line");
  assert.ok(hot.props.strokeOpacity > cold.props.strokeOpacity);
  const charts = nodes(view, "svg");
  assert.equal(charts.length, 2);
  for (const chart of charts) {
    const path = nodes(chart, "path").at(-1).props.d;
    assert.deepEqual(path.match(/[ML]/g), ["M", "L", "M", "L"]);
    assert.doesNotMatch(path, /NaN|Infinity/);
  }
});

test("锁定时段不随点人变化，过期不悄悄改成最新；换队清除原时段", async t => {
  const page = await panel(t);
  const history = { ...run, id: "b", status: "ended", endReason: "restock", partial: true, combat: undefined };
  const past = { ...data, round: "b", members: [{ role, name: "小 雪#1", full: history }, data.members[0]],
    summary: { ...data.summary, members: [] } };
  await page.change(1, "b", past);
  assert.equal(page.requests.at(-1).url, "/api/fleet/dev/hunts?team=party&round=b");
  assert.match(text(page.render()), /已结束.*个人整轮.*缺少连续战斗样本.*结束原因：转去补给.*记录不完整/);
  page.members()[1].props.onClick();
  await page.advance(past);
  assert.equal(nodes(page.render(), "select")[1].props.value, "b");
  assert.match(text(page.render()), /乙 · 个人整轮/);
  await page.advance(null);
  assert.match(text(page.render()), /时段已过期.*跟随最新.*重新选择队伍/);
  assert.doesNotMatch(text(page.render()), /角色 #47/);
  await page.advance(past);
  await page.change(0, "solo", { ...data, team: "solo", round: null, rounds: [], summary: null, members: [] });
  assert.equal(page.requests.at(-1).url, "/api/fleet/dev/hunts?team=solo");
  assert.match(text(page.render()), /暂无狩猎样本/);
});

test("缺样不充当零输出，过期、未判定及无轨迹均可辨认", async t => {
  const stale = { ...run, status: "stale", track: [], trend: [], platforms: [],
    combat: { ...run.combat, unknown: 1, attempts: 11, unknownSegments: 2 } };
  const page = await panel(t, { ...data, members: [{ role, name: "甲", full: stale }, { role: other, name: "乙", full: null, issue: "缺少本轮样本" }],
    summary: { ...data.summary, complete: false, observed: 1, damage: null, dps: null, members: [{ role, share: null, report: stale }] } });
  assert.match(text(page.render()), /已观测显示伤害—.*样本已过期，结束状态未知.*有效 5 \/ 10 次.*未知 1 次 \/ 2 段.*经验样本不足.*暂无平台坐标和角色轨迹/);
  assert.match(text(page.members()[1]), /缺样显示伤害—队内占比—DPS—/);
  page.members()[1].props.onClick();
  assert.match(text(page.render()), /缺少本轮样本/);
  const zero = { ...run, combat: { ...run.combat, damage: 0, dps: 0, dph: null, hits: 0, hitRate: 0, effectiveRate: 0 } };
  await page.advance({ ...data, summary: { ...data.summary, members: [{ role, share: null, report: zero }] } });
  assert.match(text(page.members()[1]), /显示伤害0队内占比—DPS0DPH—有效攻击占比0%命中率0%/);
});

test("隐藏时暂停，重新可见即刷新；超时重试，离开页面中止请求", async t => {
  const page = await panel(t);
  page.document.hidden = true;
  page.document.dispatchEvent(new Event("visibilitychange"));
  assert.equal(page.timers.size, 0);
  page.document.hidden = false;
  page.document.dispatchEvent(new Event("visibilitychange"));
  await setImmediate();
  assert.equal(page.requests.length, 2);
  await page.advance("pending");
  assert.deepEqual([...page.timers.values()], [10000]);
  await page.advance(data);
  assert.match(text(page.render()), /读取超时/);
  assert.deepEqual([...page.timers.values()], [5000]);
  await page.advance("pending");
  page.close();
  await setImmediate();
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.equal(page.timers.size, 0);
});
