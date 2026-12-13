import { readFileSync } from "node:fs";
import ts from "typescript";
import * as quickActions from "../lib/quick-actions.ts";
import * as mapSearch from "../lib/map-search.ts";

export function formFixture(file, browser = globalThis) {
  const source = readFileSync(new URL(`../app/${file}.tsx`, import.meta.url), "utf8");
  const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } }).outputText;
  const hooks = [];
  let effect;
  let index = 0;
  const jsx = (type, props) => ({ type, props });
  const exports = {};
  new Function("exports", "window", "require", compiled)(exports, browser, (name) => {
    if (name === "react") return {
      useMemo: (calculate) => calculate(),
      useId: () => "picker",
      useEffect(callback) { effect = callback; },
      useState(initial) {
        const i = index++;
        if (hooks[i] === undefined) hooks[i] = initial;
        return [hooks[i], (value) => { hooks[i] = typeof value === "function" ? value(hooks[i]) : value; }];
      },
    };
    if (name === "react/jsx-runtime") return { jsx, jsxs: jsx, Fragment: "fragment" };
    if (name === "@/lib/quick-actions") return quickActions;
    if (name === "@/lib/map-search") return mapSearch;
    throw new Error(name);
  });
  return {
    render(props) { index = 0; return exports.default(props); },
    mountEffect() { return effect(); },
    reset() { hooks.length = 0; },
  };
}

export function nodes(node, type) {
  if (!node || typeof node !== "object") return [];
  return [...(node.type === type ? [node] : []), ...[node.props?.children].flat(Infinity).flatMap((child) => nodes(child, type))];
}
