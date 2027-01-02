import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import ts from "typescript";
import * as quickActions from "../lib/quick-actions.ts";
import { formFixture } from "./form-fixture.mjs";

const { parseMoveTargets } = quickActions;

const source = readFileSync(new URL("../app/move-form.tsx", import.meta.url), "utf8");
const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } }).outputText;
let hooks = [];
let hookIndex = 0;
const jsx = (type, props) => ({ type, props });
const exports = {};
new Function("exports", "require", compiled)(exports, (name) => {
  if (name === "react") {
    return {
      useState: (initial) => {
        const index = hookIndex++;
        if (hooks[index] === undefined) hooks[index] = initial;
        return [hooks[index], (value) => { hooks[index] = value; }];
      },
    };
  }
  if (name === "react/jsx-runtime") return { jsx, jsxs: jsx, Fragment: "fragment" };
  if (name === "@/lib/quick-actions") return quickActions;
  throw new Error(`Unexpected import: ${name}`);
});
const MoveForm = exports.default;

function render(props) {
  hookIndex = 0;
  return MoveForm(props);
}

test("移动下拉区分缺失和空列表，目标失效时选择并提交首项", () => {
  hooks = [];
  const calls = [];
  const props = { disabled: false, run: (...args) => calls.push(args) };
  let form = render({ ...props, targets: null });
  assert.equal(form.props.children[0].props.children[0].props.children, "等待当前地图对象发布…");
  form = render({ ...props, targets: parseMoveTargets({ map_id: 1, platforms: [] }) });
  assert.equal(form.props.children[0].props.children[1].props.children, "当前地图没有可选对象");
  assert.equal(form.props.children[2].props.disabled, true);
  const first = parseMoveTargets({ map_id: 1, platforms: [], npcs: [{ name: "甲", label: "甲" }, { name: "乙", label: "乙" }] });
  form = render({ ...props, targets: first });
  form.props.children[0].props.onChange({ target: { value: "npc:乙" } });
  form = render({ ...props, targets: first });
  assert.equal(form.props.children[0].props.value, "npc:乙");
  const next = parseMoveTargets({ map_id: 1, platforms: [], npcs: [{ name: "甲", label: "甲" }] });
  form = render({ ...props, targets: next });
  assert.equal(form.props.children[0].props.value, "npc:甲");
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["npc", "甲"]]);
});

function nodes(node, type) {
  if (!node || typeof node !== "object") return [];
  return [...(node.type === type ? [node] : []), ...[node.props?.children].flat(Infinity).flatMap((child) => nodes(child, type))];
}

const scene = {
  map_id: 1, platforms: [{ index: 5, label: "平台 5" }],
  skills: [{ id: 4001344, name: "双飞斩", level: 16 }], auto_skill_id: 4001344,
};

test("移动的沿途防御不展示狩猎群攻，单体不可用时只赶路", () => {
  hooks = [];
  const calls = [];
  const targets = parseMoveTargets({ ...scene, hunt_loadout_supported: true, auto_skill_id: undefined,
    combat_unavailable: "no_attack_skill", auto_area_skill_id: 1001005,
    skills: [{ id: 1001005, name: "群体攻击", level: 10, kind: "area" }],
  });
  const props = { targets, disabled: false, run: (...args) => calls.push(args) };
  nodes(render(props), "input")[0].props.onChange({ target: { checked: true } });
  const form = render(props);
  assert.doesNotMatch(JSON.stringify(form), /群体攻击/);
  assert.match(JSON.stringify(form), /只赶路/);
  form.props.onSubmit({ preventDefault() {} });
  nodes(form, "select")[1].props.onChange({ target: { value: "1001005" } });
  render(props).props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["platform", "5", { avoidDamage: true }]]);
});

test("移动预览自动技能，手选传技能 ID，取消勾选后只走", () => {
  hooks = [];
  const calls = [];
  const props = { disabled: false, targets: parseMoveTargets(scene), run: (...args) => calls.push(args) };
  nodes(render(props), "input")[0].props.onChange({ target: { checked: true } });
  let form = render(props);
  assert.match(JSON.stringify(form), /自动选择 · 双飞斩/);
  assert.match(JSON.stringify(form), /前方挡路怪.*优先到达.*不保证无伤/);
  form.props.onSubmit({ preventDefault() {} });
  nodes(form, "select")[1].props.onChange({ target: { value: "4001344" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  nodes(form, "input")[0].props.onChange({ target: { checked: false } });
  render(props).props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [
    ["platform", "5", { avoidDamage: true }],
    ["platform", "5", { avoidDamage: true, skillId: 4001344 }],
    ["platform", "5"],
  ]);
});

test("护航技能暂缺魔力、生命或弹药时仍可指定并前往，自动普攻不替换手选技能", () => {
  for (const reason of ["mp_insufficient", "hp_insufficient", "projectile_ammo_unverified"]) {
    hooks = [];
    const calls = [];
    const targets = parseMoveTargets({ ...scene, auto_skill_id: 0, skills: [{ ...scene.skills[0], unavailable_reason: reason }] });
    const props = { disabled: false, targets, run: (...args) => calls.push(args) };
    nodes(render(props), "input")[0].props.onChange({ target: { checked: true } });
    const select = nodes(render(props), "select")[1];
    assert.equal(nodes(select, "option").find(item => item.props.value === "4001344").props.disabled, false);
    select.props.onChange({ target: { value: "4001344" } });
    const form = render(props);
    assert.equal(nodes(form, "button")[0].props.disabled, false);
    assert.match(JSON.stringify(form), /只赶路/);
    assert.doesNotMatch(JSON.stringify(form), /改为自动选择/);
    form.props.onSubmit({ preventDefault() {} });
    assert.deepEqual(calls, [["platform", "5", { avoidDamage: true, skillId: 4001344 }]]);
  }
});

test("手选技能不匹配或消失时阻止前往；改自动后即使暂时只能赶路也可提交", () => {
  hooks = [];
  const calls = [];
  const props = { disabled: false, targets: parseMoveTargets(scene), run: (...args) => calls.push(args) };
  nodes(render(props), "input")[0].props.onChange({ target: { checked: true } });
  nodes(render(props), "select")[1].props.onChange({ target: { value: "4001344" } });
  for (const skills of [[{ ...scene.skills[0], unavailable_reason: "weapon_mismatch" }], []]) {
    const form = render({ ...props, targets: parseMoveTargets({ ...scene, skills, auto_skill_id: 0 }) });
    const select = nodes(form, "select")[1];
    assert.match(JSON.stringify(select), /自动选择 · 普攻/);
    assert.equal(nodes(select, "option").find((item) => item.props.value === "4001344").props.disabled, true);
    assert.match(JSON.stringify(form), /改为自动选择/);
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    form.props.onSubmit({ preventDefault() {} });
  }
  const noMp = { ...props, targets: parseMoveTargets({ ...scene, skills: [], auto_skill_id: undefined, combat_unavailable: "mp_insufficient" }) };
  nodes(render(noMp), "select")[1].props.onChange({ target: { value: "" } });
  const form = render(noMp);
  assert.match(JSON.stringify(form), /魔力不足.*只赶路/);
  assert.equal(nodes(form, "button")[0].props.disabled, false);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["platform", "5", { avoidDamage: true }]]);
});

test("沿途反馈来自运行状态，空路和等待不误报攻击，目标掉血不等同于击杀", () => {
  hooks = [];
  for (const [phase, reason, message] of [
    ["travelling", "route_clear", /赶路.*前方暂无挡路怪/],
    ["travelling", "movement_priority", /优先移动/],
    ["travelling", "mp_insufficient", /魔力不足/],
    ["waiting_position", "projectile_stance_settling", /等待角色站稳/],
    ["waiting_position", "out_of_range_x", /横向射程/],
    ["engaged", "waiting_hit", /等待攻击结果.*双飞斩.*蓝蜗牛.*已请求攻击 2 次.*观察到目标掉血 1 次/],
  ]) {
    const engaged = phase === "engaged";
    const targets = parseMoveTargets({ ...scene, mobs: [{ object_id: 7, label: "蓝蜗牛" }],
      escort: { phase, reason, request_id: "moving", skill_id: engaged ? 4001344 : 0,
        target_id: engaged ? 7 : 0, attacks: engaged ? 2 : 0, hits: engaged ? 1 : 0 },
    });
    const goal = quickActions.currentGoal({ mapId: 1, characterId: 22 }, targets);
    const status = formFixture("goal-panel").render({ goal, ready: true });
    assert.doesNotMatch(JSON.stringify(render({ disabled: true, targets })), /已请求攻击|正在赶路/);
    const text = JSON.stringify(status);
    assert.match(text, message);
    assert.doesNotMatch(text, /0 次|击杀/);
  }
});
