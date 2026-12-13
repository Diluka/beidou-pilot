import { NextRequest, NextResponse } from "next/server";
import { requireAuth } from "@/lib/auth";
import { noStoreHeaders } from "@/lib/http";
import { mapCatalog } from "@/lib/map-catalog";

export async function GET(request: NextRequest) {
  const authError = requireAuth(request);
  if (authError) return authError;
  try {
    const maps = await mapCatalog();
    return NextResponse.json({ ok: true, maps }, { headers: noStoreHeaders });
  } catch {
    // 不向浏览器透出宿主目录；手工输入地图 ID 不依赖这份静态索引。
    return NextResponse.json({ ok: false, error: { code: "maps_unavailable", message: "地图目录暂时不可用。" } },
      { status: 503, headers: noStoreHeaders });
  }
}
