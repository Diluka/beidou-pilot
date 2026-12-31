import { NextRequest, NextResponse } from "next/server.js";
import { requireAuth } from "../../../../lib/auth.ts";
import { CatalogUnavailable, queryCatalog } from "../../../../lib/catalog/query.ts";
import { catalogQuerySchema } from "../../../../lib/catalog/types.ts";
import { noStoreHeaders } from "../../../../lib/http.ts";

export async function GET(request: NextRequest) {
  const rejected = requireAuth(request);
  if (rejected) {
    rejected.headers.set("Cache-Control", noStoreHeaders["Cache-Control"]);
    return rejected;
  }

  const params = request.nextUrl.searchParams;
  const input = Object.fromEntries(Array.from(params, ([key, value]) => [
    key, key !== "name" && /^\d+$/.test(value) ? Number(value) : value,
  ]));
  const query = catalogQuerySchema.safeParse(input);
  if (!query.success || Object.keys(input).length !== params.size) {
    return NextResponse.json(
      { ok: false, error: { code: "invalid_request", message: "请检查分区和工作台查询条件。" } },
      { status: 400, headers: noStoreHeaders },
    );
  }
  try {
    return NextResponse.json({ ok: true, ...await queryCatalog(query.data) }, { headers: noStoreHeaders });
  } catch (error) {
    const unavailable = error instanceof CatalogUnavailable;
    const cause = unavailable
      ? { code: "catalog_unavailable", message: error.message }
      : { code: "internal_error", message: "工作台档案查询失败。" };
    return NextResponse.json({ ok: false, error: cause }, { status: unavailable ? 503 : 500, headers: noStoreHeaders });
  }
}
