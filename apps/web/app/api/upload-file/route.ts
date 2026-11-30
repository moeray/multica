import { proxyUploadRaw } from "@/platform/upload-proxy-raw";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function POST(request: Request): Promise<Response> {
  return proxyUploadRaw(request);
}

export async function OPTIONS(request: Request): Promise<Response> {
  return proxyUploadRaw(request);
}
