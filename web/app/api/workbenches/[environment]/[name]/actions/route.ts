import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth, requireSameOrigin } from "../../../../../../lib/auth.ts";
import { noStoreHeaders, readJsonBody } from "../../../../../../lib/http.ts";
import { operationFailure } from "../../../../../../lib/operation-http.ts";
import { parseOperationRole, submitOperation } from "../../../../../../lib/operations.ts";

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
    const role = parseOperationRole(`${environment}/${name}`);
    const result = await submitOperation(role, await readJsonBody(request, 8192), "web");
    return NextResponse.json({ ok: true, ...result }, { status: result.interrupt ? 200 : 202, headers: noStoreHeaders });
  } catch (error) {
    return operationFailure(error);
  }
}
