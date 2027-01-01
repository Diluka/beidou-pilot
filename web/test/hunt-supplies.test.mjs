import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";

test("轮询更新选区数据保留计划输入，按角色匹配名字并列出各项覆盖", () => {
  const panel = formFixture("hunts/supplies");
  const members = [{ role: "a", name: "小雪" }, { role: "b", name: "小雨" }];
  let plan = { minutes: "60", hp: "500", mp: "300", reserve: "20" };
  function render(value) {
    const hp = { value, coveredMs: 60_000 };
    const ammo = { value: 90, coveredMs: 120_000 };
    const summary = { members: [{ role: "b", report: { hp, mp: null, ammo } }, { role: "a", report: null }] };
    return panel.render({ view: { members, summary }, plan, setPlan(next) { plan = next; } });
  }
  const first = render(100);
  nodes(first, "input")[0].props.onChange({ target: { value: "10" } });
  const next = render(250);
  assert.equal(nodes(next, "input")[0].props.value, "10");
  assert.deepEqual(nodes(next, "strong").map(node => node.props.children), ["预计携带", "小雨", "小雪"]);
  assert.deepEqual(nodes(next, "b").map(node => node.props.children), ["6 瓶", "—", "—", "540 发"]);
  assert.ok(nodes(next, "small").some(node => node.props.children === "降 90 发 · 120 秒"));
  assert.equal(nodes(next, "small")[0].props.children.join(""), "计入 1/2 人");
  assert.doesNotMatch(JSON.stringify(next), /NaN|Infinity/);
});
