import { describe, expect, it } from "bun:test";

import type { TuiClient } from "../../connection.ts";
import { createMachineList, type Machine } from "./shared.ts";

/** A client whose config reads wait until the test answers them, in any order. */
function slowClient() {
  const pending: Array<(label: string) => void> = [];
  const client = {
    getServerConfig: () =>
      new Promise((resolve) => {
        pending.push((label) => resolve({ environment: { environmentId: label, label } }));
      }),
    mcCall: async () => [],
    clusterStatus: async () => null,
  } as unknown as TuiClient;
  return { client, answer: (index: number, label: string) => pending[index]!(label) };
}

describe("createMachineList", () => {
  it("lets an older read that resolves late lose to a newer one", async () => {
    const { client, answer } = slowClient();
    const list = createMachineList(client);
    const heard: string[][] = [];
    list.follow((machines) => heard.push(machines.map((machine) => machine.id)));
    const older = list.read();
    const newer = list.read();
    answer(1, "fresh");
    await newer;
    answer(0, "stale");
    await older;
    expect(heard).toEqual([["fresh"]]);
  });

  it("tells a new follower the list it already read, once", async () => {
    const { client, answer } = slowClient();
    const list = createMachineList(client);
    const read = list.read();
    answer(0, "here");
    await read;
    const heard: Machine[][] = [];
    list.follow((machines) => heard.push([...machines]));
    expect(heard.map((machines) => machines.map((machine) => machine.id))).toEqual([["here"]]);
  });
});
