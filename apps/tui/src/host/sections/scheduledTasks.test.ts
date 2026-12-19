import { describe, expect, it } from "bun:test";

import type { ScheduledTask } from "@hal-c2/contracts";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { createHost } from "../host.ts";

import { draftToUpsert, localDateTime, parseLocalDateTime, taskToDraft } from "./scheduledTasks.ts";

describe("one-time run dates", () => {
  it("round-trips a date and time through the editor's text", () => {
    const at = parseLocalDateTime("2099-06-01 09:30");
    expect(at).not.toBeNull();
    expect(localDateTime(at!)).toBe("2099-06-01 09:30");
  });

  it("writes and reads years under 1000 as four digits, not the 1900s", () => {
    for (const text of ["0042-03-04 05:06", "0999-12-31 23:59"]) {
      const at = parseLocalDateTime(text);
      expect(at).not.toBeNull();
      expect(at!.getFullYear()).toBe(Number(text.slice(0, 4)));
      expect(localDateTime(at!)).toBe(text);
    }
  });

  it("refuses an impossible day", () => {
    expect(parseLocalDateTime("2026-02-30 09:00")).toBeNull();
  });

  it("refuses a time the clock skips, in a host zone that has such a night", () => {
    // Each place in 2026 where this zone's clocks go forward, the wall time half an
    // hour after the last one before the jump never happened. Run under a zone with
    // daylight saving (TZ=Europe/Berlin) to see it refused; UTC has none.
    for (let ms = Date.UTC(2026, 0, 1); ms < Date.UTC(2027, 0, 1); ms += 30 * 60_000) {
      const before = new Date(ms);
      const after = new Date(ms + 30 * 60_000);
      if (after.getTimezoneOffset() >= before.getTimezoneOffset()) continue;
      const wall = new Date(
        Date.UTC(
          before.getFullYear(),
          before.getMonth(),
          before.getDate(),
          before.getHours(),
          before.getMinutes() + 30,
        ),
      );
      const text = wall.toISOString().slice(0, 16).replace("T", " ");
      expect(parseLocalDateTime(text)).toBeNull();
    }
  });
});

describe("saving a task whose trigger has no form here", () => {
  // The trigger as read when the editor opened would undo a signature or filter another
  // client set since.
  it("leaves the webhook out so the MC keeps the one it has", () => {
    const task = {
      id: "hook",
      title: "Triage",
      prompt: "Triage it",
      enabled: true,
      schedule: { type: "webhook", signature: null, filters: [], dedupe: {} },
      projectId: "api",
      threadId: null,
      workspaceStrategy: { type: "root" },
      modelSelection: { instanceId: "codex", model: "gpt-x" },
    } as unknown as ScheduledTask;
    const draft = { ...taskToDraft(task), title: "Triage pull requests" };
    const saved = draftToUpsert(draft);
    expect("input" in saved).toBe(true);
    const input = "input" in saved ? saved.input : {};
    expect(input.title).toBe("Triage pull requests");
    expect("schedule" in input).toBe(false);
  });
});

describe("following the tasks of a machine of the cluster", () => {
  const member = (connected: boolean) => ({
    id: "env-laptop",
    label: "Laptop",
    addresses: ["env-laptop.example:47730"],
    version: "1.4.0",
    connected,
  });

  // An MC clustered with a laptop; `connected` says whether the laptop is reachable.
  function boot(connected: boolean) {
    const fake = fakeClient();
    fake.settings.on("scheduledTasks.list", () => ({ tasks: [] }));
    fake.cluster.members = [member(connected)];
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const laptop = () => fake.settings.scheduledTaskWatchers("env-laptop");
    return { fake, host, laptop, all: () => fake.settings.scheduledTaskWatchers() };
  }

  it("does not follow a machine that is offline, and follows it once a read finds it back", async () => {
    const { fake, host, laptop, all } = boot(false);
    fake.connect();
    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    host.dispatch("section.activate", { id: "machine" });
    await host.settled();
    expect(laptop()).toBe(0);
    expect(all()).toBe(0);

    fake.cluster.members = [member(true)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(1);
  });

  it("drops the watcher of a followed machine that goes offline, and takes it up again when it returns", async () => {
    const { fake, host, laptop } = boot(true);
    fake.connect();
    host.dispatch("section.open", { id: "scheduledTasks" });
    await host.settled();
    host.dispatch("section.activate", { id: "machine" });
    await host.settled();
    expect(laptop()).toBe(1);

    fake.cluster.members = [member(false)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(0);

    fake.cluster.members = [member(true)];
    fake.emitCluster();
    await host.settled();
    expect(laptop()).toBe(1);
  });
});
