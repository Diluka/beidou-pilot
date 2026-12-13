import assert from "node:assert/strict";
import test from "node:test";
import { parseActionRequest, parseRole } from "../lib/contracts.ts";
import { parseParty, quickJobReceipt } from "../lib/quick-actions.ts";
import { actionSteps } from "../lib/workbenches.ts";

const identity = { instanceId: "client-22", characterId: 22 };
const context = { ...identity, sceneGeneration: 3, partyGeneration: 4 };

test("队伍快照必须匹配当前角色，成员可缺姓名和等级，同图候选必须有姓名", () => {
  const reply = {
    instance_id: "client-22", character_id: 22, map_id: 101, scene_generation: 3, party_generation: 4,
    role: "leader", party_id: 71, leader_id: 22, players_complete: true,
    members: [{ id: 22, name: "冬", level: 39 }, { id: 23, name: null, level: null }],
    players: [{ id: 24, name: "夏", level: null }],
  };
  assert.deepEqual(parseParty(reply, identity), {
    ...context, role: "leader", mapId: 101, partyId: 71, leaderId: 22,
    playersComplete: true, players: reply.players, members: reply.members,
  });
  for (const change of [{ instance_id: "other" }, { character_id: 23 }, { scene_generation: 0 },
    { party_generation: 0 }, { role: "other" }, { players_complete: null }, { players: [reply.members[1]] }]) {
    assert.throws(() => parseParty({ ...reply, ...change }, identity));
  }
  assert.equal(parseParty({ ...reply, role: "unknown", party_generation: 0, members: [], players: [],
    party_id: null, leader_id: null }, identity).role, "unknown");
});

test("队伍作业绑定实例、角色和两项代次，只有邀请携带目标编号", () => {
  for (const verb of ["invite", "leave", "disband"]) {
    const action = `party-${verb}`;
    const body = { action, ...context, ...(verb === "invite" ? { targetId: 24 } : {}) };
    const plan = actionSteps(parseRole("dev", "probe"), parseActionRequest(body));
    assert.equal(plan.steps.length, 1);
    assert.equal(plan.steps[0].quickReceipt, true);
    assert.deepEqual(plan.steps[0].arguments, ["dev/probe", "quick", "party", verb,
      "--instance-id", "client-22", "--character-id", "22", "--scene-generation", "3", "--party-generation", "4",
      ...(verb === "invite" ? ["--target-id", "24"] : [])]);
    for (const change of [{ name: "夏" }, { instanceId: "" }, { characterId: null }, { partyGeneration: undefined },
      { sceneGeneration: 0 }, { sceneGeneration: 1.5 }, { partyGeneration: Number.MAX_SAFE_INTEGER + 1 }]) {
      assert.throws(() => parseActionRequest({ ...body, ...change }));
    }
    for (const targetId of verb === "invite" ? [undefined, 0, 22, -1, 1.1, 2 ** 31, "24"] : [24]) {
      assert.throws(() => parseActionRequest({ ...body, targetId }));
    }
  }
});

test("队伍作业区分邀请发出和实际退队、解散，错配的成功回执无效", () => {
  for (const action of ["party-invite", "party-leave", "party-disband"] as const) {
    for (const status of ["dispatched", "completed", "accepted"]) {
      const result = quickJobReceipt({ ok: true, data: { status, message: "已处理" } }, action);
      assert.equal(!!result?.confirmed, status === (action === "party-invite" ? "dispatched" : "completed"));
    }
  }
});
