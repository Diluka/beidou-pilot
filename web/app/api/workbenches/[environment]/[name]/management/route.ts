import { NextRequest, NextResponse } from "next/server";
import { requireAuth, requireSameOrigin } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders, PayloadTooLargeError, readJsonBody } from "@/lib/http";
import { managementSettings } from "@/lib/bot-state";

type Context = { params: Promise<{ environment: string; name: string }> };

async function settings(request: NextRequest, { params }: Context) {
  const save = request.method === "POST";
  const denied = requireAuth(request) || (save && requireSameOrigin(request));
  if (denied) return denied;
  try {
    const { environment, name } = await params;
    const role = parseRole(environment, name);
    const settings = await managementSettings(role, save ? await readJsonBody(request, 4096) : undefined);
    return NextResponse.json({ ok: true, settings }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, error instanceof PayloadTooLargeError ? 413 : 400);
  }
}

export { settings as GET, settings as POST };
