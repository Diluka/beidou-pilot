import assert from "node:assert/strict";
import test from "node:test";
import { dragRange, graph, type Drag } from "../lib/hunt-brush.ts";
import type { HuntBin } from "../lib/hunt-timeline.ts";

const selection = { startMs: 12000, lastMs: 18000 };
const drag: Drag = {
  id: 1, kind: "draw", mini: false, origin: 70, left: 20, width: 100, preview: null,
  timeline: { startMs: 10000, lastMs: 20000, selection, overview: [], segments: [], baseline: null },
};

test("在主图内反向框选取选区的绝对毫秒，越界截断，不把点击当作拖动", () => {
  assert.equal(dragRange(drag, 72), null);
  assert.deepEqual(dragRange(drag, 36.28), { startMs: 12977, lastMs: 15000 });
  assert.deepEqual(dragRange(drag, -30), { startMs: 12000, lastMs: 15000 });
  assert.deepEqual(dragRange({ ...drag, mini: true }, 140), { startMs: 15000, lastMs: 20000 });
});

test("缩略轴平移不改变长度，边界手柄保留抓取偏移且不可交叉", () => {
  const mini = { ...drag, mini: true };
  assert.deepEqual(dragRange({ ...mini, kind: "move" }, 10), { startMs: 10000, lastMs: 16000 });
  assert.deepEqual(dragRange({ ...mini, kind: "move" }, 110), { startMs: 14000, lastMs: 20000 });
  assert.deepEqual(dragRange({ ...mini, kind: "left", origin: 38 }, 48), { startMs: 13000, lastMs: 18000 });
  assert.deepEqual(dragRange({ ...mini, kind: "right", origin: 103 }, 93), { startMs: 12000, lastMs: 17000 });
  assert.deepEqual(dragRange({ ...mini, kind: "left" }, 170), { startMs: 17999, lastMs: 18000 });
  assert.deepEqual(dragRange({ ...mini, kind: "right" }, -5), { startMs: 12000, lastMs: 12001 });
});

function bin(startMs: number, expPerMinute: number | null): HuntBin {
  return { startMs, lastMs: startMs + 1000, members: [], expPerMinute, dps: null, potionsPerMinute: null, ammoPerMinute: null };
}

test("首尾空档、缺桶、空值和 NaN 均中断曲线和面积，零值单桶仍绘制", () => {
  const model = graph(selection, [bin(13000, 0), bin(14000, NaN), bin(15000, null), bin(16000, 30)], [], "expPerMinute", NaN);
  assert.deepEqual(model.gaps, [
    { startMs: 12000, lastMs: 13000 }, { startMs: 14000, lastMs: 16000 }, { startMs: 17000, lastMs: 18000 },
  ]);
  assert.equal(model.y(0), 100);
  assert.equal(model.y(30), 0);
  assert.equal(model.lines[0].line.match(/M/g)?.length, 2);
  assert.equal(model.lines[0].area.match(/Z/g)?.length, 2);
  assert.doesNotMatch(JSON.stringify(model.lines), /NaN|Infinity/);
  const sparse = graph(selection, [bin(12000, 1), bin(16000, 2)], [], "expPerMinute", null);
  assert.equal(sparse.lines[0].line.match(/M/g)?.length, 2);
  const empty = graph(selection, [bin(12000, Infinity)], [], "expPerMinute", 123);
  assert.equal(empty.empty, true);
  assert.deepEqual(empty.gaps, [selection]);
});

test("成员按角色匹配，各自断线，缺失成员不影响另一人", () => {
  const a = { role: "a", expPerMinute: 10, dps: null, potionsPerMinute: null, ammoPerMinute: null };
  const b = { ...a, role: "b", expPerMinute: 20 };
  const bins = [[a, b], [b], [b, a]].map((members, i) => ({ ...bin(12000 + i * 1000, 999), members }));
  const model = graph(selection, bins, ["a", "b"], "expPerMinute", null);
  assert.equal(model.lines[0].line.match(/M/g)?.length, 2);
  assert.equal(model.lines[1].line.match(/M/g)?.length, 1);
  assert.deepEqual(model.gaps, [{ startMs: 15000, lastMs: 18000 }]);
  assert.ok(model.ticks.at(-1)! < 999);
});
