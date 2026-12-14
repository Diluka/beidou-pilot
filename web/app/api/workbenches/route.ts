import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth, requireSameOrigin } from "../../../lib/auth.ts";
import { createWorkbench, parseCreation, WorkbenchExistsError } from "../../../lib/create-workbench.ts";
import { errorResponse, noStoreHeaders, PayloadTooLargeError, readJsonBody } from "../../../lib/http.ts";
import { listWorkbenches } from "../../../lib/workbenches.ts";

export async function GET(request: NextRequest) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    return NextResponse.json({ ok: true, workbenches: await listWorkbenches() }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, 500);
  }
}

export async function POST(request: NextRequest) {
  const rejected = requireAuth(request) ?? requireSameOrigin(request);
  if (rejected) return rejected;
  let body: unknown;
  try {
    body = await readJsonBody(request, 8192);
  } catch (error) {
    // JSON 解析异常可能包含原始凭据片段。
    if (error instanceof PayloadTooLargeError) return errorResponse(error, 413);
    return errorResponse(new Error("请提交有效的 JSON。"));
  }
  let creation;
  try {
    creation = parseCreation(body);
  } catch (error) {
    return errorResponse(error);
  }
  try {
    const workbench = await createWorkbench(creation);
    return NextResponse.json({ ok: true, workbench }, { status: 201, headers: noStoreHeaders });
  } catch (error) {
    if (error instanceof WorkbenchExistsError) return errorResponse(error, 409);
    return errorResponse(new Error("创建失败，请检查宿主工作台目录权限和机器人安装工具。"), 500);
  }
}
