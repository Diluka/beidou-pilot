import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import ts from "typescript";
import * as quickActions from "../lib/quick-actions.ts";
import * as mapSearch from "../lib/map-search.ts";
import * as botReadiness from "../lib/bot-readiness.ts";
import * as idleFeedback from "../lib/idle-feedback.ts";
import * as workbenchSelection from "../lib/workbench-selection.ts";
import * as management from "../lib/management.ts";

export function formFixture(file, browser = globalThis) {
  const source = readFileSync(new URL(`../app/${file}.tsx`, import.meta.url), "utf8");
  const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } }).outputText;
  const hooks = [];
  const effects = [];
  let index = 0;
  const jsx = (type, props) => ({ type, props });
  const exports = {};
  function load(name) {
    if (name === "react") return {
      useMemo: (calculate) => calculate(),
      useCallback: (callback) => callback,
      useRef(initial) { return hooks[index++] ??= { current: initial }; },
      useId: () => "picker",
      useEffect(callback) { effects.push(callback); },
      useState(initial) {
        const i = index++;
        if (hooks[i] === undefined) hooks[i] = initial;
        return [hooks[i], (value) => { hooks[i] = typeof value === "function" ? value(hooks[i]) : value; }];
      },
    };
    if (name === "react/jsx-runtime") return { jsx, jsxs: jsx, Fragment: "fragment" };
    if (name === "@/lib/quick-actions") return quickActions;
    if (name === "@/lib/map-search") return mapSearch;
    if (name === "@/lib/bot-readiness") return botReadiness;
    if (name === "@/lib/idle-feedback") return idleFeedback;
    if (name === "@/lib/workbench-selection") return workbenchSelection;
    if (name === "@/lib/management") return management;
    if (name === "@/lib/hunt-supplies") return createRequire(import.meta.url)("../lib/hunt-supplies.ts");
    if (name === "@/lib/hunt-brush") return createRequire(import.meta.url)("../lib/hunt-brush.ts");
    if (file === "hunt-analysis") {
      if (["./hunts/timeline", "./hunts/supplies"].includes(name)) return { default: name };
      if (name === "./format" || name === "./hunts/format") return createRequire(import.meta.url)("../app/hunts/format.ts");
      if (["./hunts/details", "./hunts/comparison"].includes(name)) {
        const code = readFileSync(new URL(`../app/${name}.tsx`, import.meta.url), "utf8");
        const { outputText } = ts.transpileModule(code, { compilerOptions: { module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX } });
        const api = {};
        new Function("exports", "require", outputText)(api, load);
        return api;
      }
    }
    if (name === "./tactics-panel") return { TacticsPanel: name };
    if (name === "socket.io-client") return { io: () => ({ connected: false, on() {}, disconnect() {} }) };
    if (name === "./use-coop-view") {
      const hook = readFileSync(new URL("../app/use-coop-view.ts", import.meta.url), "utf8");
      const { outputText } = ts.transpileModule(hook, { compilerOptions: { module: ts.ModuleKind.CommonJS } });
      const api = {};
      new Function("exports", "require", "setTimeout", "clearTimeout", outputText)(api, load, browser.setTimeout, browser.clearTimeout);
      return api;
    }
    if (file === "dashboard" && name.startsWith("./")) return { default: name };
    throw new Error(name);
  }
  new Function("exports", "window", "require", compiled)(exports, browser, load);
  return {
    render(props) { index = effects.length = 0; return exports.default(props); },
    mountEffect(position = -1) { return effects.at(position)(); },
    reset() { hooks.length = 0; },
  };
}

export function nodes(node, type) {
  if (!node || typeof node !== "object") return [];
  return [...(node.type === type ? [node] : []), ...[node.props?.children].flat(Infinity).flatMap((child) => nodes(child, type))];
}
