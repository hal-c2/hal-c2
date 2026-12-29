import { describe, expect, it } from "bun:test";

import { clusterOverSession } from "../features/support/clusterOverSession.ts";

import { readBodyWithin, readRefusalText } from "./settingsClient.ts";

describe("following another machine", () => {
  it("tries one again that could not be reached, until it can", async () => {
    let there = false;
    const { client, pass, lookups, dispose } = clusterOverSession(["codex"], () => there);
    const told = Promise.withResolvers<unknown>();
    const stop = client.subscribeProviders!(told.resolve, "laptop");
    await pass(0);
    expect(lookups()).toBe(1);

    there = true;
    await pass(1);
    expect(lookups()).toBe(2);
    expect(await told.promise).toEqual(["codex"]);
    // It is followed now: nothing asks for it any more.
    await pass(60);
    expect(lookups()).toBe(2);
    stop();
    await dispose();
  });

  it("asks ever less often while it stays away, and not at all once nobody follows it", async () => {
    const { client, pass, lookups, dispose } = clusterOverSession([], () => false);
    const stop = client.subscribeProviders!(() => {}, "laptop");
    await pass(600);
    // At least 15 seconds apart once the waits have grown (`retryDelayMs`).
    expect(lookups()).toBeGreaterThan(20);
    expect(lookups()).toBeLessThan(50);
    stop();
    await pass(0);
    const asked = lookups();
    await pass(120);
    expect(lookups()).toBe(asked);
    await dispose();
  });
});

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

describe("readRefusalText", () => {
  it("keeps what the MC says, on one line", async () => {
    const response = new Response("The link is\ninvalid or expired.\n", { status: 403 });
    expect(await readRefusalText(response, 1_000)).toBe("The link is invalid or expired.");
  });

  it("reads no more of a long body than it shows", async () => {
    let pulled = 0;
    let cancelled = false;
    const body = new ReadableStream({
      pull(controller) {
        pulled += 1;
        controller.enqueue(new TextEncoder().encode("é".repeat(100)));
      },
      cancel() {
        cancelled = true;
      },
    });
    expect(await readRefusalText(new Response(body, { status: 400 }), 1_000)).toBe("é".repeat(250));
    expect(pulled).toBeLessThan(6);
    expect(cancelled).toBe(true);
  });

  it("keeps what arrived of a body that never finishes", async () => {
    const body = new ReadableStream({
      start: (controller) => controller.enqueue(new TextEncoder().encode("Too large")),
    });
    expect(await readRefusalText(new Response(body, { status: 413 }), 20)).toBe("Too large");
  });

  it.each([
    ["has no body", new Response(null, { status: 502 })],
    [
      "is a proxy's page",
      new Response("<html>Bad gateway</html>", {
        status: 502,
        headers: { "content-type": "text/html; charset=utf-8" },
      }),
    ],
  ])("says nothing for a refusal that %s", async (_name, response) => {
    expect(await readRefusalText(response, 1_000)).toBe("");
  });
});
