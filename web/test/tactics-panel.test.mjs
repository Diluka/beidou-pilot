import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";

const team = {
  partyRef: "p1", rosterVersion: 3, partyId: 42, mapId: 10, version: 0,
  members: [{ name: "A", characterId: 1 }, { name: "B", characterId: 2 }],
  policy: "fixed", plan: { policy: "fixed", reason: "使用等宽分区" },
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
  const render = (current = team) => panel.render({ environment: "dev", teams: [current] })[0];
  const tree = render();
  assert.match(text(tree), /实机按秒对齐.*保守估计/);
  assert.match(text(tree), /战术预演.*建议试行平台分工.*#1 \[0, 100\].*#2 \[0, 100\].*150 EXP\/分.*平台分工 · 未测/);
  assert.deepEqual(calls, []);
  await nodes(tree, "button").find(b => text(b) === "经验优先").props.onClick();
  assert.match(text(render()), /已受理经验优先.*协调器选用：等宽分区/);
  const selected = { ...team, policy: "experience", plan: { policy: "experience", trial: true } };
  assert.match(text(render(selected)), /限时试行：平台分工/);
  await nodes(render(selected), "button").find(b => text(b) === "自由行动").props.onClick();
  assert.match(text(render()), /名册已变化/);
  assert.deepEqual(calls, ["experience", "free"].map(policy => ["/api/fleet/dev/tactics", "POST", {
    partyRef: "p1", rosterVersion: 3, policy,
  }]));
  assert.doesNotMatch(text(render({ ...team, partyRef: "p2" })), /名册已变化/);
});
