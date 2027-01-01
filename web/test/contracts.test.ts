import assert from "node:assert/strict";
import test from "node:test";
import { parseActionRequest, parseCommandLine, parseRole, parseSourceRef } from "../lib/contracts.ts";

test("角色边界只接受两个分区和单段安全名称", () => {
  assert.deepEqual(parseRole("dev", "movement-probe"), {
    environment: "dev",
    name: "movement-probe",
    id: "dev/movement-probe",
  });
  for (const [environment, name] of [
    ["prod", "role"],
    ["dev", ".."],
    ["dev", "role/name"],
    ["live", ""],
  ]) {
    assert.throws(() => parseRole(environment, name));
  }
});

test("ref 接受本地分支、标签和提交，不接受 revision 表达式", () => {
  assert.equal(parseSourceRef(undefined), "main");
  assert.equal(parseSourceRef("feature/web-console"), "feature/web-console");
  assert.equal(parseSourceRef("5b31d68156b3"), "5b31d68156b3");
  for (const value of ["-main", "main^{tree}", "main~1", "main@{1}", "a b", "../main"]) {
    assert.throws(() => parseSourceRef(value));
  }
});

test("CLI 文本只分词，不执行 shell 语法", () => {
  assert.deepEqual(parseCommandLine('inspect item "2000000"'), ["inspect", "item", "2000000"]);
  assert.deepEqual(parseCommandLine("dialog select '接受 任务'"), ["dialog", "select", "接受 任务"]);
  assert.deepEqual(parseCommandLine("snapshot; close"), ["snapshot;", "close"]);
  assert.throws(() => parseCommandLine("snapshot\nclose"));
  assert.throws(() => parseCommandLine("preview"));
  assert.throws(() => parseCommandLine("dialog 'unfinished"));
});

test("动作请求在 HTTP 边界完成结构化校验", () => {
  assert.deepEqual(parseActionRequest({ action: "rebuild", ref: "main" }), { action: "rebuild", ref: "main" });
  assert.deepEqual(parseActionRequest({ action: "click", x: 1919, y: 1079 }), {
    action: "click",
    x: 1919,
    y: 1079,
    double: false,
  });
  assert.throws(() => parseActionRequest({ action: "click", x: 1920, y: 0 }));
  assert.throws(() => parseActionRequest({ action: "bot", kind: "follow", ttl: 10 }));
  assert.throws(() => parseActionRequest({ action: "bot", kind: "follow", target: "x".repeat(65), ttl: 10 }));
  for (const kind of ["kpq", "lpq"]) {
    assert.deepEqual(parseActionRequest({ action: "bot", kind, ttl: 0 }), { action: "bot", kind, ttl: 10 });
    assert.throws(() => parseActionRequest({ action: "bot", kind, target: "leader", ttl: 10 }));
  }
  for (const kind of ["hunt", "stop", "stay"]) assert.throws(() => parseActionRequest({ action: "bot", kind }));
  assert.throws(() => parseActionRequest({ action: "bot", kind: "status", target: "leader" }));
  assert.deepEqual(parseActionRequest({ action: "bot-start", seconds: 15 }), { action: "bot-start", seconds: 15 });
  for (const seconds of [0, -1, 0.0001, 4294967.296, Infinity, null, "1"]) {
    assert.throws(() => parseActionRequest({ action: "bot-start", seconds }));
  }
  assert.throws(() => parseActionRequest({ action: "bot-start", path: "other.lua" }));
  assert.throws(() => parseActionRequest({ action: "close", ref: "main" }));
});
