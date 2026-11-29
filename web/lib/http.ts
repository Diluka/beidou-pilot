import { NextResponse } from "next/server.js";

export class PayloadTooLargeError extends Error {}

export async function readJsonBody(request: Request, maximumBytes: number): Promise<unknown> {
  const declaredLength = Number(request.headers.get("content-length") ?? 0);
  if (declaredLength > maximumBytes) throw new PayloadTooLargeError(`请求体不能超过 ${maximumBytes} 字节。`);
  if (!request.body) throw new Error("请求体不能为空。");

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maximumBytes) {
      await reader.cancel();
      throw new PayloadTooLargeError(`请求体不能超过 ${maximumBytes} 字节。`);
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)) as unknown;
}

export function errorResponse(error: unknown, status = 400): NextResponse {
  return NextResponse.json(
    {
      ok: false,
      error: {
        code: status >= 500 ? "internal_error" : "invalid_request",
        message: error instanceof Error ? error.message : "请求失败。",
      },
    },
    { status },
  );
}

export const noStoreHeaders = {
  "Cache-Control": "no-store, max-age=0",
};
