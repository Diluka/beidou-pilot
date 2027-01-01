import assert from "node:assert/strict";
import test from "node:test";
import { currentGoal, parseMoveTargets } from "../lib/quick-actions.ts";
import { formFixture, nodes } from "./form-fixture.mjs";

const combat = formFixture("combat-form");
const quick = { instanceId: "instance", runId: "run", characterId: 22, mapId: 1, hp: 100 };
const render = (props) => combat.render({ quick, huntTab: false, renderHunt: () => null, ...props });
const reset = () => combat.reset();

test("群攻只供狩猎：独立战斗不展示群攻，只有群攻可用时不能自动或手动提交", () => {
  reset();
  const targets = parseMoveTargets({ map_id: 1, platforms: [], hunt_loadout_supported: true,
    combat_unavailable: "no_attack_skill", auto_area_skill_id: 1001005,
    skills: [{ id: 1001005, name: "群体攻击", level: 10, kind: "area" }],
  });
  const props = { targets, disabled: false, run: () => assert.fail("不得发起群攻战斗") };
  chooseMode(render(props), "area_continuous");
  const form = render(props);
  assert.doesNotMatch(JSON.stringify(form), /群体攻击/);
  assert.equal(nodes(form, "button")[0].props.disabled, true);
  nodes(form, "select")[1].props.onChange({ target: { value: "1001005" } });
  render(props).props.onSubmit({ preventDefault() {} });
});

test("指定怪物保留显式技能，自动模式不传技能", () => {
  reset();
  const calls = [];
  const props = { disabled: false, targets: { mobs: [{ objectId: 7, label: "怪物", hpPercent: null }], skills: [{ id: 123, name: "技能", level: 1 }] }, run: (value) => calls.push(value) };
  let form = render(props);
  nodes(form, "select")[0].props.onChange({ target: { value: "objects" } });
  form = render(props);
  nodes(form, "select")[2].props.onChange({ target: { value: "123" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[0], { mode: "objects", halfWidth: 200, halfHeight: 120, objectIds: "7", skillId: 123 });
  nodes(form, "select")[2].props.onChange({ target: { value: "" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.equal("skillId" in calls[1], false);
});

test("区域模式默认范围显示选技和距离；不提交无效参数或不可用技能", () => {
  reset();
  const calls = [];
  const targets = {
    autoSkillId: 4001344, skills: [{ id: 4001344, name: "双飞斩", level: 16 }],
    mobs: [{ objectId: 7, label: "蓝蜗牛", offset: { x: 233, y: 60 } }],
  };
  const props = { disabled: false, targets, run: (value) => calls.push(value) };
  chooseMode(render(props), "area_continuous");
  let form = render(props);
  assert.match(JSON.stringify(form), /双飞斩/);
  assert.match(JSON.stringify(form), /横向 233/);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [{ mode: "area_continuous", halfWidth: 200, halfHeight: 120 }]);
  for (const [index, text] of [[0, "15"], [1, "1001"]]) {
    reset();
    chooseMode(render(props), "area_continuous");
    nodes(render(props), "input")[index].props.onChange({ target: { value: text } });
    form = render(props);
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    form.props.onSubmit({ preventDefault() {} });
  }
  reset();
  chooseMode(render(props), "area_continuous");
  form = render({ ...props, targets: { ...targets, autoSkillId: undefined, combatUnavailable: "mp_insufficient" } });
  assert.equal(nodes(form, "button")[0].props.disabled, true);
  form.props.onSubmit({ preventDefault() {} });
  assert.equal(calls.length, 1);
});

const scene = { map_id: 1, character_id: 22, platforms: [], auto_skill_id: 2001005,
  hunt_supported: true, mob_filter_supported: true,
  mob_types: [{ template_id: 100100, name: "蜗牛", count: 1 }, { template_id: 100101, name: "蓝蜗牛", count: 0 }],
  character_x: 0, character_y: 0, mobs: [{ object_id: 8, template_id: 100100, x: 90, y: 0 }] };
const chooseMode = (form, value) => nodes(form, "select")[0].props.onChange({ target: { value } });
const toggle = (form, index) => nodes(nodes(form, "fieldset")[0], "input")[index].props.onChange();
const submit = (form) => nodes(form, "form")[0].props.onSubmit({ preventDefault() {} });

test("战斗默认全图复用狩猎发令，保留多选和零只类型，进度只看回执和原始投影", () => {
  reset();
  const hunt = formFixture("hunt-form");
  const calls = [];
  const view = (changes = {}, huntTab = false) => {
    const targets = parseMoveTargets({ ...scene, ...changes });
    return render({ disabled: false, targets, huntTab, run: () => assert.fail("不应发起独立区域战斗"),
      renderHunt: (selection) => hunt.render({ disabled: false, botReady: true, quick, targets, selection,
        run: (preference) => calls.push(preference) }) });
  };
  assert.equal(nodes(view(), "select")[0].props.value, "hunt");
  submit(view());
  assert.deepEqual(calls.splice(0), [{ avoidDamage: true }]);
  assert.doesNotMatch(JSON.stringify(view()), /区域半宽|区域半高|最近一只|选区内暂时/);
  assert.match(JSON.stringify(view()), /主攻怪物.*蓝蜗牛.*待刷新/);
  toggle(view(), 0);
  toggle(view(), 1);
  const temporarilyEmpty = view({ mobs: [], mob_types: [] });
  assert.match(JSON.stringify(temporarilyEmpty), /已选 2 种.*蓝蜗牛.*待刷新/);
  submit(temporarilyEmpty);
  submit(view({ mob_filter_supported: false }));
  submit(view({}, true));
  assert.deepEqual(calls, Array(2).fill({ avoidDamage: true, mobIds: "100100,100101", mapId: 1 }));
  const progress = { phase: "wait", reason: "no_matching_monsters", request_id: "new", target_id: 0,
    attacks: 4, hits: 1, skill_id: 2001005, version: 4, count: 0, mob_ids: "100101" };
  const waiting = view({ hunt: progress });
  const panel = formFixture("goal-panel");
  const status = hunt => panel.render({ goal: currentGoal(quick, parseMoveTargets({ ...scene, hunt })), ready: true });
  assert.match(JSON.stringify(status(progress)), /等待刷新.*主攻：.*蓝蜗牛/);
  assert.match(JSON.stringify(waiting), /开始全图狩猎/);
  submit(waiting);
  assert.deepEqual(calls, Array(3).fill({ avoidDamage: true, mobIds: "100100,100101", mapId: 1 }));
  const fighting = status({ ...progress, phase: "fight", reason: "nearby", tactic: "clear_path" });
  assert.match(JSON.stringify(fighting), /区内主攻 0 只.*清理挡路怪/);
});

test("区域预览只计主攻，指定实例不带模板，零只不自动解除，能力丢失或旧快照不提交", () => {
  reset();
  const calls = [];
  const view = (changes = {}) => render({ disabled: false, targets: parseMoveTargets({ ...scene, ...changes }), run: (v) => calls.push(v) });
  chooseMode(view(), "area_continuous");
  assert.match(JSON.stringify(view()), /当前选区内可见 1 只怪物/);
  toggle(view(), 1);
  assert.match(JSON.stringify(view()), /未看到主攻怪物/);
  const refreshed = view({ mobs: [{ object_id: 12, template_id: 100101, x: 5, y: 3 }] });
  assert.match(JSON.stringify(refreshed), /可见 1 只主攻怪物/);
  submit(refreshed);
  chooseMode(view(), "area_single");
  submit(view({ mob_types: [] }));
  submit(view({ map_id: 2 }));
  submit(view({ character_id: 39 }));
  submit(view({ mob_filter_supported: false }));
  chooseMode(view(), "objects");
  assert.equal(nodes(view(), "fieldset").length, 0);
  submit(view());
  assert.deepEqual(calls, [
    { mode: "area_continuous", halfWidth: 200, halfHeight: 120, mapId: 1, mobIds: "100101" },
    { mode: "area_single", halfWidth: 200, halfHeight: 120, mapId: 1, mobIds: "100101" },
    { mode: "objects", halfWidth: 200, halfHeight: 120, objectIds: "8" },
  ]);
  chooseMode(view(), "area_continuous");
  nodes(nodes(view(), "fieldset")[0], "button")[0].props.onClick();
  submit(view());
  assert.equal(calls[3].mobIds, undefined);
  const unsupported = view({ mob_filter_supported: false, hunt_supported: false });
  assert.equal(nodes(unsupported, "fieldset").length, 0);
  assert.equal(nodes(unsupported, "option").find((o) => o.props.value === "hunt").props.disabled, true);
});

test("从狩猎发令后回到战斗页保留全图选择，主攻类型最多可勾选 32 种", () => {
  reset();
  const options = { disabled: false, targets: parseMoveTargets({ ...scene,
    mob_types: Array.from({ length: 33 }, (_, i) => ({ template_id: i + 1, count: 0 })) }),
    renderHunt: (selection, showHunt) => ({ type: "test-hunt", props: { selection, showHunt } }) };
  const view = () => render(options);
  chooseMode(view(), "area_single");
  for (let i = 0; i < 32; i++) toggle(view(), i);
  const inputs = nodes(nodes(view(), "fieldset")[0], "input");
  assert.equal(inputs[0].props.disabled, false);
  assert.equal(inputs[32].props.disabled, true);
  const hunt = nodes(render({ ...options, huntTab: true }), "test-hunt")[0];
  hunt.props.showHunt();
  assert.equal(nodes(view(), "select")[0].props.value, "hunt");
  assert.equal(nodes(view(), "test-hunt")[0].props.selection.preference.mobIds.split(",").length, 32);
});
