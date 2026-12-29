import { expect, test } from "bun:test";

import type { SectionHost } from "../settingsSections.ts";
import { DIAGNOSTICS_PROCESS_LIMIT, diagnosticsSection } from "./diagnostics.ts";

/** What the page says of `processes`: the threads' totals and the notes. */
async function totalsOf(processes: ReadonlyArray<Record<string, unknown>>) {
  const answers: Record<string, unknown> = {
    "server.getProcessDiagnostics": {
      processCount: processes.length,
      totalCpuPercent: 0,
      totalRssBytes: 0,
      processes,
    },
  };
  const calls: Promise<unknown>[] = [];
  const section = diagnosticsSection({
    client: {
      mcCall: async (method: string) => answers[method] ?? null,
      getServerConfig: async () => ({}),
    },
    store: { getState: () => ({ shell: null }) },
    refresh: () => {},
    status: () => {},
    track: (call: Promise<unknown>) => calls.push(call),
  } as unknown as SectionHost);
  section.open(undefined);
  await Promise.all(calls);
  return section.page().items.flatMap((item) => {
    if (item.kind === "note" && item.text.startsWith("…")) return [item.text];
    return item.kind === "row" && item.id.startsWith("thread-") ? [String(item.value)] : [];
  });
}

test("a listed thread's processes are not counted again among the rest", async () => {
  const made = (count: number, cpuPercent: number, threadId?: string) =>
    Array.from({ length: count }, (_, index) => ({
      pid: 1000 * cpuPercent + index,
      startTimeMs: 0,
      cpuPercent,
      rssBytes: 1024 * 1024,
      command: "bun test",
      ...(threadId === undefined ? {} : { threadId }),
    }));
  // The thread has one process among the busiest and two past the limit, beside one of nobody
  // and one of a thread that is not listed.
  const totals = await totalsOf([
    ...made(1, 9, "listed"),
    ...made(DIAGNOSTICS_PROCESS_LIMIT - 1, 8),
    ...made(2, 3, "listed"),
    ...made(1, 2),
    ...made(1, 1, "unlisted"),
  ]);

  expect(totals).toHaveLength(2);
  expect(totals[0]).toStartWith("3 processes · 15");
  expect(totals[1]).toStartWith("… and 2 more processes · CPU 3");
});
