import assert from "node:assert/strict";
import test from "node:test";
import { PayloadTooLargeError, readJsonBody } from "../lib/http.ts";

test("JSON 请求体在无 Content-Length 时仍执行字节上限", async () => {
  const request = new Request("http://localhost/action", {
    method: "POST",
    body: JSON.stringify({ value: "x".repeat(32) }),
  });
  assert.equal(request.headers.get("content-length"), null);
  await assert.rejects(readJsonBody(request, 16), PayloadTooLargeError);
});

test("JSON 请求体在上限内完成解析", async () => {
  const request = new Request("http://localhost/action", {
    method: "POST",
    body: JSON.stringify({ action: "close" }),
  });
  assert.deepEqual(await readJsonBody(request, 128), { action: "close" });
});
