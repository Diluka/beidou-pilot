import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth } from "../../../../lib/auth.ts";
import { noStoreHeaders } from "../../../../lib/http.ts";
import { operationFailure } from "../../../../lib/operation-http.ts";
import { getOperation } from "../../../../lib/operations.ts";

export async function GET(request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const { id } = await params;
    return NextResponse.json({ ok: true, ...getOperation(id, true) }, { headers: noStoreHeaders });
  } catch (error) {
    return operationFailure(error);
  }
}
