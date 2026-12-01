// @vitest-environment node
import { PassThrough, Readable } from "node:stream";
import type { ClientRequest, IncomingMessage } from "node:http";
import { describe, expect, it, vi } from "vitest";
import { proxyUploadRaw } from "./upload-proxy-raw";

function makeUpstreamRequest() {
  const request = new PassThrough() as unknown as ClientRequest & PassThrough;
  const setTimeout = vi.fn();
  request.setTimeout = setTimeout;
  const chunks: Buffer[] = [];
  request.on("data", (chunk) => chunks.push(Buffer.from(chunk)));
  const respond = (statusCode: number, body: string) => {
    request.once("finish", () => {
      const response = Readable.from([Buffer.from(body)]) as unknown as IncomingMessage;
      Object.assign(response, {
        statusCode,
        headers: {
          "content-type": "text/plain",
          "content-length": String(body.length),
          "x-upstream": "yes",
        },
      });
      request.emit("response", response);
    });
  };
  return { request, setTimeout, chunks, respond };
}

describe("proxyUploadRaw", () => {
  it("streams a body larger than the middleware limit without a headers timeout", async () => {
    const upstream = makeUpstreamRequest();
    upstream.respond(201, "ok");
    let captured: { url: URL; options: { method: string; headers: Record<string, string> } } | null = null;
    const httpRequest = vi.fn((url: URL, options: { method: string; headers: Record<string, string> }) => {
      captured = { url, options };
      return upstream.request;
    });

    const bodySize = 12 * 1024 * 1024;
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(bodySize));
        controller.close();
      },
    });
    const request = new Request("https://app.test/api/upload-file?token=abc", {
      method: "POST",
      headers: {
        authorization: "Bearer test",
        "content-type": "multipart/form-data; boundary=x",
        host: "app.test",
      },
      body,
      duplex: "half",
    } as RequestInit);

    const response = await proxyUploadRaw(request, {
      httpRequest,
      resolveBaseUrl: () => "http://backend:8080",
    });

    expect(response.status).toBe(201);
    await expect(response.text()).resolves.toBe("ok");
    expect(upstream.setTimeout).toHaveBeenCalledWith(0);
    expect(upstream.chunks.reduce((sum, chunk) => sum + chunk.length, 0)).toBe(
      bodySize,
    );
    expect(captured).not.toBeNull();
    expect(captured!.url.toString()).toBe(
      "http://backend:8080/api/upload-file?token=abc",
    );
    expect(captured!.options.method).toBe("POST");
    expect(captured!.options.headers.authorization).toBe("Bearer test");
    expect(captured!.options.headers.host).toBeUndefined();
    expect(response.headers.get("x-upstream")).toBe("yes");
    expect(response.headers.get("content-length")).toBeNull();
  });

  it("accepts an OPTIONS preflight without a body", async () => {
    const upstream = makeUpstreamRequest();
    upstream.respond(204, "");
    const httpRequest = vi.fn(() => upstream.request);
    const response = await proxyUploadRaw(
      new Request("https://app.test/api/upload-file", { method: "OPTIONS" }),
      { httpRequest, resolveBaseUrl: () => "http://backend:8080" },
    );
    expect(response.status).toBe(204);
    expect(upstream.setTimeout).toHaveBeenCalledWith(0);
  });

  it("uses the development backend fallback", async () => {
    const upstream = makeUpstreamRequest();
    upstream.respond(200, "ok");
    let capturedURL = "";
    const httpRequest = vi.fn((url: URL) => {
      capturedURL = url.toString();
      return upstream.request;
    });
    const response = await proxyUploadRaw(
      new Request("https://app.test/api/upload-file", {
        method: "POST",
        body: "small",
      }),
      {
        httpRequest,
        env: { NODE_ENV: "development", BACKEND_PORT: "9090" },
      },
    );
    expect(response.status).toBe(200);
    expect(capturedURL).toBe("http://localhost:9090/api/upload-file");
  });

  it("returns 400 when a POST has no body", async () => {
    const response = await proxyUploadRaw(
      new Request("https://app.test/api/upload-file", { method: "POST" }),
      { resolveBaseUrl: () => "http://backend:8080" },
    );
    expect(response.status).toBe(400);
  });

  it("returns 502 when the upstream request fails", async () => {
    const upstream = makeUpstreamRequest();
    const httpRequest = vi.fn(() => {
      queueMicrotask(() => upstream.request.emit("error", new Error("boom")));
      return upstream.request;
    });
    const response = await proxyUploadRaw(
      new Request("https://app.test/api/upload-file", {
        method: "POST",
        body: "small",
      }),
      { httpRequest, resolveBaseUrl: () => "http://backend:8080" },
    );
    expect(response.status).toBe(502);
  });
});
