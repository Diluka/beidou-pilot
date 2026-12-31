import assert from "node:assert/strict";
import test from "node:test";
import { formFixture, nodes } from "./form-fixture.mjs";

test("在当前分区提交已有角色，成功后清空凭据、选择工作台并提醒保存托管设置", async t => {
  const fixture = formFixture("create-workbench");
  const selected = [];
  const render = () => fixture.render({ environment: "live", onCreated: id => selected.push(id) });
  const view = render();
  const form = nodes(view, "form")[0];
  assert.equal(form.props.method, "post");
  assert.equal(nodes(view, "input").find(input => input.props.name === "password").props.type, "password");
  const fields = { name: "archer", username: "test-user", password: "private-text", characterId: "7" };
  const currentTarget = { isConnected: true, reset: t.mock.fn() };
  t.mock.method(globalThis, "FormData", function () { return new Map(Object.entries(fields)); });
  const requests = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    requests.push({ url, method: init.method, body: JSON.parse(init.body) });
    return { json: async () => ({ ok: true, workbench: { id: "live/archer" } }) };
  });
  const submitted = form.props.onSubmit({ preventDefault() {}, currentTarget });
  assert.equal(nodes(render(), "button")[0].props.disabled, true);
  await submitted;
  assert.deepEqual(requests, [{ url: "/api/workbenches", method: "POST", body: { ...fields, environment: "live", characterId: 7 } }]);
  assert.deepEqual(selected, ["live/archer"]);
  assert.equal(currentTarget.reset.mock.callCount(), 1);
  const message = nodes(render(), "p").find(p => p.props.role === "status").props.children.join("");
  assert.match(message, /live\/archer.*未启动.*托管默认全关.*保存托管设置/);
  assert.doesNotMatch(message, /test-user|private-text/);
});
