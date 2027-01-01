import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";

const rates = { expPerMinute: 25, dps: 0, potionsPerMinute: NaN, ammoPerMinute: 90 };
const all = { startMs: 10000, lastMs: 20000 };
const selection = { startMs: 12000, lastMs: 18000 };
const members = [{ role: "a", name: "青禾" }, { role: "b", name: "朔风" }];
const bin = { ...all, ...rates, members: [{ ...rates, role: "b" }, { ...rates, role: "a", dps: null, ammoPerMinute: 0 }] };

function chart() {
  const fixture = formFixture("hunts/timeline");
  let timeline = { ...all, selection, overview: [bin], segments: [{ ...rates, ...selection, id: "one" }] };
  const refresh = changes => { timeline = { ...timeline, ...changes }; };
  const requests = [], captures = [];
  const render = () => fixture.render({ timeline, members, baseline: rates, onRange: range => requests.push(range) });
  const region = name => nodes(render(), "div").find(n => n.props.className === `hunt-axis-${name}`)?.props;
  const button = name => nodes(render(), "button").find(n => n.props.children === name).props;
  const currentTarget = {
    getBoundingClientRect: () => ({ left: 20, width: 100 }), setPointerCapture: id => captures.push(id),
  };
  const event = (clientX, drag, pointerId = 1) => ({
    currentTarget, target: { dataset: { drag } }, clientX, button: 0, pointerId, pointerType: "mouse",
  });
  return { refresh, requests, captures, render, region, button, event };
}

test("框选期间忽略无关指针，刷新不改变拖动坐标系，松手仅提交一次，双击恢复整场", () => {
  const { refresh, requests, captures, region, event } = chart();
  region("plot").onPointerDown(event(40));
  assert.deepEqual(captures, [1]);
  region("plot").onPointerMove(event(90));
  assert.deepEqual(region("shade").style, { left: "20%", right: "30%" });
  region("plot").onPointerUp(event(90, undefined, 2));
  assert.deepEqual(requests, []);
  refresh({ selection: all });
  region("plot").onPointerUp(event(95));
  region("plot").onLostPointerCapture(event(95));
  assert.deepEqual(requests, [{ startMs: 13200, lastMs: 16500 }]);
  assert.equal(region("shade"), undefined);
  region("plot").onDoubleClick();
  assert.equal(requests[1], null);
});

test("缩略轴支持拖动选区、两侧手柄、取消、分段和整场入口", () => {
  const { requests, region, event, button } = chart();
  region("mini").onPointerDown(event(60, "move"));
  region("mini").onPointerMove(event(70));
  region("mini").onPointerCancel(event(70));
  assert.deepEqual(requests, []);
  for (const kind of ["move", "left", "right"]) {
    region("mini").onPointerDown(event(60, kind));
    region("mini").onPointerUp(event(70));
  }
  region("segments").children[0].props.onClick();
  button("恢复整场 ↺").onClick();
  assert.deepEqual(requests, [
    { startMs: 13000, lastMs: 19000 }, { startMs: 13000, lastMs: 18000 },
    { startMs: 12000, lastMs: 19000 }, selection, null,
  ]);
});

test("只有一个样本的分段不能提交零时长范围", () => {
  const { refresh, region } = chart();
  refresh({ segments: [{ ...rates, id: "one", startMs: 14000, lastMs: 14000 }] });
  assert.equal(region("segments").children[0].props.disabled, true);
});

test("悬停能区分真实零和未知值，成员叠图不显示队伍对照，非有限值不污染显示", () => {
  const { region, event, render, button, refresh } = chart();
  button("DPS").onClick();
  region("plot").onPointerMove(event(60));
  const values = nodes(region("tip").children, "b");
  assert.deepEqual(values.map(n => n.props.children), ["0", "暂无数据", "0"]);
  assert.ok(region("plot").children.some(n => n?.props?.className === "hunt-axis-reference"));
  button("经验").onClick();
  button("朔风").onClick();
  button("青禾").onClick();
  assert.deepEqual(nodes(render(), "g").map(n => n.props["data-member"]), [0, 1, undefined]);
  assert.ok(!region("plot").children.some(n => n?.props?.className === "hunt-axis-reference"));
  button("合计").onClick();
  button("弹药").onClick();
  assert.deepEqual(nodes(region("tip").children, "b").map(n => n.props.children), ["90", "0", "90"]);
  assert.equal(nodes(region("segments").children[0], "b")[0].props.children, "90 发/分");
  button("药食").onClick();
  assert.doesNotMatch(JSON.stringify(render()), /NaN|Infinity/);
  assert.equal(nodes(render(), "path").length, 0);
  button("经验").onClick();
  refresh({ bins: [] });
  assert.equal(nodes(render(), "svg").length, 2);
  assert.equal(nodes(render(), "path").length, 2);
});
