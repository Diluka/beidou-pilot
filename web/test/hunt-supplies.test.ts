import assert from "node:assert/strict";
import test from "node:test";
import { estimateSupplies } from "../lib/hunt-supplies.ts";

const plan = { minutes: "10", hp: "500", mp: "100", reserve: "20" };
const metric = (value: number | null, coveredMs = 60_000) => ({ value, coveredMs, perMinute: null });
const report = { hp: metric(60), mp: metric(100, 120_000), potions: metric(3, 180_000) };

test("各项使用各自的有效时长，含余量按人进位，库存独立折算", () => {
  const { totals } = estimateSupplies([{ role: "甲", report }, { role: "乙", report }], plan);
  assert.deepEqual(totals, {
    hp: { covered: 2, count: 4 }, mp: { covered: 2, count: 12 }, potions: { covered: 2, count: 24 },
  });
});

test("不足一分钟只显示观察值，缺样与非有限值不计入，真实零保留", () => {
  const { rows, totals } = estimateSupplies([
    { role: "甲", report: { hp: metric(0), mp: metric(9, 59_999), potions: metric(null) } },
    { role: "乙", report: { hp: metric(NaN), mp: metric(100), potions: metric(9, Infinity) } },
    { role: "丙", report: null },
  ], plan);
  assert.deepEqual(rows[0].mp, { value: 9, coveredMs: 59_999, count: null });
  assert.deepEqual(totals, {
    hp: { covered: 1, count: 0 }, mp: { covered: 1, count: 12 }, potions: { covered: 0, count: null },
  });
});

test("计划非法时不外推，药品设置异常只排除对应项", () => {
  const members = [{ role: "甲", report }];
  for (const hp of ["", "0", "-1", "1.5", "NaN", "Infinity"]) {
    const { totals } = estimateSupplies(members, { ...plan, hp, reserve: "0" });
    assert.deepEqual(totals.hp, { covered: 0, count: null });
    assert.equal(totals.mp.count, 5);
    assert.equal(totals.potions.count, 10);
  }
  for (const invalid of [{ minutes: "0" }, { reserve: "" }, { reserve: "-1" }]) {
    const { totals } = estimateSupplies(members, { ...plan, ...invalid });
    assert.ok(Object.values(totals).every(total => total.count === null));
  }
});
