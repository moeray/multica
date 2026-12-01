import {
  request as httpRequest,
  type ClientRequest,
  type IncomingMessage,
} from "node:http";
import { request as httpsRequest } from "node:https";
import { Readable } from "node:stream";
import type { ReadableStream as NodeReadableStream } from "node:stream/web";

import {
  resolveDevRemoteApiUrl,
  resolveRemoteApiUrl,
} from "../config/runtime-urls";

type RuntimeEnv = Record<string, string | undefined>;
type RequestFn = (
  url: URL,
  options: { method: string; headers: Record<string, string> },
) => ClientRequest;

export interface RawUploadProxyDeps {
  httpRequest?: RequestFn;
  httpsRequest?: RequestFn;
  env?: RuntimeEnv;
  resolveBaseUrl?: (env: RuntimeEnv) => string | null | undefined;
}

const HOP_BY_HOP_HEADERS = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
  "host",
]);

/**
 * Forward multipart bytes with Node's raw HTTP client. Unlike fetch/undici,
 * this path has no default 300s headers timeout, so a multi-gigabyte upload
 * on a slow link can finish before the backend starts responding.
 */
export async function proxyUploadRaw(
  request: Request,
  deps: RawUploadProxyDeps = {},
): Promise<Response> {
  const method = request.method.toUpperCase();
  if (method !== "OPTIONS" && !request.body) {
    return Response.json({ error: "missing request body" }, { status: 400 });
  }

  const env = deps.env ?? process.env;
  const baseUrl = deps.resolveBaseUrl
    ? deps.resolveBaseUrl(env)
    : env.NODE_ENV === "development"
      ? resolveDevRemoteApiUrl(env)
      : resolveRemoteApiUrl(env);
  if (!baseUrl) {
    return Response.json(
      { error: "file upload backend is not configured" },
      { status: 503 },
    );
  }

  const headers: Record<string, string> = {};
  request.headers.forEach((value, key) => {
    if (!HOP_BY_HOP_HEADERS.has(key.toLowerCase())) {
      headers[key] = value;
    }
  });

  const incomingURL = new URL(request.url);
  const target = new URL(`${baseUrl.replace(/\/+$/, "")}/api/upload-file`);
  target.search = incomingURL.search;

  const requestFn =
    target.protocol === "https:"
      ? deps.httpsRequest ?? httpsRequest
      : deps.httpRequest ?? httpRequest;
  const upstreamRequest = requestFn(target, { method, headers });
  upstreamRequest.setTimeout(0);

  const abort = () =>
    upstreamRequest.destroy(new Error("client aborted upload"));
  request.signal.addEventListener("abort", abort, { once: true });

  const responsePromise = new Promise<IncomingMessage>((resolve, reject) => {
    upstreamRequest.once("response", resolve);
    upstreamRequest.once("error", reject);
  });

  if (request.body) {
    Readable.fromWeb(
      request.body as unknown as NodeReadableStream<Uint8Array>,
    ).pipe(upstreamRequest);
  } else {
    upstreamRequest.end();
  }

  let upstream: IncomingMessage;
  try {
    upstream = await responsePromise;
  } catch (error) {
    request.signal.removeEventListener("abort", abort);
    console.error("upload proxy failed", error);
    return Response.json({ error: "upload proxy failed" }, { status: 502 });
  }
  upstream.once("close", () => request.signal.removeEventListener("abort", abort));

  const responseHeaders = new Headers();
  for (const [key, value] of Object.entries(upstream.headers)) {
    const lower = key.toLowerCase();
    if (
      value === undefined ||
      HOP_BY_HOP_HEADERS.has(lower) ||
      lower === "content-length" ||
      lower === "content-encoding"
    ) {
      continue;
    }
    if (Array.isArray(value)) {
      for (const item of value) responseHeaders.append(key, item);
    } else {
      responseHeaders.set(key, value);
    }
  }
  responseHeaders.set("cache-control", "no-store");

  const status = upstream.statusCode ?? 502;
  const body =
    status === 204 || status === 205 || status === 304
      ? null
      : (Readable.toWeb(upstream) as unknown as ReadableStream);
  return new Response(body, { status, headers: responseHeaders });
}
