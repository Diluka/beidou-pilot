import assert from "node:assert/strict";
import test from "node:test";
import { preferredWorkbench, type WorkbenchEnvironment } from "../lib/workbench-selection.ts";

const workbenches = [
  { id: "live/alpha", environment: "live" as const },
  { id: "live/beta", environment: "live" as const },
  { id: "dev/probe", environment: "dev" as const },
];

function select(selectedId: string, environment: WorkbenchEnvironment) {
  return preferredWorkbench(workbenches, selectedId, environment);
}

test("工作台选择默认使用目标分区并保留仍存在的角色", () => {
  assert.equal(select("", "live")?.id, "live/alpha");
  assert.equal(select("live/beta", "live")?.id, "live/beta");
  assert.equal(select("missing", "live")?.id, "live/alpha");
});

test("目标分区意图不被其他分区的角色覆盖", () => {
  assert.equal(select("", "dev")?.id, "dev/probe");
  assert.equal(select("live/alpha", "dev")?.id, "dev/probe");
  assert.equal(preferredWorkbench(workbenches.filter((item) => item.environment === "live"), "", "dev"), null);
  assert.equal(preferredWorkbench(workbenches.filter((item) => item.environment === "dev"), "", "live"), null);
});
