import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import ts from "typescript";
import { parseMoveTargets } from "../lib/quick-actions.ts";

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

test("顺路清怪偏好把技能和代理射程带给提交回调", () => {
  hooks = [];
  const calls = [];
  const targets = parseMoveTargets({ map_id: 1, platforms: [
    { index: 5, left: 1, right: 2, center: 1.5, y: 3, label: "平台 5" },
  ] });
  const props = { disabled: false, targets, run: (...args) => calls.push(args) };
  let form = render(props);
  const preference = form.props.children[1];
  preference.props.children[0].props.children[0].props.onChange({ target: { checked: true } });
  form = render(props);
  const fields = form.props.children[1].props.children[1].props.children;
  fields[0].props.children[1].props.onChange({ target: { value: "4001002" } });
  fields[1].props.children[1].props.onChange({ target: { value: "90" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["platform", "5", { avoidDamage: true, skillId: 4001002, proximityRange: 90 }]]);
});
