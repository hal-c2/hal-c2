import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, thread } from "../../features/support/fakeClient.ts";
import { message } from "../../features/support/threadWorld.ts";
import { createHost } from "./host.ts";
import { buildPaletteCommands, type PaletteContext } from "./paletteState.ts";

const withQueued = (queued: boolean): OrchestrationThread =>
  ({
    ...thread(),
    messages: [
      ...thread().messages,
      message("queued-a", "user", "fix typo", 5, {
        ...(queued && { queued: { runId: "run-a", position: 1, held: false } }),
      } as never),
    ],
  }) as unknown as OrchestrationThread;

function boot() {
  const fake = fakeClient({ detail: withQueued(true) });
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => "2026-07-14T00:00:00.000Z",
  });
  fake.connect();
  const get = (key: string) => host.state.get(key) as any;
  const type = (text: string) => host.dispatch("composer.text.set", { text });
  return { fake, host, get, type };
}

describe("editing a queued message", () => {
  it("Esc cancels the edit: the message stays queued and the earlier draft comes back", () => {
    const { fake, host, get, type } = boot();
    type("unrelated draft");
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    expect(get("composer").text).toBe("fix typo");
    expect(get("composer").noticeLines.join(" ")).toContain("Esc to cancel");
    type("");
    // Clearing the prompt keeps the edit open.
    expect(get("composer").noticeLines.join(" ")).toContain("Esc to cancel");
    type("fix all typos");
    host.dispatch("composer.escape");
    expect(get("composer").text).toBe("unrelated draft");
    expect(get("composer").noticeLines.join(" ")).not.toContain("Esc to cancel");
    expect(fake.calls.filter((call) => call.method === "editQueued")).toHaveLength(0);
    // Esc is a clear again, not a second cancel.
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    host.dispatch("composer.queue.cancelEdit");
    expect(get("composer").text).toBe("unrelated draft");
  });

  it("ends the edit when its message leaves the queue, and never sends it", () => {
    const { fake, host, get, type } = boot();
    type("unrelated draft");
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    fake.emitThread(withQueued(false));
    expect(get("composer").text).toBe("unrelated draft");
    expect(get("composer").noticeLines.join(" ")).not.toContain("Esc to cancel");
    expect(get("status").text).toContain("no longer queued");
    host.dispatch("composer.submit");
    expect(fake.calls.filter((call) => call.method === "editQueued")).toHaveLength(0);
    expect(fake.calls.filter((call) => call.method === "sendTurn")).toHaveLength(0);
  });

  it("keeps a changed edit in an empty prompt when its message leaves the queue", () => {
    const { fake, host, get } = boot();
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    host.dispatch("composer.text.set", { text: "fix all typos" });
    fake.emitThread(withQueued(false));
    expect(get("composer").text).toBe("fix all typos");
    expect(get("composer").noticeLines.join(" ")).not.toContain("Esc to cancel");
  });
});

describe("the palette during a queued edit", () => {
  it("offers to cancel it only while one is open", () => {
    const titles = (editingQueued: boolean) =>
      buildPaletteCommands({
        threadId: "t1",
        editingQueued,
        hasQueued: true,
      } as PaletteContext).map((command) => command.title);
    expect(titles(true)).toContain("Cancel editing the queued message");
    expect(titles(false)).not.toContain("Cancel editing the queued message");
  });
});
