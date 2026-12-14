import test from "node:test";
import assert from "node:assert/strict";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const role = { id: "dev/archer", environment: "dev", name: "archer", status: "stopped", running: false };

test("运行中、状态未知或作业未结束时，不允许重建或删除", () => {
  for (const props of [{ role, busy: true }, { role: { ...role, running: true } }, { role: { ...role, status: "error" } }]) {
    const view = formFixture("workbench-maintenance").render(props);
    for (const action of ["重建工作台", "删除工作台"]) {
      assert.ok(nodes(view, "button").find(button => button.props.children === action).props.disabled);
    }
  }
});

test("删除需要输入当前行名称，并显示可恢复的归档位置", async t => {
  const page = formFixture("workbench-maintenance");
  const complete = t.mock.fn();
  const render = () => page.render({ role, onComplete: complete });
  const button = label => nodes(render(), "button").find(node => node.props.children === label).props;
  const fetch = t.mock.method(globalThis, "fetch", async () => ({ json: async () => ({
    ok: true, action: "archive", backup: ".trash/sample/dev/archer", changes: ["工作台已归档"],
  }) }));
  button("删除工作台").onClick();
  const input = nodes(render(), "input")[0];
  input.props.onChange({ target: { value: "Archer" } });
  assert.equal(button("确认删除").disabled, true);
  assert.equal(fetch.mock.callCount(), 0);
  input.props.onChange({ target: { value: "archer" } });
  button("确认删除").onClick();
  await setImmediate();
  const [url, init] = fetch.mock.calls[0].arguments;
  assert.equal(url, "/api/workbenches/dev/archer/maintenance");
  assert.deepEqual(JSON.parse(init.body), { action: "archive", confirmation: "archer" });
  assert.equal(complete.mock.calls[0].arguments[0], "archive");
  assert.equal(nodes(render(), "code")[0].props.children, ".trash/sample/dev/archer");
});
