import { expect, test } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import { backgroundActivitySection, parseInterval } from "./backgroundActivity.ts";
import type { SectionHost } from "../settingsSections.ts";

const LOCAL = { id: "here", label: "Here", local: true, online: true };

/** The page over a fake MC holding `settings`. */
function pageOn(settings: Record<string, unknown>) {
  const fake = fakeClient();
  const document = { settings, version: 1 };
  fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
  fake.settings.on("hal-c2.writeSettings", (payload) => {
    document.settings = payload.settings;
    document.version += 1;
    return { version: document.version };
  });
  const calls = new Set<Promise<unknown>>();
  const said: string[] = [];
  const section = backgroundActivitySection({
    client: fake.client,
    machines: async () => [LOCAL],
    refresh: () => {},
    select: () => {},
    status: (text: string) => said.push(text),
    track: (call: Promise<unknown>) => {
      calls.add(call);
      void call.finally(() => calls.delete(call));
      return call;
    },
  } as unknown as SectionHost);
  const row = (id: string) => {
    const item = section.page().items.find((each) => each.kind === "row" && each.id === id);
    if (item?.kind !== "row") throw new Error(`no row ${id}`);
    return item;
  };
  return {
    fake,
    document,
    calls,
    said,
    section,
    row,
    settled: async () => {
      while (calls.size > 0) await Promise.allSettled(calls);
    },
  };
}

test("a read asked before a change does not put the old value back over it", async () => {
  const page = pageOn({ keepAwakeWhileAgentsWork: true });
  page.section.open({});
  await page.settled();
  const read = page.fake.settings.hold("hal-c2.readSettings");
  page.section.machinesChanged!();
  const [reading] = page.calls;
  await read.arrived;
  const write = page.fake.settings.hold("hal-c2.writeSettings");
  page.row("keep-awake").run!();
  await write.arrived;
  read.release();
  await reading;
  expect(page.row("keep-awake").value).toBe("off");
  write.release();
  await page.settled();
  expect(page.document.settings.keepAwakeWhileAgentsWork).toBe(false);
  expect(page.row("keep-awake").value).toBe("off");
});

test("a save that fails shows what the machine still holds, and says so", async () => {
  const page = pageOn({ keepAwakeWhileAgentsWork: true });
  page.section.open({});
  await page.settled();
  const write = page.fake.settings.hold("hal-c2.writeSettings", () => true);
  page.fake.settings.on("hal-c2.writeSettings", () => ({ version: 1 }));
  page.row("keep-awake").run!();
  expect(page.row("keep-awake").value).toBe("off");
  await write.arrived;
  write.release(new Error("disk full"));
  await page.settled();
  expect(page.row("keep-awake").value).toBe("on");
  expect(page.said.join("\n")).toContain("disk full");
});

test("two quick presses of a row end on the last one", async () => {
  const page = pageOn({ keepAwakeWhileAgentsWork: true });
  page.section.open({});
  await page.settled();
  // The first save is still reading the settings when the second is pressed.
  const first = page.fake.settings.hold("hal-c2.readSettings");
  page.row("keep-awake").run!();
  page.row("keep-awake").run!();
  await first.arrived;
  // Time for the second to overtake the first, if it did not wait.
  await new Promise((done) => setTimeout(done, 0));
  first.release();
  await page.settled();
  expect(page.document.settings.keepAwakeWhileAgentsWork).toBe(true);
  expect(page.row("keep-awake").value).toBe("on");
});

test.each([
  ["90", 90_000],
  ["7.4", 7_000],
  ["7.6s", 8_000],
  ["0.4", 0],
  ["-5", 0],
  ["2m", 120_000],
  ["1.5 h", 5_400_000],
  ["", null],
  ["soon", null],
  ["- 5", null],
])("an interval entered as %j is %j ms", (text, ms) => {
  expect(parseInterval(text)).toBe(ms);
});

for (const { what, during } of [
  {
    what: "the machines changed",
    during: (page: ReturnType<typeof pageOn>) => page.section.machinesChanged!(),
  },
  {
    what: "the page was left and opened again",
    during: (page: ReturnType<typeof pageOn>) => {
      page.section.close!();
      page.section.open({});
    },
  },
]) {
  test(`a save out while ${what} shows once it lands`, async () => {
    const page = pageOn({ keepAwakeWhileAgentsWork: true });
    page.section.open({});
    await page.settled();
    // The save is still reading the settings it changes.
    const saving = page.fake.settings.hold("hal-c2.readSettings");
    page.row("keep-awake").run!();
    await saving.arrived;
    during(page);
    // The page's own read answers before the save is through.
    await new Promise((done) => setTimeout(done, 0));
    if (what === "the machines changed") expect(page.row("keep-awake").value).toBe("off");
    saving.release();
    await page.settled();
    expect(page.document.settings.keepAwakeWhileAgentsWork).toBe(false);
    expect(page.row("keep-awake").value).toBe("off");
  });
}
