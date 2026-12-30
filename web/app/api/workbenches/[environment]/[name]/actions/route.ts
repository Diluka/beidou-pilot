import { NextRequest, NextResponse } from "next/server";
import { requireAuth, requireSameOrigin } from "@/lib/auth";
import { parseActionRequest, parseRole } from "@/lib/contracts";
import { errorResponse, PayloadTooLargeError, readJsonBody } from "@/lib/http";
import { startJob } from "@/lib/jobs";
import { actionSteps } from "@/lib/workbenches";

export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  const originError = requireSameOrigin(request);
  if (originError) return originError;
  try {
    const { environment, name } = await params;
    const role = parseRole(environment, name);
    const requestBody = parseActionRequest(await readJsonBody(request, 8192));
    const plan = actionSteps(role, requestBody);
    const respondAsync = request.headers.get("Prefer") === "respond-async";
    const result = await startJob(role.id, requestBody.action, plan.label, plan.steps, respondAsync);
    return NextResponse.json({ ok: true, ...result }, { status: result.interrupt ? 200 : 202 });
  } catch (error) {
    const status = error instanceof PayloadTooLargeError ? 413 : error instanceof Error && error.message.includes("已有运行中的") ? 409 : 400;
    return errorResponse(error, status);
  }
}
