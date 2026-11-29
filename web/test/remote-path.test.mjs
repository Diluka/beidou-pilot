import assert from "node:assert/strict";
import test from "node:test";
import { expectedOrigin, parseRemotePath } from "../lib/remote-path.mjs";

test("远程控制路径只接受有效工作台", () => {
  assert.equal(parseRemotePath("/api/workbenches/dev/probe/remote"), "dev/probe");
  assert.equal(parseRemotePath("/api/workbenches/live/role-1/remote?ignored=1"), "live/role-1");
  assert.equal(parseRemotePath("/api/workbenches/test/probe/remote"), null);
  assert.equal(parseRemotePath("/api/workbenches/dev/%2e%2e/remote"), null);
  assert.equal(parseRemotePath("/api/workbenches/dev/probe/status"), null);
  assert.equal(parseRemotePath("http://[::1"), null);
});

test("远程控制来源使用代理声明的协议和原始 Host", () => {
  assert.equal(expectedOrigin({ headers: { host: "console.example", "x-forwarded-proto": "https" } }), "https://console.example");
  assert.equal(expectedOrigin({ headers: { host: "127.0.0.1:3081" } }), "http://127.0.0.1:3081");
  assert.equal(
    expectedOrigin({ headers: { host: "console.example", "x-forwarded-proto": "https, http" } }),
    "https://console.example",
  );
});
