import { NextRequest } from "next/server";
import { requireAuth } from "@/lib/auth";
import { parseRole } from "@/lib/contracts";
import { errorResponse, noStoreHeaders } from "@/lib/http";
import { workbenchPreview } from "@/lib/workbenches";

export async function GET(
  request: NextRequest,
  { params }: { params: Promise<{ environment: string; name: string }> },
) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const { environment, name } = await params;
    const image = await workbenchPreview(parseRole(environment, name));
    return new Response(new Uint8Array(image), {
      headers: { ...noStoreHeaders, "Content-Type": "image/png", "Content-Length": String(image.length) },
    });
  } catch (error) {
    return errorResponse(error, 409);
  }
}
