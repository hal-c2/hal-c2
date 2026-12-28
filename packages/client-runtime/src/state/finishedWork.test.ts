import type { OrchestrationV2ThreadProjection } from "@hal-c2/contracts";
import { describe, expect, it } from "@hal-c2/shared/testing";
import * as DateTime from "effect/DateTime";

import { endedOnMc } from "./finishedWork.ts";
import { v2Now, v2Projection } from "./orchestrationV2TestFixtures.ts";

const later = DateTime.add(v2Now, { minutes: 1 });
const copy = (fields: Record<string, unknown>) =>
  ({ ...v2Projection, ...fields }) as unknown as OrchestrationV2ThreadProjection;
const one = (id: string, status: string) => ({ id, status });
const background = (updatedAt: DateTime.DateTime, ...tasks: string[]) => ({
  id: "native",
  updatedAt,
  pendingBackgroundTasks: tasks.map((taskId) => ({ taskId })),
});

describe("endedOnMc", () => {
  it("takes a run and an item the MC ended", () => {
    const ended = endedOnMc(
      copy({ runs: [one("r", "running")], turnItems: [one("i", "running")] }),
      copy({ runs: [one("r", "completed")], turnItems: [one("i", "failed")] }),
    );
    expect(ended.runs).toEqual([one("r", "completed")] as never);
    expect(ended.turnItems).toEqual([one("i", "failed")] as never);
  });

  it("takes nothing that runs on either side, is new, or is missing from the MC's answer", () => {
    const ended = endedOnMc(
      copy({
        runs: [one("still", "running"), one("done", "completed"), one("gone", "running")],
        turnItems: [one("still", "running"), one("done", "completed"), one("gone", "running")],
      }),
      copy({
        runs: [one("still", "waiting"), one("done", "running"), one("new", "completed")],
        turnItems: [one("still", "waiting"), one("done", "running"), one("new", "completed")],
      }),
    );
    expect(ended).toEqual({ runs: [], turnItems: [], providerThreads: [] });
  });

  it("drops background tasks the MC no longer has, unless its answer is the older copy", () => {
    const held = copy({ providerThreads: [background(v2Now, "tests", "server")] });
    const [thread] = endedOnMc(
      held,
      copy({ providerThreads: [background(later, "server", "new")] }),
    ).providerThreads;
    expect(thread!.pendingBackgroundTasks).toEqual([{ taskId: "server" }] as never);

    const newer = copy({ providerThreads: [background(later, "tests")] });
    expect(
      endedOnMc(newer, copy({ providerThreads: [background(v2Now)] })).providerThreads,
    ).toEqual([]);
  });
});
