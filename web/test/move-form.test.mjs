import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import ts from "typescript";
import { parseMoveTargets } from "../lib/quick-actions.ts";

const source = readFileSync(new URL("../app/move-form.tsx", import.meta.url), "utf8");
const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } }).outputText;
let selected = "";
const jsx = (type, props) => ({ type, props });
const exports = {};
new Function("exports", "require", compiled)(exports, (name) => {
  if (name === "react") return { useState: () => [selected, (value) => { selected = value; }] };
  if (name === "react/jsx-runtime") return { jsx, jsxs: jsx, Fragment: "fragment" };
  throw new Error(`Unexpected import: ${name}`);
});
const MoveForm = exports.default;

test("移动下拉区分缺失和空列表，目标失效时选择并提交首项", () => {
  selected = "";
  const calls = [];
  const render = (targets) => MoveForm({ disabled: false, targets, run: (...args) => calls.push(args) });
  let form = render(null);
  assert.equal(form.props.children[0].props.children[0].props.children, "等待当前地图对象发布…");
  form = render(parseMoveTargets({ map_id: 1, platforms: [] }));
  assert.equal(form.props.children[0].props.children[1].props.children, "当前地图没有可选对象");
  assert.equal(form.props.children[1].props.disabled, true);
  const first = parseMoveTargets({ map_id: 1, platforms: [], npcs: [{ name: "甲", label: "甲" }, { name: "乙", label: "乙" }] });
  form = render(first);
  form.props.children[0].props.onChange({ target: { value: "npc:乙" } });
  form = render(first);
  assert.equal(form.props.children[0].props.value, "npc:乙");
  const next = parseMoveTargets({ map_id: 1, platforms: [], npcs: [{ name: "甲", label: "甲" }] });
  form = render(next);
  assert.equal(form.props.children[0].props.value, "npc:甲");
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["npc", "甲"]]);
});
