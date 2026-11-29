import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { listWorkbenches } from "@/lib/workbenches";

export async function GET(request: NextRequest) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    return NextResponse.json({ ok: true, workbenches: await listWorkbenches() }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, 500);
  }
}
