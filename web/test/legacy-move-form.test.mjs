import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import ts from "typescript";

const source = readFileSync(new URL("../app/legacy-move-form.tsx", import.meta.url), "utf8");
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
const LegacyMoveForm = exports.default;

function render(props) {
  hookIndex = 0;
  return LegacyMoveForm(props);
}

test("旧版目的地移动：地图 ID、NPC 名称与地点名都映射到 quick move", () => {
  hooks = [];
  const calls = [];
  const props = { disabled: false, run: (...args) => calls.push(args) };
  let form = render(props);
  assert.equal(form.props.children[0].props.value, "map");
  assert.equal(form.props.children[2].props.disabled, true);
  form.props.children[1].props.onChange({ target: { value: "100000000" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls, [["map", "100000000"]]);

  hooks = [];
  form = render(props);
  form.props.children[0].props.onChange({ target: { value: "npc" } });
  form = render(props);
  form.props.children[1].props.onChange({ target: { value: " 导师 " } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[1], ["npc", "导师"]);

  hooks = [];
  form = render(props);
  form.props.children[0].props.onChange({ target: { value: "point" } });
  form = render(props);
  form.props.children[1].props.onChange({ target: { value: "安全地段" } });
  form = render(props);
  form.props.onSubmit({ preventDefault() {} });
  assert.deepEqual(calls[2], ["point", "安全地段"]);
});
