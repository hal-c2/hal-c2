import { describe, expect, it } from "bun:test";
import type { LowDrive, ThreadDirectoriesResult } from "@hal-c2/contracts";

import { fakeClient } from "../../features/support/fakeClient.ts";
import { hostPluginOff } from "./hostPlugins.ts";
import { createMachineFacts } from "./machineFacts.ts";
import type { Machine, MachineList } from "./sections/shared.ts";
import { detailItems, directoriesTotal, followDirectories } from "./threadDirectories.ts";

const machine = (id: string, online = true, local = false): Machine =>
  ({ id, label: id, local, online, capabilities: null }) as Machine;
const drive = (mount: string, freeBytes = 40e9): LowDrive =>
  ({
    mount,
    freeBytes,
    totalBytes: 500e9,
    limitBytes: 50e9,
    readAt: "2026-07-15T11:00:00.000Z",
  }) as LowDrive;

function facts() {
  const { settings, client } = fakeClient();
  let tell: (machines: ReadonlyArray<Machine>) => void = () => {};
  let opened = 0;
  const made = createMachineFacts({
    client,
    machines: {
      follow: (listener: typeof tell) => {
        tell = listener;
        return () => {};
      },
    } as unknown as MachineList,
    openStorage: () => (opened += 1),
  });
  const say = (id: string, lowDrives?: LowDrive[], capabilities: Record<string, unknown> = {}) => {
    settings.configs.set(id, {
      ...(lowDrives ? { lowDrives } : {}),
      environment: { capabilities },
    });
    settings.emitConfig(id);
  };
  return {
    settings,
    say,
    made,
    machines: (...next: Machine[]) => tell(next),
    titles: () => made.alerts().map(({ title, description }) => `${title}: ${description}`),
    opened: () => opened,
  };
}

describe("what machines say of themselves", () => {
  it("keeps two machines apart, and an older one says nothing", () => {
    const { say, made, machines, titles } = facts();
    machines(machine("here", true, true), machine("server"), machine("attic"));
    say("", [drive("/")], { threadDirectories: true });
    say("server", [drive("/home", 12.34e9)]);
    say("attic");
    expect(titles()).toEqual([
      "Low drive on here: 40 GB free on /, limit 50 GB",
      "Low drive on server: 12.3 GB free on /home, limit 50 GB",
    ]);
    expect(made.can(machine("here"), "threadDirectories")).toBe(true);
    expect(made.can(machine("server"), "threadDirectories")).toBe(false);
  });

  it("takes back what a machine said once it is out of reach, and follows it again after", () => {
    const { settings, say, machines, titles } = facts();
    machines(machine("here", true, true), machine("server"));
    say("server", [drive("/home")]);
    machines(machine("here", true, true), machine("server", false));
    expect(titles()).toEqual([]);
    expect(settings.configWatchers("server")).toBe(0);
    machines(machine("here", true, true), machine("server"));
    machines(machine("here", true, true), machine("server"));
    expect(settings.configWatchers("server")).toBe(1);
    expect(titles()).toHaveLength(1);
  });

  it("dismisses one drive until that drive recovers, and leaves others' alerts alone", () => {
    const { say, made, machines, titles, opened } = facts();
    machines(machine("server"));
    say("server", [drive("/home"), drive("/")]);
    expect(made.dispatch("notification.dismiss", "completed:thread")).toBe(false);
    expect(made.dispatch("notification.action", "low-drive:server:/home")).toBe(true);
    expect(opened()).toBe(1);
    expect(titles()).toHaveLength(1);
    say("server", [drive("/")]);
    say("server", [drive("/home"), drive("/")]);
    expect(titles()).toHaveLength(2);
  });

  it("knows a plugin is off only from the machine that lists it so", () => {
    const { settings, made, machines } = facts();
    const lists = new Map<string, unknown[]>([["server", [{ id: "github", status: "failed" }]]]);
    settings.pluginsOf = (id) => lists.get(id) ?? null;
    let told = 0;
    made.follow(() => (told += 1));
    const both = [machine("here", true, true), machine("server")];
    machines(...both);
    const off = (machineId?: string, canonicalKey = "github.com/acme/shop", kind?: string) =>
      hostPluginOff(
        made,
        { machineId, repositoryIdentity: { canonicalKey } } as never,
        kind ? ({ sourceControlProvider: { kind } } as never) : null,
      );
    // This machine has not said (an older MC never does), nor has one that is not listed.
    expect(off()).toBeNull();
    expect(off("attic")).toBeNull();
    expect(off("server")).toBe("github");
    expect(off("server", "codeberg.org/acme/shop")).toBeNull();
    // A host the name does not tell is on until the checkout says what it is.
    expect(off("server", "git.acme.dev/acme/shop")).toBeNull();
    expect(off("server", "git.acme.dev/acme/shop", "github")).toBe("github");
    expect(off("server", "github.com/acme/shop", "gitlab")).toBeNull();

    const before = told;
    settings.emitPlugins("server");
    expect(told).toBe(before);
    lists.set("server", [{ id: "github", status: "running" }]);
    settings.emitPlugins("server");
    expect(told).toBe(before + 1);
    expect(off("server")).toBeNull();

    lists.set("server", [{ id: "github", status: "disabled" }]);
    settings.emitPlugins("server");
    machines(both[0]!, machine("server", false));
    expect(off("server")).toBeNull();
  });

  it("draws no control character a machine sent", () => {
    const { say, machines, titles } = facts();
    machines({ ...machine("server"), label: "ser\u001b[2Jver" });
    say("server", [drive("/ho\u001b]0;x\u0007me\n")]);
    expect(titles().join()).not.toMatch(/[\u0000-\u001f\u007f]/);
  });
});

describe("a thread's directories", () => {
  const answer = (partial: Partial<ThreadDirectoriesResult>): ThreadDirectoriesResult => ({
    directories: [],
    measuring: false,
    ...partial,
  });
  const directory = (path: string, more = {}) =>
    ({ path, kind: "registered", threadId: "t", ...more }) as never;

  it("never adds up what it does not know", () => {
    const known = directory("/a", { sizeBytes: 1024 ** 3, measuredAt: "x" });
    expect(directoriesTotal(answer({ directories: [directory("/a")], measuring: true }))).toBe(
      "Its directories take measuring…",
    );
    expect(
      directoriesTotal(answer({ directories: [known, directory("/b")], measuring: true })),
    ).toBe("Its directories take at least 1.0 GB, measuring…");
    expect(
      directoriesTotal(answer({ directories: [known, directory("/b", { measuredAt: "x" })] })),
    ).toBe("Its directories take at least 1.0 GB");
    expect(directoriesTotal(answer({}))).toBe("It keeps no directories of its own");
  });

  it("gives every directory an id of its own, and no control character", () => {
    const items = detailItems(
      { title: "Bu\u001b[31mild", machine: null, saysDirectories: true },
      answer({ directories: [directory("/a\u001b[2J"), directory("/a", { kind: "worktree" })] }),
      null,
    );
    expect(new Set(items.map(({ id }) => id)).size).toBe(items.length);
    expect(items.map(({ label }) => label).join()).not.toContain("\u001b");
  });

  it("names the machine of a thread that runs on another, whether or not it tells its directories", () => {
    const labels = (machine: string | null, saysDirectories: boolean) =>
      detailItems({ title: "Build", machine, saysDirectories }, null, null).map(
        ({ label }) => label,
      );
    const [title, reading] = ["Details of Build", "Reading its directories…"];
    expect(labels("▱ studio", true)).toEqual([title, "Runs on ▱ studio", reading]);
    expect(labels("▱ studio", false)).toEqual([title, "Runs on ▱ studio"]);
    expect(labels(null, true)).toEqual([title, reading]);
  });

  it("shows nothing of an answer that lands after its details were closed", async () => {
    const { settings, client } = fakeClient();
    const land = Promise.withResolvers<ThreadDirectoriesResult>();
    settings.on("hal-c2.threadDirectories", () => land.promise);
    let open = true;
    const shown: unknown[] = [];
    const waits: Array<() => void> = [];
    const read = followDirectories({
      client,
      machine: () => machine("here", true, true),
      threadId: "t",
      after: (_ms, run) => waits.push(run),
      isOpen: () => open,
      show: (...seen) => shown.push(seen),
    });
    open = false;
    land.resolve(answer({ measuring: true }));
    await read;
    expect(shown).toEqual([]);
    expect(waits).toEqual([]);
  });
});
