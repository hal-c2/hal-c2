import { describe, expect, it } from "bun:test";

import { readBodyWithin } from "./settingsClient.ts";

describe("readBodyWithin", () => {
  it("gives up on a body that never finishes, at once for the caller", async () => {
    const stream = new ReadableStream({ start() {} });
    const response = new Response(stream, { status: 403, statusText: "Forbidden" });
    const started = Date.now();
    expect(await readBodyWithin(response, 50)).toBeNull();
    expect(Date.now() - started).toBeLessThan(1_000);
  });

  it("gives up when the request is aborted", async () => {
    const response = new Response(new ReadableStream({ start() {} }), { status: 403 });
    const abort = new AbortController();
    const body = readBodyWithin(response, 60_000, abort.signal);
    abort.abort();
    expect(await body).toBeNull();
  });

  it("keeps the reason of a complete body", async () => {
    const response = new Response(JSON.stringify({ message: "Not allowed" }), { status: 403 });
    expect(await readBodyWithin(response, 1_000)).toEqual({ message: "Not allowed" });
  });
});
