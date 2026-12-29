import { describe, expect, it } from "bun:test";

import { fakeClient, shell, thread } from "../../features/support/fakeClient.ts";
import type { TimestampFormat } from "../timestampFormat.ts";
import { createHost } from "./host.ts";
import { memoryTimestampFormat } from "./timestampFormatSetting.ts";

/** A thread's snooze menu at 10:00, on a device that writes times as `format`. */
function snoozeMenu(format: TimestampFormat) {
  const fake = fakeClient();
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => new Date(2026, 3, 8, 10).toISOString(),
    timestampFormat: memoryTimestampFormat(format),
  });
  fake.connect();
  fake.emitShell(
    shell([
      {
        id: "t1",
        projectId: "p1",
        title: "Port tests",
        updatedAt: new Date(2026, 3, 8, 9).toISOString(),
        session: { status: "idle" },
        latestTurn: null,
      },
    ] as never),
  );
  fake.emitThread(thread());
  const menu = () =>
    host.state.get("contextMenu") as { items: { id: string; label: string }[] } | null;
  const select = (id: string) => host.dispatch("contextMenu.select", { id });
  host.dispatch("thread.menu", { key: "local:t1" });
  select("snooze");
  return { host, menu, select };
}

describe("the snooze menu's times", () => {
  it("are written in the device's time format, the menu rows and the status after", async () => {
    const { host, menu, select } = snoozeMenu("24-hour");
    const evening = menu()?.items.find((item) => item.id === "at:today:18:00");
    expect(evening?.label).toBe("This evening · 18:00");

    select("at:today:18:00");
    await Promise.resolve();
    await Promise.resolve();

    expect(JSON.stringify(host.state.get("status"))).toContain("Snoozed until 18:00.");
  });

  it("are written on a 12-hour clock where the device asks for it", () => {
    const { menu } = snoozeMenu("12-hour");

    expect(menu()?.items.find((item) => item.id === "at:today:18:00")?.label).toMatch(
      /^This evening · 6:00\sPM$/,
    );
  });
});
