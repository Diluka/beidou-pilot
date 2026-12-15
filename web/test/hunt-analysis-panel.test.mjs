import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const metric = (value, coveredMs = 0, perMinute = null) => ({ value, coveredMs, perMinute });
const run = {
  id: "a", characterId: 23, mapId: 100, job: 300, level: 17, weapon: 1452000, skills: [3001005],
  startMs: 12000, lastMs: 112000, durationMs: 100000, samples: 80, coveredMs: 95000, gapMs: 5000, gaps: 1,
  status: "recent", endReason: null, partial: false, lastPhase: "travel", lastMode: "coordinated",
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
const history = { ...run, id: "b", status: "ended", endReason: "restock", characterId: 47, partial: true, mapId: 200, startMs: 1000 };
const analysis = { role: "dev/小 雪#1", validForMs: 4100, runs: [run, history], skipped: 0, truncated: false };

function text(node) {
  if (Array.isArray(node)) return node.map(text).join("");
  if (typeof node === "string" || typeof node === "number") return String(node);
  return node?.props ? text(node.props.children) : "";
}

async function panel(t, initial = analysis) {
  let current = initial, now = 0, latency = 0;
  const requests = [], timers = new Map();
  t.mock.method(Date, "now", () => now);
  t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push({ url, ...options });
    if (current === "pending") return new Promise((_, reject) => {
      options.signal.addEventListener("abort", () => reject(options.signal.reason));
    });
    const generatedAt = now;
    now += latency;
    return { ok: !!current, json: async () => ({ ok: !!current, analysis: current, generatedAt, serverAt: generatedAt, version: 0 }) };
  });
  const fixture = formFixture("hunt-analysis", {
    setTimeout(callback, ms) { timers.set(callback, now + ms); return callback; },
    clearTimeout(callback) { timers.delete(callback); },
  });
  const render = (roleId = analysis.role) => fixture.render({ roleId });
  const toggle = (open) => render().props.onToggle({ currentTarget: { open } });
  assert.match(text(render()), /狩猎分析 · 小 雪#1/);
  fixture.mountEffect();
  assert.equal(requests.length, 0);
  toggle(true);
  render();
  const cleanup = fixture.mountEffect();
  t.after(cleanup);
  await setImmediate();
  return {
    render, requests, timers,
    select(value) { nodes(render(), "select")[0].props.onChange({ target: { value } }); },
    close() { toggle(false); cleanup(); render(); fixture.mountEffect(); },
    async advance(ms, next = current, delay = 0) {
      current = next;
      latency = delay;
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

test("仅展开后请求所选工作台，按渠道和模式区分收益、覆盖与未知，图表不跨过缺口", async (t) => {
  const page = await panel(t);
  const request = page.requests[0];
  assert.equal(request.url, `/api/workbenches/dev/${encodeURIComponent("小 雪#1")}/hunt-analysis`);
  assert.equal(request.method ?? "GET", "GET");
  assert.equal(request.cache, "no-store");
  const view = page.render();
  assert.match(text(view), /近期有样本.*角色 #23.*职业 300.*Lv 17.*技能 #3001005.*分区 \/ 移动/);
  assert.match(text(view), /角色经验增量150100 EXP \/ 分.*金币净变化-42.*贡献奖励3 次36 EXP · 有效 1 分 35 秒.*攻击意图32 次有效 1 分 18 秒/);
  assert.match(text(view), /弹药 0 · 药食 —.*不代表确认消耗.*非独占击杀.*在绳 6 秒.*覆盖 1 分 35 秒（95%）.*缺口 1 处 \/ 5 秒.*战斗 50 秒（53%）/);
  const rows = nodes(view, "tr").map((row) => nodes(row, "td").map(text));
  assert.deepEqual(rows.slice(1, 4).map((r) => r.slice(2)), [["120", "120"], ["20", "—"], ["10", "—"]]);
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

test("新一轮出现时跟随最新或保留指定历史；已超出窗口的记录不悄悄换成别轮", async (t) => {
  const page = await panel(t);
  assert.deepEqual(nodes(page.render(), "option").map((o) => o.props.value), ["", "a", "b"]);
  page.select("b");
  const newer = { ...run, id: "c", characterId: 35 };
  await page.advance(3000, { ...analysis, runs: [newer, { ...run, status: "stale" }, history] });
  assert.match(text(page.render()), /已结束.*角色 #47.*结束原因：转去补给.*记录不完整/);
  await page.advance(3000, { ...analysis, runs: [newer], truncated: true, skipped: 2 });
  assert.match(text(page.render()), /历史已截断.*跳过 2 条.*所选轮次已超出历史范围/);
  assert.doesNotMatch(text(page.render()), /角色 #35/);
  page.select("");
  assert.match(text(page.render()), /角色 #35/);
  await page.advance(3000, analysis);
  assert.match(text(page.render()), /角色 #23/);
});

test("切角色、错工作台响应或网络失败不显示旧样本，空记录与无轨迹可辨认", async (t) => {
  const page = await panel(t);
  assert.doesNotMatch(text(page.render("live/小 雪#1")), /近期有样本|角色 #23/);
  for (const failure of [{ ...analysis, role: "dev/其他" }, null]) {
    await page.advance(3000, failure);
    assert.match(text(page.render()), /读取失败/);
    assert.doesNotMatch(text(page.render()), /近期有样本|角色 #23/);
    await page.advance(3000, analysis);
  }
  await page.advance(3000, { ...analysis, runs: [] });
  assert.match(text(page.render()), /暂无狩猎样本/);
  await page.advance(3000, { ...analysis, runs: [{ ...run, status: "stale", track: [], trend: [], platforms: [] }] });
  assert.match(text(page.render()), /样本已过期.*经验样本不足.*暂无平台坐标和角色轨迹/);
});

test("轮询串行；近期标记扣减传输耗时，阻塞时按期撤下，超时重试，收起中止请求", async (t) => {
  const page = await panel(t);
  await page.advance(3000, analysis, 500);
  await page.advance(3000, "pending");
  assert.match(text(page.render()), /近期有样本/);
  await page.advance(600);
  assert.match(text(page.render()), /样本已过期.*角色 #23/);
  await page.advance(4400);
  assert.equal(page.requests.length, 3);
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.match(text(page.render()), /读取超时/);
  await page.advance(3000, analysis, analysis.validForMs);
  assert.doesNotMatch(text(page.render()), /近期有样本/);
  await page.advance(3000, "pending");
  page.close();
  await setImmediate();
  assert.equal(page.requests.at(-1).signal.aborted, true);
  assert.equal(page.timers.size, 0);
  assert.doesNotMatch(text(page.render()), /角色 #23/);
});
