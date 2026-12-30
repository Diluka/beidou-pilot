import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth, requireSameOrigin } from "../../../../../lib/auth.ts";
import { noStoreHeaders } from "../../../../../lib/http.ts";
import { operationFailure } from "../../../../../lib/operation-http.ts";
import { cancelOperation } from "../../../../../lib/operations.ts";

export async function POST(request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const rejected = requireAuth(request) ?? requireSameOrigin(request);
  if (rejected) return rejected;
  try {
    const { id } = await params;
    const result = await cancelOperation(id, "web");
    return NextResponse.json({ ok: true, ...result }, { status: result.interrupt ? 200 : 202, headers: noStoreHeaders });
  } catch (error) {
    return operationFailure(error);
  }
}
