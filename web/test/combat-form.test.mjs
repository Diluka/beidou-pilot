import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import ts from "typescript";
import * as quickActions from "../lib/quick-actions.ts";

const source = readFileSync(new URL("../app/combat-form.tsx", import.meta.url), "utf8");
const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } }).outputText;
let hooks = [], index = 0;
const jsx = (type, props) => ({ type, props });
const exports = {};
new Function("exports", "require", compiled)(exports, (name) => {
  if (name === "react") return { useState: (initial) => { const i = index++; if (hooks[i] === undefined) hooks[i] = initial; return [hooks[i], (value) => { hooks[i] = value; }]; } };
  if (name === "react/jsx-runtime") return { jsx, jsxs: jsx, Fragment: "fragment" };
  if (name === "@/lib/quick-actions") return quickActions;
  throw new Error(name);
});
function render(props) { index = 0; return exports.default(props); }
function nodes(node, type) {
  if (!node || typeof node !== "object") return [];
  return [...(node.type === type ? [node] : []), ...[node.props?.children].flat(Infinity).flatMap((child) => nodes(child, type))];
}
test("指定怪物保留显式技能与 HP，自动模式不传技能", () => {
  hooks = [];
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
  hooks = [];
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
    hooks = [];
    nodes(render(props), "input")[index].props.onChange({ target: { value: text } });
    form = render(props);
    assert.equal(nodes(form, "button")[0].props.disabled, true);
    form.props.onSubmit({ preventDefault() {} });
  }
  hooks = [];
  form = render({ ...props, targets: { ...targets, autoSkillId: undefined, combatUnavailable: "mp_insufficient" } });
  assert.equal(nodes(form, "button")[0].props.disabled, true);
  form.props.onSubmit({ preventDefault() {} });
  assert.equal(calls.length, 1);
});
