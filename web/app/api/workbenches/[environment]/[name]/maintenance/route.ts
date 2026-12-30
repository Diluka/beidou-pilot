import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth, requireSameOrigin } from "../../../../../../lib/auth.ts";
import { parseRole } from "../../../../../../lib/contracts.ts";
import { errorResponse, noStoreHeaders, PayloadTooLargeError, readJsonBody } from "../../../../../../lib/http.ts";
import { withMaintenance } from "../../../../../../lib/jobs.ts";
import { maintainWorkbench } from "../../../../../../lib/bot-state.ts";

export async function POST(request: NextRequest, { params }: { params: Promise<{ environment: string; name: string }> }) {
  const denied = requireAuth(request) ?? requireSameOrigin(request);
  if (denied) return denied;
  try {
    const { environment, name } = await params;
    const role = parseRole(environment, name);
    const body = await readJsonBody(request, 1024);
    if (!body || typeof body !== "object" || !("action" in body) ||
        (body.action !== "archive" && body.action !== "repair")) throw new Error("请选择重建或删除工作台。");
    const action = body.action;
    if (action === "archive" && (!("confirmation" in body) || body.confirmation !== role.name)) {
      throw new Error("确认名称与要删除的工作台不符。");
    }
    const { backup, changes } = await withMaintenance(role.id, () => maintainWorkbench(role, action));
    return NextResponse.json({ ok: true, action, backup, changes }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, error instanceof PayloadTooLargeError ? 413 : 400);
  }
}
