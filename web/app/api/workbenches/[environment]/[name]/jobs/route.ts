import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth } from "../../../../../../lib/auth.ts";
import { noStoreHeaders } from "../../../../../../lib/http.ts";
import { operationFailure } from "../../../../../../lib/operation-http.ts";
import { listOperations, parseOperationRole } from "../../../../../../lib/operations.ts";

export async function GET(request: NextRequest, { params }: { params: Promise<{ environment: string; name: string }> }) {
  const rejected = requireAuth(request);
  if (rejected) return rejected;
  try {
    const { environment, name } = await params;
    const role = parseOperationRole(`${environment}/${name}`);
    return NextResponse.json({ ok: true, ...listOperations(role) }, { headers: noStoreHeaders });
  } catch (error) {
    return operationFailure(error);
  }
}
