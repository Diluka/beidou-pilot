import { NextRequest, NextResponse } from "next/server";
import { requireAuth, requireSameOrigin } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders, PayloadTooLargeError, readJsonBody } from "@/lib/http";
import { botctlProgram, runText } from "@/lib/processes";

type Context = { params: Promise<{ environment: string; name: string }> };

async function settings(request: NextRequest, { params }: Context) {
  const save = request.method === "POST";
  const denied = requireAuth(request) || (save && requireSameOrigin(request));
  if (denied) return denied;
  try {
    const { environment, name } = await params;
    const args = ["settings", parseRole(environment, name).id];
    if (save) args.push("--save", JSON.stringify(await readJsonBody(request, 4096)));
    const result = await runText(botctlProgram(), args, 5_000);
    if (result.code !== 0) throw new Error(result.stderr.trim() || "托管设置操作失败。");
    return NextResponse.json({ ok: true, settings: JSON.parse(result.stdout) }, { headers: noStoreHeaders });
  } catch (error) {
    return errorResponse(error, error instanceof PayloadTooLargeError ? 413 : 400);
  }
}

export { settings as GET, settings as POST };
