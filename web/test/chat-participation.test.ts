import assert from "node:assert/strict";
import test from "node:test";
import { estimate, names, scenarios, summarize } from "../eval/chat-scenarios.ts";

test("单次命中不能当作达标，区间跨过目标时保留不确定结论", () => {
  assert.equal(estimate(1, 1, 0.7).verdict, "样本不足");
  assert.equal(estimate(0, 1, 0.9).verdict, "样本不足");
  const small = estimate(12, 12, 0.8);
  assert.ok(Math.abs(small.low - 0.7575) < 0.001);
  assert.equal(small.verdict, "不确定");
  assert.equal(estimate(24, 24, 0.8).verdict, "支持");
  assert.equal(estimate(2, 24, 0.8).verdict, "偏离");
  const half = estimate(5, 10, 0.6);
  assert.ok(Math.abs(half.low - 0.2366) < 0.001 && Math.abs(half.high - 0.7634) < 0.001);
});

test("拒绝输出不算沉默，三名角色分别统计参与和首答，不把未收件人算作选择沉默", () => {
  const example = scenarios.find(s => s.name === "当事人未收件")!;
  const [, b, c] = names;
  const summary = summarize(example, [[], null, [b, c], [c], [c, b]]);
  assert.equal(summary.invalid, 1);
  assert.deepEqual(summary.counts, [1, 1, 2, 0]);
  assert.deepEqual(summary.participation, [{ name: b, spoke: 2, first: 1 }, { name: c, spoke: 3, first: 2 }]);
  assert.equal(summary.metrics[0].rate, 1 / 5);
  assert.throws(() => summarize(example, []));
});

test("导演服务缺失不当作选角错误或主动沉默，也不依据残缺样本判断行为达标", () => {
  const mixed = summarize(scenarios[0], [undefined, null, [], [names[1]]]);
  assert.equal(mixed.failed, 1);
  assert.equal(mixed.invalid, 1);
  assert.deepEqual(mixed.counts, [1, 1, 0, 0]);
  assert.deepEqual(mixed.metrics, []);
  assert.deepEqual(summarize(scenarios[0], Array.from({ length: 12 }, () => undefined)).metrics, []);
});

test("人设互换后对同一名字的期望也互换，不按回复总人数打分", () => {
  const original = scenarios.find(s => s.name === "全队问候")!;
  const swapped = scenarios.find(s => s.name === "互换人设")!;
  assert.equal(swapped.question, original.question);
  assert.deepEqual(swapped.history, original.history);
  const [a, b, c] = names;
  assert.deepEqual(summarize(original, [[a, c]]).metrics.map(m => m.hits), [1, 1, 1]);
  assert.deepEqual(summarize(swapped, [[a, c]]).metrics.map(m => m.hits), [1, 0, 0]);
  assert.deepEqual(summarize(swapped, [[a, b]]).metrics.map(m => m.hits), [1, 1, 1]);
  assert.deepEqual(summarize(original, [[a, b, c]]).metrics.map(m => m.hits), [1, 1, 0]);
});
