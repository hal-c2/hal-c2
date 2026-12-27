import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, project, shell, thread } from "../../features/support/fakeClient.ts";
import { message } from "../../features/support/threadWorld.ts";
import { DEFAULT_KEY_NAMES, LEADER_ACTIONS } from "../keymap.ts";
import { createHost } from "./host.ts";
import { buildPaletteCommands, type PaletteContext } from "./paletteState.ts";

const withQueued = (queued: boolean, second = false): OrchestrationThread =>
  ({
    ...thread(),
    messages: [
      ...thread().messages,
      message("queued-a", "user", "fix typo", 5, {
        ...(queued && { queued: { runId: "run-a", position: 1, held: false } }),
      } as never),
      ...(second
        ? [
            message("queued-b", "user", "update the docs", 6, {
              queued: { runId: "run-b", position: 2, held: false },
            } as never),
          ]
        : []),
    ],
  }) as unknown as OrchestrationThread;

function boot(second = false) {
  const fake = fakeClient({ detail: withQueued(true, second) });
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

  it("ends the edit when its message leaves the queue, and never sends it", async () => {
    const { fake, host, get, type } = boot();
    type("unrelated draft");
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    fake.emitThread(withQueued(false));
    expect(get("composer").text).toBe("unrelated draft");
    expect(get("composer").noticeLines.join(" ")).not.toContain("Esc to cancel");
    expect(get("status").text).toContain("no longer queued");
    host.dispatch("composer.submit");
    await host.idle();
    const sent = (method: string) => fake.calls.filter((call) => call.method === method);
    expect(sent("editQueued")).toHaveLength(0);
    // The restored draft goes out as a reply; the vanished message's text does not.
    expect(sent("sendReply").map((call) => call.args[1])).toEqual(["unrelated draft"]);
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

describe("a queued message's actions", () => {
  const calls = (fake: ReturnType<typeof boot>["fake"], method: string) =>
    fake.calls.filter((call) => call.method === method).map((call) => call.args);

  it("Remove cancels the queued run", async () => {
    const { fake, host } = boot();
    host.dispatch("composer.queue.remove", { runId: "run-a" });
    await host.idle();
    expect(calls(fake, "removeQueued")).toEqual([["t1", "run-a"]]);
  });

  it("without a payload (the palette) acts on the first queued run", async () => {
    const { fake, host } = boot();
    host.dispatch("composer.queue.remove");
    await host.idle();
    expect(calls(fake, "removeQueued")).toEqual([["t1", "run-a"]]);
  });

  it("with several queued, the palette's entry asks which and acts on the one picked", async () => {
    const { fake, host, get } = boot(true);
    host.dispatch("composer.queue.remove");
    expect(calls(fake, "removeQueued")).toEqual([]);
    const select = get("select");
    expect(select.options.map((option: { label: string }) => option.label)).toEqual([
      "1. fix typo",
      "2. update the docs",
    ]);
    host.dispatch("select.next");
    host.dispatch("select.confirm");
    await host.idle();
    expect(calls(fake, "removeQueued")).toEqual([["t1", "run-b"]]);
  });

  it("with several queued, Edit picks too, and loads the picked text", () => {
    const { host, get } = boot(true);
    host.dispatch("composer.queue.edit");
    host.dispatch("select.next");
    host.dispatch("select.confirm");
    expect(get("composer").text).toBe("update the docs");
  });

  it("Edit loads the text, and sending saves it in place and gives the draft back", async () => {
    const { fake, host, get, type } = boot();
    type("unrelated draft");
    host.dispatch("composer.queue.edit");
    expect(get("composer").text).toBe("fix typo");
    type("fix all typos");
    host.dispatch("composer.submit");
    await host.idle();
    expect(calls(fake, "editQueued")).toEqual([["t1", "run-a", "fix all typos"]]);
    expect(calls(fake, "sendReply")).toEqual([]);
    expect(get("composer").text).toBe("unrelated draft");
  });

  it("waits for the MC before a second action on the thread", async () => {
    const { fake, host } = boot();
    let answer = () => {};
    fake.override("sendQueuedNow", () => new Promise<void>((resolve) => (answer = resolve)));
    host.dispatch("composer.queue.sendNow", { runId: "run-a" });
    host.dispatch("composer.queue.sendNow", { runId: "run-a" });
    host.dispatch("composer.queue.remove", { runId: "run-a" });
    expect(calls(fake, "sendQueuedNow")).toHaveLength(1);
    expect(calls(fake, "removeQueued")).toHaveLength(0);
    answer();
    await host.idle();
    host.dispatch("composer.queue.remove", { runId: "run-a" });
    expect(calls(fake, "removeQueued")).toHaveLength(1);
  });

  it("does not send or remove the message while it is being edited", () => {
    const { fake, host } = boot();
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    host.dispatch("composer.queue.sendNow", { runId: "run-a" });
    host.dispatch("composer.queue.remove", { runId: "run-a" });
    expect(calls(fake, "sendQueuedNow")).toHaveLength(0);
    expect(calls(fake, "removeQueued")).toHaveLength(0);
  });
});

describe("a queued edit while another prompt is open", () => {
  it("is refused while a new-thread draft owns the prompt, so its send cannot start a thread", () => {
    const { host, get, type } = boot();
    host.dispatch("thread.new");
    type("a new thread's first message");
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    expect(get("composer").text).toBe("a new thread's first message");
    expect(get("composer").noticeLines.join(" ")).not.toContain("Esc to cancel");
  });
});

describe("a searchable picker", () => {
  it("keeps its search field inside the rows it was given", () => {
    // Labels that are their own description take one row each, as the queue picker's do.
    const projects = Array.from({ length: 30 }, (_, at) => ({
      ...project,
      id: `p${at + 1}`,
      title: `/workspace/project-${at + 1}`,
      workspaceRoot: `/workspace/project-${at + 1}`,
    }));
    const fake = fakeClient({
      detail: withQueued(false),
      shellSnapshot: shell(undefined, projects as never),
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 24 },
      log: () => {},
      now: () => "2026-07-14T00:00:00.000Z",
    });
    fake.connect();
    const get = (key: string) => host.state.get(key) as any;
    host.dispatch("thread.new");
    host.dispatch("composer.projectPicker.toggle");
    const select = get("select");
    expect(select.searchable).toBe(true);
    // Borders and title take three of the popover's rows, the search field one.
    expect(select.rows.length).toBeGreaterThan(0);
    expect(select.rows.length).toBeLessThanOrEqual(get("layout").popoverRows - 4);
    host.destroy();
  });
});

const projects: PaletteContext["projects"] = [];

describe("the palette during a queued edit", () => {
  it("offers to cancel it only while one is open", () => {
    const titles = (editingQueued: boolean) =>
      buildPaletteCommands({
        projects,
        threadId: "t1",
        editingQueued,
        hasQueued: true,
      } as PaletteContext).map((command) => command.title);
    expect(titles(true)).toContain("Cancel editing the queued message");
    expect(titles(false)).not.toContain("Cancel editing the queued message");
  });

  it("offers send now, edit and remove for a queued message", () => {
    const titles = buildPaletteCommands({
      projects,
      threadId: "t1",
      hasQueued: true,
    } as PaletteContext).map((command) => command.title);
    expect(titles).toEqual(
      expect.arrayContaining([
        "Send a queued message now",
        "Edit a queued message",
        "Remove a queued message",
      ]),
    );
  });

  it("hints each leader command with the key that runs it", () => {
    const commands = buildPaletteCommands({
      projects,
      threadId: "t1",
      hasQueued: true,
      queueHeld: true,
      forceStoppable: true,
      resumable: true,
      allowableHost: "example.com",
    } as PaletteContext)
      .map((command) => ({
        action: command.action,
        hint: command.keyOf ? DEFAULT_KEY_NAMES(command.keyOf) : null,
      }))
      .filter((command) => command.hint?.startsWith("^X "));
    expect(commands.length).toBeGreaterThan(0);
    for (const command of commands) {
      const key = command.hint?.slice("^X ".length);
      expect({ action: command.action, key }).toEqual({
        action: command.action,
        key: LEADER_ACTIONS.find((entry) => entry.action === command.action)?.key,
      });
    }
  });
});

describe("the palette's Queue message", () => {
  const titles = (context: Partial<PaletteContext>) =>
    buildPaletteCommands({
      projects,
      threadId: "t1",
      editingQueued: false,
      ...context,
    } as PaletteContext).map((command) => command.title);
  it("is offered only while a turn runs", () => {
    expect(titles({ running: true })).toContain("Queue message");
    expect(titles({ running: false })).not.toContain("Queue message");
  });
  it("is not offered while a queued message is edited", () => {
    expect(titles({ running: true, editingQueued: true })).not.toContain("Queue message");
  });
});
