import { NextResponse } from "next/server.js";
import { noStoreHeaders, PayloadTooLargeError } from "./http.ts";
import { OperationError } from "./operations.ts";

export function operationFailure(error: unknown) {
  const { code, message, status } = error instanceof OperationError ? error
    : error instanceof PayloadTooLargeError ? new OperationError("invalid_request", error.message, 413)
    : error instanceof SyntaxError ? new OperationError("invalid_request", "请求正文必须是有效的 JSON。")
    : new OperationError("internal_error", "操作状态不明，请查询工作台作业，不要重复提交。", 500);
  return NextResponse.json({ ok: false, error: { code, message } }, { status, headers: noStoreHeaders });
}
