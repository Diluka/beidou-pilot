import assert from "node:assert/strict";
import test from "node:test";
import { parseMoveTargets } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

const { render, reset } = formFixture("combat-form");

test("群攻只供狩猎：独立战斗不展示群攻，只有群攻可用时不能自动或手动提交", () => {
  reset();
  const targets = parseMoveTargets({ map_id: 1, platforms: [], hunt_loadout_supported: true,
    combat_unavailable: "no_attack_skill", auto_area_skill_id: 1001005,
    skills: [{ id: 1001005, name: "群体攻击", level: 10, kind: "area" }],
  });
  const props = { targets, disabled: false, run: () => assert.fail("不得发起群攻战斗") };
  const form = render(props);
  assert.doesNotMatch(JSON.stringify(form), /群体攻击/);
  assert.equal(nodes(form, "button")[0].props.disabled, true);
  nodes(form, "select")[1].props.onChange({ target: { value: "1001005" } });
  render(props).props.onSubmit({ preventDefault() {} });
});

test("指定怪物保留显式技能与 HP，自动模式不传技能", () => {
  reset();
  const calls = [];
  const props = { disabled: false, targets: { mobs: [{ objectId: 7, label: "怪物", hpPercent: null }], skills: [{ id: 123, name: "技能", level: 1 }] }, run: (value) => calls.push(value) };
  let form = render(props);
  nodes(form, "select")[0].props.onChange({ target: { value: "objects" } });
  form = render(props);
  nodes(form, "select")[2].props.onChange({ target: { value: "123" } });
  nodes(form, "input")[0].props.onChange({ target: { value: "0.3" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[0], { mode: "objects", halfWidth: 200, halfHeight: 120, objectIds: "7", skillId: 123, hpFloor: 0.3 });
  nodes(form, "select")[2].props.onChange({ target: { value: "" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.equal("skillId" in calls[1], false);
});

test("默认范围显示选技和距离；不提交无效参数或不可用技能", () => {
  reset();
  const calls = [];
  const targets = {
    autoSkillId: 4001344, skills: [{ id: 4001344, name: "双飞斩", level: 16 }],
    mobs: [{ objectId: 7, label: "蓝蜗牛", offset: { x: 233, y: 60 } }],
  };
  const props = { disabled: false, targets, run: (value) => calls.push(value) };
  let form = render(props);
  assert.match(JSON.stringify(form), /双飞斩/);
  assert.match(JSON.stringify(form), /横向 233/);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [{ mode: "area_continuous", halfWidth: 200, halfHeight: 120 }]);
  for (const [index, text] of [[0, "15"], [1, "1001"], [2, "1.1"]]) {
    reset();
    nodes(render(props), "input")[index].props.onChange({ target: { value: text } });
    form = render(props);
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    form.props.onSubmit({ preventDefault() {} });
  }
  reset();
  form = render({ ...props, targets: { ...targets, autoSkillId: undefined, combatUnavailable: "mp_insufficient" } });
  assert.equal(nodes(form, "button")[0].props.disabled, true);
  form.props.onSubmit({ preventDefault() {} });
  assert.equal(calls.length, 1);
});
