import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";

const team = {
  partyRef: "p1", rosterVersion: 3, partyId: 42, mapId: 10, version: 0,
  members: [{ name: "A", characterId: 1 }, { name: "B", characterId: 2 }],
  policy: "auto", plan: { policy: "fixed", reason: "使用等宽分区" },
  preview: {
    decision: "trial", recommended: "experience", reason: "仅限试行", terrainVersion: "t1-abcd1234",
    platforms: { A: { platforms: "1:0:100" }, B: { platforms: "2:0:100" } },
    reports: ["fixed", "experience", "free"].map(policy => ({
      policy, coveredMs: policy === "fixed" ? 120000 : 0, perMinute: policy === "fixed" ? 150 : null,
      missingMs: 0, settledMs: 0, handoffMs: 0, members: [],
    })),
  },
};

function text(node) {
  if (Array.isArray(node)) return node.map(text).join("");
  if (typeof node === "string" || typeof node === "number") return String(node);
  return node?.props ? text(node.props.children) : "";
}

test("预演只读，受理经验优先不显示已到位，再切自由行动携带当前队伍版本", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push([url, options.method, JSON.parse(options.body)]);
    return { status: calls.length === 1 ? 202 : 409 };
  });
  const panel = formFixture("tactics-panel");
  const render = (current = team) => panel.render({ environment: "dev", team: current, bots: new Map() });
  const tree = render();
  assert.match(text(tree), /默认偏好：自动分工/);
  assert.deepEqual(nodes(tree, "button").map(text), ["自动分工", "等宽分区", "经验优先", "自由行动"]);
  assert.equal(nodes(tree, "button")[0].props["aria-pressed"], true);
  assert.equal(nodes(tree, "button")[0].props.disabled, true);
  assert.match(text(tree), /实机按秒对齐.*保守估计/);
  assert.match(text(tree), /战术预演.*建议试行平台分工.*#1 \[0, 100\].*#2 \[0, 100\].*150 EXP\/分.*平台分工 · 未测/);
  assert.deepEqual(calls, []);
  await nodes(tree, "button").find(b => text(b) === "经验优先").props.onClick();
  assert.match(text(render()), /已受理经验优先.*协调器选用：等宽分区/);
  const selected = { ...team, version: 1, policy: "experience", plan: { policy: "experience", trial: true } };
  assert.doesNotMatch(text(render(selected)), /已受理/);
  assert.match(text(render(selected)), /限时试行：平台分工/);
  await nodes(render(selected), "button").find(b => text(b) === "自由行动").props.onClick();
  assert.match(text(render(selected)), /名册已变化/);
  assert.deepEqual(calls, ["experience", "free"].map(policy => ["/api/fleet/dev/tactics", "POST", {
    partyRef: "p1", rosterVersion: 3, policy,
  }]));
  assert.doesNotMatch(text(render({ ...team, version: 2 })), /名册已变化/);
});

test("自动建议与手动约束分开说明，兼容旧端时不宣称已启用建议", () => {
  const panel = formFixture("tactics-panel");
  const render = plan => text(panel.render({ environment: "dev", bots: new Map(), team: { ...team, plan } }));
  const advisory = render({ ...team.plan, advisory: true });
  assert.match(advisory, /选场.*不要求返区.*手选.*按区行动.*自由行动不分区/);
  assert.match(advisory, /共同观察/);
  assert.doesNotMatch(advisory, /共同到位|仍按原分区执行/);
  assert.match(render(team.plan), /仍按原分区执行/);
});

test("自动回退不重复提交，人工偏好回退可重试并可交还自动分工", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push([url, JSON.parse(options.body)]);
    return { status: 202 };
  });
  const panel = formFixture("tactics-panel");
  const plan = { policy: "fixed", rollback: true, reason: "平台能力或地形已变化" };
  const render = policy => panel.render({ environment: "dev", bots: new Map(), team: { ...team, policy, plan, version: 4, preview: null } });
  const rollback = render("auto");
  assert.match(text(rollback), /已回退：等宽分区.*平台能力或地形已变化.*等待有效样本/);
  assert.equal(nodes(rollback, "button")[0].props.disabled, true);
  await nodes(rollback, "button")[1].props.onClick();
  const manual = render("experience");
  assert.equal(nodes(manual, "button")[2].props.disabled, false);
  await nodes(manual, "button")[0].props.onClick();
  assert.match(text(render("experience")), /已受理自动分工/);
  assert.deepEqual(calls, ["fixed", "auto"].map(policy => ["/api/fleet/dev/tactics", { partyRef: "p1", rosterVersion: 3, policy }]));
});

test("动态证据随快照替换，区分已选、候选和实收，未测不等于零", () => {
  const panel = formFixture("tactics-panel");
  const plan = { policy: "experience", reason: "候选需连续稳定 10 秒，维持当前分工",
    platforms: { "dev/A": { platforms: "1:0:100" }, "dev/B": { platforms: "3:-100:100" } } };
  const auto = { changed: ["B"], members: [
    { name: "A", zone: "1:0:100", exp: 0, expMs: 3000, hpDown: 0, hpMs: 0, travelMs: null, waitMs: 2000 },
    { name: "B", zone: "2:0:100", anchor: "2:10:24", prior: true, exp: 43, expMs: 8000, hpDown: 27, hpMs: 4000, travelMs: 2400, waitMs: 1000 },
  ] };
  const render = preview => panel.render({ environment: "dev", bots: new Map(), team: { ...team, plan, preview } });
  const reports = [{ policy: "experience", coveredMs: 65000, settledMs: 61000, perMinute: 80, exp: 87,
    missingMs: 0, handoffMs: 1000, members: [{ name: "B", exp: 40, transfers: 0, transferMs: 0, ropeMs: 0, waitMs: 1000, positioningMs: 0 }] }];
  const view = render({ ...team.preview, auto, reports });
  assert.match(text(view), /维持当前分工.*拟调整 B/);
  assert.match(text(view), /共同到位 61 秒 · 实收 87 · 80 EXP\/分/);
  assert.equal(nodes(view, "details").some(node => node.props.open), false);
  assert.equal(nodes(view, "p").some(node => node.props.role === "status"), false);
  const [a, b] = nodes(view, "li").map(text);
  assert.match(a, /A #1.*候选 · 不变.*范围内实测站位.*0 EXP \/ 3 秒.*HP 下降 未测.*往返 未测/);
  assert.doesNotMatch(a, /近期历史站位/);
  assert.match(b, /锚点 #2 \[10, 24\] · 范围内实测站位（含近期历史站位） · 实收 43 EXP/);
  assert.match(text(view), /不代表整个平台/);
  assert.match(b, /B #2.*选用 · #3 \[-100, 100\].*候选 · #2 \[0, 100\].*现方案实收 40 \/ 65 秒.*43 EXP \/ 8 秒.*HP 下降 27 \/ 4 秒.*往返 2.4 秒.*当前等待 1 秒/);
  assert.doesNotMatch(text(view), /已到位：|undefined|NaN/);
  const risk = render({ ...team.preview, auto: { ...auto, unsafe: true, changed: [], members: [] }, platforms: {},
    decision: "rollback", recommended: "fixed", reason: "已到请求的生命下限" });
  assert.match(text(risk), /建议退回等宽分区.*生命下限/);
  assert.doesNotMatch(text(risk), /分工不变|锚点/);
  assert.doesNotMatch(text(render(null)), /拟调整|43 EXP|锚点/);
});

test("过期预演只保留历史解读，禁用所有偏好并隐藏旧主区", () => {
  const panel = formFixture("tactics-panel");
  const bot = { partyId: 42, mapId: 10, characterId: 1, band: { x_min: -50, x_max: 50, x_max_inclusive: false } };
  const render = expired => panel.render({ environment: "dev", team, bots: new Map([["dev/A", bot]]), expired });
  const old = render(true);
  assert.match(text(old), /上次偏好.*上次选用.*历史预演/);
  assert.doesNotMatch(text(old), /主区|协调器选用/);
  assert.ok(nodes(old, "button").every(button => button.props.disabled));
  assert.equal(nodes(render(false), "button").filter(button => !button.props.disabled).length, 3);
});

test("等宽对照只取同队、同图、同角色的回执", () => {
  const panel = formFixture("tactics-panel");
  const bot = { partyId: 42, mapId: 10, characterId: 1, band: { x_min: -50, x_max: 50, x_max_inclusive: false } };
  const render = current => panel.render({ environment: "dev", team, bots: new Map([["dev/A", current]]) });
  assert.match(text(render(bot)), /主区 \[-50, 50\).*候选 · #1/);
  for (const changed of [{ partyId: 17 }, { mapId: 15 }, { characterId: 2 }]) {
    assert.doesNotMatch(text(render({ ...bot, ...changed })), /主区/);
  }
});
