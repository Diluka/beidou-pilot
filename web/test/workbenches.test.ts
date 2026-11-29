import assert from "node:assert/strict";
import test from "node:test";
import { parseRole } from "../lib/contracts.ts";
import { actionSteps } from "../lib/workbenches.ts";

process.env.BEIDOU_REPOSITORY_ROOT = "/srv/beidou-pilot";
const role = parseRole("dev", "probe");

test("重建使用工作台的一等 rebuild 命令并固定 ref", () => {
  const plan = actionSteps(role, { action: "rebuild", ref: "feature/web" });
  assert.equal(plan.steps.length, 1);
  assert.equal(plan.steps[0]?.program, "/srv/beidou-pilot/workbenches/workbench");
  assert.deepEqual(plan.steps[0]?.arguments, ["dev/probe", "rebuild", "--ref", "feature/web"]);
});

test("CLI 参数以数组传入，不经过 shell", () => {
  const plan = actionSteps(role, {
    action: "cli",
    commandLine: "snapshot; close",
    arguments: ["snapshot;", "close"],
  });
  assert.deepEqual(plan.steps[0]?.arguments, ["dev/probe", "snapshot;", "close"]);
});

test("机器人快捷指令只调用 botctl 邮箱入口", () => {
  const plan = actionSteps(role, { action: "bot", kind: "follow", target: "owner", ttl: 10 });
  assert.equal(plan.steps[0]?.program, "/srv/beidou-pilot/tools/botctl");
  assert.deepEqual(plan.steps[0]?.arguments, [
    "send",
    "dev/probe",
    "--kind",
    "follow",
    "--ttl",
    "10",
    "--target",
    "owner",
  ]);
});
