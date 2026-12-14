import assert from "node:assert/strict";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import { formFixture, nodes } from "./form-fixture.mjs";

const quick = { instanceId: "run-11", characterId: 11, runId: "run", mapId: 100, hp: 200 };
const context = { sceneGeneration: 7, partyGeneration: 2 };
const solo = { ...context, instanceId: "run-11", characterId: 11, role: "none", partyId: null, leaderId: null, members: [], mapId: 100,
  players: [{ id: 31, name: "星星", level: 42 }], playersComplete: true };
const leader = { ...solo, role: "leader", partyId: 96, leaderId: 11,
  members: [{ id: 11, name: "秋叶", level: 27 }, { id: 12, name: null, level: null }] };

async function panel(t, initial = solo) {
  const actions = [];
  let current = initial;
  let poll;
  let confirmed = false;
  const requests = [];
  t.mock.method(globalThis, "fetch", async (url) => {
    requests.push(url);
    return { ok: !!current, json: async () => current ? { party: current } : { error: { message: "请更新客户端" } } };
  });
  const fixture = formFixture("party-panel", {
    setTimeout(callback) { poll = callback; },
    clearTimeout() { poll = null; },
    confirm() { return confirmed; },
  });
  const render = (disabled = false) => fixture.render({ endpoint: "/dev/test", quick, disabled, run: (body) => actions.push(body) });
  render();
  t.after(fixture.mountEffect());
  await setImmediate();
  assert.deepEqual(requests, ["/dev/test/party"]);
  return {
    actions, render,
    async refresh(next) { current = next; await poll(); },
    choose() { nodes(render(), "select")[0].props.onChange({ target: { value: "31" } }); },
    confirm() { confirmed = true; },
    buttons: () => nodes(render(), "button").map((button) => button.props),
  };
}

test("无队时只能从同图列表选人，选择不提交，点击邀请只发送编号和当前上下文", async (t) => {
  const page = await panel(t);
  assert.equal(nodes(page.render(), "input").length, 0);
  assert.equal(nodes(page.render(), "option")[1].props.children.join(""), "星星 · #31");
  assert.equal(page.buttons()[0].disabled, true);
  page.choose();
  await page.refresh({ ...solo });
  assert.deepEqual(page.actions, []);
  assert.equal(page.buttons()[0].disabled, false);
  assert.equal(nodes(page.render(true), "button")[0].props.disabled, true);
  page.buttons()[0].onClick();
  assert.deepEqual(page.actions, [{ action: "party-invite", targetId: 31, ...context }]);
  assert.equal(page.buttons()[0].disabled, true);
});

test("实例或角色变化、玩家离开、换图、同图重入、队伍变化、列表不全及读取失败都清除已选目标", async (t) => {
  const page = await panel(t);
  for (const change of [{ instanceId: "new" }, { characterId: 12 }, { players: [] }, { mapId: 101 }, { sceneGeneration: 8 }, { partyGeneration: 3 },
    { playersComplete: false }, { role: "unknown" }, null]) {
    page.choose();
    await page.refresh(change && { ...solo, ...change });
    assert.ok(page.buttons().every((button) => button.disabled));
    if (change?.instanceId || change?.characterId || change?.mapId) assert.match(page.render().props.children.join(""), /不符/);
    if (!change) assert.match(page.render().props.children.join(""), /请更新客户端/);
    await page.refresh(solo);
    assert.equal(page.buttons()[0].disabled, true);
  }
});

test("普通成员只可退队，队长可邀请或二次确认解散；满员、列表不全不影响解散", async (t) => {
  const page = await panel(t, { ...leader, role: "member", leaderId: 12, playersComplete: false });
  assert.equal(nodes(page.render(), "li").length, 2);
  assert.equal(nodes(page.render(), "select").length, 0);
  assert.deepEqual(page.buttons().map((button) => button.children), ["退出队伍"]);
  page.buttons()[0].onClick();
  assert.deepEqual(page.actions, [{ action: "party-leave", ...context }]);
  await page.refresh(leader);
  assert.deepEqual(page.buttons().map((button) => button.children), ["邀请入队", "解散队伍"]);
  page.buttons()[1].onClick();
  assert.equal(page.actions.length, 1);
  for (const change of [{ playersComplete: false }, { members: Array.from({ length: 6 }, (_, i) => ({ id: i + 11 })) }]) {
    await page.refresh({ ...leader, ...change });
    assert.deepEqual(page.buttons().map((button) => button.children), ["解散队伍"]);
  }
  page.confirm();
  page.buttons()[0].onClick();
  assert.deepEqual(page.actions.at(-1), { action: "party-disband", ...context });
});
