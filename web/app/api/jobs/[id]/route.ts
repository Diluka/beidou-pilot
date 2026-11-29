import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { getJob } from "@/lib/jobs";

export async function GET(request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const authError = requireAuth(request);
  if (authError) return authError;
  const { id } = await params;
  if (!/^[0-9a-f-]{36}$/.test(id)) return errorResponse(new Error("作业 ID 无效。"));
  const job = getJob(id);
  if (!job) return errorResponse(new Error("作业不存在或已过期。"), 404);
  return NextResponse.json({ ok: true, job }, { headers: noStoreHeaders });
}
