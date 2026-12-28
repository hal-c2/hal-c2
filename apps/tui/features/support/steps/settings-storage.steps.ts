// Steps for settings/storage.feature (@shared, "Storage settings"): the storage
// page over one machine or all of them. Other machines are environments the MC
// is linked to, each with its own settings document.
import { expect } from "bun:test";
import type { StoreSpaceStatus } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { ruleValue, STORAGE_RULES } from "../../../src/host/sections/storage.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { pressKey, settle } from "../world.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fillField,
  fixture,
  linkMachine,
  mc,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

const words = (text: string) => text.replace(/\s+/g, " ");

export async function openStorage(ctx: SettingsWorld): Promise<void> {
  fixture(ctx);
  await connected(ctx);
  await runPaletteCommand(ctx, "Storage");
  expect(sectionState(ctx).id).toBe("storage");
}

step(
  "{string} deletes inactive worktrees and {string} does not",
  (ctx: SettingsWorld, deleting: string, keeping: string) => {
    documentOf(ctx, linkMachine(ctx, deleting).id).settings = {
      storageCleanup: { worktreeAfterDays: 8 },
    };
    documentOf(ctx, linkMachine(ctx, keeping).id).settings = {
      storageCleanup: { worktreeAfterDays: null },
    };
  },
);

step("the user views storage settings for both machines", async (ctx: SettingsWorld) => {
  await openStorage(ctx);
  // The page opens on this machine, where the rule is off.
  expect(words(pageText(ctx))).toContain("Applies to This machine");
  expect(words(pageText(ctx))).toContain("Delete inactive worktrees off");
  for (
    let turn = 0;
    turn < 4 && !words(pageText(ctx)).includes("Applies to All machines");
    turn += 1
  ) {
    await chooseRow(ctx, "Applies to");
  }
  expect(words(pageText(ctx))).toContain("Applies to All machines");
});

step("that rule shows as mixed", async (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).toContain("Delete inactive worktrees mixed");
  expect(await paneWords(ctx)).toContain("Delete inactive worktrees mixed");
  // Rules the machines agree on are not mixed.
  expect(words(pageText(ctx))).toContain("Delete merged worktrees off");
  expect(pageText(ctx).match(/mixed/g)).toHaveLength(1);
  const documents = [...fixture(ctx).documents.values()].map((document) => ({
    settings: document.settings,
    version: document.version,
  }));
  expect(documents).toHaveLength(3);
  const rule = STORAGE_RULES.find((candidate) => candidate.key === "worktreeAfterDays")!;
  expect(ruleValue(rule, documents).mixed).toBe(true);
});

step("the selected machine does not support storage cleanup", (ctx: SettingsWorld) => {
  fixture(ctx).local.capabilities = {};
});

step("the user opens storage settings", openStorage);

step("the user is asked to update that machine first", async (ctx: SettingsWorld) => {
  const notice =
    "Update the selected environments to use storage cleanup, or choose a machine that supports it.";
  expect(words(pageText(ctx))).toContain(notice);
  expect(await paneWords(ctx)).toContain(notice);
  // No rule is offered, and its settings were not read.
  for (const rule of STORAGE_RULES) expect(pageText(ctx)).not.toContain(rule.label);
  expect(mc(ctx).callsTo("hal-c2.readSettings")).toEqual([]);
});

step("deleting idle threads' temporary files reads 7 days", (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).toContain("Delete idle threads' temporary files after 7 days");
});

step(
  "the machine's temporary files folder is set to {string}",
  (ctx: SettingsWorld, folder: string) => {
    documentOf(ctx).settings = {
      storageCleanup: { temporaryFilesFolder: folder },
    };
  },
);

step(
  "the user sets the temporary files folder to {string}",
  async (ctx: SettingsWorld, folder: string) => {
    await chooseRow(ctx, "Temporary files folder");
    ctx.host!.dispatch("section.input.submit", { text: folder });
    await ctx.host!.settled();
  },
);

step("the machine's temporary files folder is {string}", (ctx: SettingsWorld, folder: string) => {
  const { settings } = documentOf(ctx);
  expect((settings.storageCleanup as Record<string, unknown>).temporaryFilesFolder).toBe(folder);
});

// The worktree rules' client half: which local changes keep a worktree, and
// Delete now with what it did. The MC's own runs of these scenarios prove the
// rules; its fake here answers Delete now from the choice the page saved.

interface StorageWorld extends SettingsWorld {
  /** What the idle thread's worktree holds, as the outline says. */
  idleChanges?: string;
  /** Delete now calls held unanswered: each one's answer and machine. */
  heldRuns?: Array<{ answer: (report: unknown) => void; environmentId: string | undefined }>;
  /** The worktree each of two machines kept, for results that name their machine. */
  namedWorktree?: string;
}

const cleanupOf = (ctx: SettingsWorld) =>
  (documentOf(ctx).settings.storageCleanup ?? {}) as Record<string, unknown>;

/** Whether the MC keeps a worktree holding `changes` under `choice`. */
function keptFor(choice: unknown, changes: string): boolean {
  const unpushed = changes.includes("unpushed commits");
  if (choice === "tracked-changes") return unpushed || changes === "an edited tracked file";
  if (choice === "uncommitted-changes")
    return unpushed || changes === "an untracked file" || changes === "an edited tracked file";
  return changes !== 'only "node_modules"';
}

function reportFor(ctx: StorageWorld, environmentId: string | undefined): unknown {
  if (ctx.namedWorktree !== undefined) {
    const machine = environmentId?.replace(/^env-/, "") ?? "laptop";
    const checkout = `/home/user/${machine}/shop`;
    return {
      entries: [
        {
          kind: "worktree",
          outcome: "kept",
          reason: "Has local changes",
          machine,
          environmentId: environmentId ?? "env-laptop",
          projectPath: checkout,
          path: `${checkout}/.worktrees/${ctx.namedWorktree}`,
          threadId: `th-${machine}`,
          threadTitle: `cart on ${machine}`,
          bytes: null,
        },
      ],
      bytesRecovered: 0,
    };
  }
  if (ctx.idleChanges === undefined) {
    return {
      entries: [
        {
          kind: "worktree",
          outcome: "removed",
          reason: "Inactive for 9 days",
          path: "/work/.worktrees/removed",
          threadTitle: "removed work",
          bytes: 1_572_864,
        },
        {
          kind: "worktree",
          outcome: "kept",
          reason: "Has local changes",
          path: "/work/.worktrees/kept",
          threadTitle: "kept work",
          bytes: null,
        },
        {
          kind: "worktree",
          outcome: "failed",
          reason: "the disk said no",
          path: "/work/.worktrees/failing",
          threadTitle: "failing work",
          bytes: null,
        },
      ],
      bytesRecovered: 1_572_864,
    };
  }
  const kept = keptFor(cleanupOf(ctx).worktreeKeepWhen, ctx.idleChanges);
  return {
    entries: [
      {
        kind: "worktree",
        outcome: kept ? "kept" : "removed",
        path: "/work/.worktrees/idle",
        threadTitle: "idle work",
        bytes: kept ? 0 : 4096,
      },
    ],
    bytesRecovered: kept ? 0 : 4096,
  };
}

/** Delete now's calls wait for `answerRuns`. */
function holdRuns(ctx: StorageWorld): void {
  ctx.heldRuns = [];
  mc(ctx).on(
    "hal-c2.deleteStorageNow",
    (_payload, environmentId) =>
      new Promise((answer) => ctx.heldRuns!.push({ answer, environmentId })),
  );
  ctx.held = (ctx.held ?? 0) + 1;
}

async function answerRuns(ctx: StorageWorld): Promise<void> {
  for (const { answer, environmentId } of ctx.heldRuns ?? []) answer(reportFor(ctx, environmentId));
  ctx.heldRuns = [];
  ctx.held = (ctx.held ?? 1) - 1;
  await settle(ctx);
}

async function turnOnIdleWorktrees(ctx: SettingsWorld, days: number): Promise<void> {
  await openStorage(ctx);
  await chooseRow(ctx, "Delete inactive worktrees");
  await fillField(ctx, String(days));
  expect(cleanupOf(ctx).worktreeAfterDays).toBe(days);
}

step("the user turned on deleting worktrees idle for {int} days", turnOnIdleWorktrees);

step("the user turned on worktree cleanup rules", (ctx: SettingsWorld) =>
  turnOnIdleWorktrees(ctx, 8),
);

step(
  /^"Keep worktrees with local changes" is set to "([^"]*)"(, the default)?$/,
  async (ctx: SettingsWorld, label: string, byDefault: string | undefined) => {
    const known = ["Any local files", "Uncommitted changes", "Edited tracked files"];
    if (!known.includes(label)) {
      // A newer client's choice this one does not know: shown as the default.
      documentOf(ctx).settings = {
        ...documentOf(ctx).settings,
        storageCleanup: { ...cleanupOf(ctx), worktreeKeepWhen: "keep-when-a-newer-client-says" },
      };
      await openStorage(ctx);
      expect(words(pageText(ctx))).toContain("Keep worktrees with local changes Any local files");
      return;
    }
    if (byDefault) {
      expect(words(pageText(ctx))).toContain(`Keep worktrees with local changes ${label}`);
      return;
    }
    for (
      let turn = 0;
      turn < 3 && !words(pageText(ctx)).includes(`Keep worktrees with local changes ${label}`);
      turn += 1
    ) {
      await chooseRow(ctx, "Keep worktrees with local changes");
    }
    expect(words(pageText(ctx))).toContain(`Keep worktrees with local changes ${label}`);
  },
);

step(/^an idle thread's worktree has (.+)$/, (ctx: StorageWorld, changes: string) => {
  ctx.idleChanges = changes;
});

step("the MC sweeps storage", async (ctx: StorageWorld) => {
  holdRuns(ctx);
  await chooseRow(ctx, "Delete now");
  await answerRuns(ctx);
});

step(/^the worktree is (kept|removed)$/, (ctx: SettingsWorld, outcome: string) => {
  expect(words(pageText(ctx))).toContain(`${outcome} · idle work`);
});

step("the user chooses Delete now in Storage settings", async (ctx: StorageWorld) => {
  holdRuns(ctx);
  await chooseRow(ctx, "Delete now");
  expect(words(pageText(ctx))).toContain("Delete now running…");
  // Chosen again while it runs: one run is under way already.
  await chooseRow(ctx, "Delete now");
});

step("the rules run once, never alongside the automatic sweep", async (ctx: StorageWorld) => {
  // The MC queues its own sweep behind the run (its @mc proof); the client asks once.
  expect(mc(ctx).callsTo("hal-c2.deleteStorageNow")).toHaveLength(1);
  await answerRuns(ctx);
  expect(mc(ctx).callsTo("hal-c2.deleteStorageNow")).toHaveLength(1);
});

step(
  "the last run lists each worktree removed, kept or failed, with removed sizes, why each was kept, and each failure's reason",
  async (ctx: SettingsWorld) => {
    const text = words(pageText(ctx));
    expect(text).toContain("removed · removed work · 1.5 MB · Inactive for 9 days");
    expect(text).toContain("kept · kept work · Has local changes");
    expect(text).toContain("failed · failing work · the disk said no");
    expect(await paneWords(ctx)).toContain("failed · failing work");
  },
);

step("it shows how much space was recovered", (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).toContain("This machine: 1.5 MB recovered");
});

step(
  "two machines each kept a worktree named {string}",
  async (ctx: StorageWorld, name: string) => {
    ctx.namedWorktree = name;
    linkMachine(ctx, "desktop");
    await openStorage(ctx);
    for (
      let turn = 0;
      turn < 4 && !words(pageText(ctx)).includes("Applies to All machines");
      turn += 1
    ) {
      await chooseRow(ctx, "Applies to");
    }
    expect(words(pageText(ctx))).toContain("Applies to All machines");
  },
);

step(
  "each result names its machine, its checkout, its full folder and its thread",
  async (ctx: StorageWorld) => {
    expect(mc(ctx).callsTo("hal-c2.deleteStorageNow")).toHaveLength(2);
    await answerRuns(ctx);
    const text = words(pageText(ctx));
    for (const machine of ["laptop", "desktop"]) {
      expect(text).toContain(`kept · cart on ${machine} · Has local changes`);
      expect(text).toContain(
        `${machine} · /home/user/${machine}/shop · /home/user/${machine}/shop/.worktrees/${ctx.namedWorktree}`,
      );
    }
  },
);

// The store reclaim notice (upstream #32941, #22575): each machine's MC
// publishes its store's status (`storeSpace`); dismissing and reclaiming are
// its calls. The MC's own runs prove what reclaiming does; here it is asked.

const GIB = 1024 ** 3;

function storeStatus(reclaimable: number, store: string, canReclaim: boolean): StoreSpaceStatus {
  return {
    storeBytes: 4 * GIB,
    reclaimableBytes: reclaimable * GIB,
    givesSpaceBack: false,
    suggestReclaim: reclaimable >= 1,
    doctorCommand: `hal-c2-mc doctor --fix --store /${store}/hal-c2.sqlite`,
    canReclaim,
  };
}

/** Set a machine's store ("" is this one, others are linked) and tell whoever follows it. */
function setStore(ctx: SettingsWorld, name: string, status: StoreSpaceStatus | null): void {
  const settings = mc(ctx);
  const key = name === "" ? "" : linkMachine(ctx, name).id;
  if (!settings.storeSpace.has("") && key !== "") settings.storeSpace.set("", null);
  settings.storeSpace.set(key, status);
  settings.emitStoreSpace(key);
  // The MC answers dismissals by publishing the store without its suggestion.
  settings.on("server.dismissStoreReclaim", (_payload, environmentId) => {
    const at = environmentId ?? "";
    const current = settings.storeSpace.get(at) ?? null;
    const next = current === null ? null : { ...current, suggestReclaim: false };
    settings.storeSpace.set(at, next);
    queueMicrotask(() => settings.emitStoreSpace(at));
    return { status: next };
  });
  settings.on("server.reclaimStoreSpace", () => ({}));
}

const reclaimLabel = (ctx: SettingsWorld, size: string, name: string) =>
  `${size} on ${name === "" ? fixture(ctx).local.label : name}`;

const RECLAIM_NOTICE = "These databases still hold space freed by history cleanup.";

step("the machine's store cannot give space back while running", (ctx: SettingsWorld) => {
  setStore(ctx, "", storeStatus(0, "here", false));
});

step(/^it has ([\d.]+) GiB it could reclaim$/, (ctx: SettingsWorld, gib: string) => {
  setStore(ctx, "", storeStatus(Number(gib), "here", false));
});

step(/^a notice offers to reclaim ([\d.]+) GiB$/, async (ctx: SettingsWorld, gib: string) => {
  const text = words(pageText(ctx));
  expect(text).toContain(RECLAIM_NOTICE);
  expect(text).toContain(reclaimLabel(ctx, `${gib} GiB`, ""));
  expect(await paneWords(ctx)).toContain(reclaimLabel(ctx, `${gib} GiB`, ""));
});

step(
  "the user can copy the doctor command that targets that machine's data",
  async (ctx: SettingsWorld) => {
    const status = mc(ctx).storeSpace.get("")!;
    const command = status.doctorCommand;
    expect(words(pageText(ctx))).toContain(command);
    await chooseRow(
      ctx,
      reclaimLabel(ctx, `${(status.reclaimableBytes / GIB).toFixed(1)} GiB`, ""),
    );
    expect(ctx.clipboard?.at(-1)).toBe(command);
    expect(command).toContain("/here/");
  },
);

step("the user can dismiss the notice", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, `Dismiss ${fixture(ctx).local.label}`);
  await settle(ctx);
  expect(mc(ctx).callsTo("server.dismissStoreReclaim")).toHaveLength(1);
  expect(words(pageText(ctx))).not.toContain(RECLAIM_NOTICE);
});

step(
  /^the machine's MC runs as a service and its store could reclaim ([\d.]+) GiB$/,
  (ctx: SettingsWorld, gib: string) => {
    setStore(ctx, "", storeStatus(Number(gib), "here", true));
  },
);

step("the user chooses to reclaim the space and confirms", async (ctx: SettingsWorld) => {
  await openStorage(ctx);
  await chooseRow(ctx, `Reclaim on ${fixture(ctx).local.label}`);
  // Reclaiming restarts the MC, so it asks first and says for how long.
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain("offline for about 1 min");
  expect(mc(ctx).callsTo("server.reclaimStoreSpace")).toEqual([]);
  await pressKey(ctx, "y");
  await settle(ctx);
});

step(
  "the MC checks there is enough free disk, stops, repairs its store and starts again",
  (ctx: SettingsWorld) => {
    // The MC does the rest (its @mc run); here it is asked to, on this machine.
    const calls = mc(ctx).callsTo("server.reclaimStoreSpace");
    expect(calls).toHaveLength(1);
    expect(calls[0]!.environmentId).toBeUndefined();
  },
);

step("a repair that fails says why in storage settings", async (ctx: SettingsWorld) => {
  const failure =
    "Another program kept the store open. Close other HAL-C2 commands on this machine, then try again.";
  setStore(ctx, "", { ...storeStatus(2.7, "here", true), reclaimFailure: failure });
  await settle(ctx);
  expect(words(pageText(ctx))).toContain(failure);
  expect(await paneWords(ctx)).toContain("Another program kept the store open.");
});

step(
  /^"([^"]*)" could reclaim ([\d.]+) GiB and "([^"]*)" ([\d.]+) GiB$/,
  (ctx: SettingsWorld, first: string, firstGib: string, second: string, secondGib: string) => {
    setStore(ctx, first, storeStatus(Number(firstGib), first, true));
    setStore(ctx, second, storeStatus(Number(secondGib), second, true));
  },
);

step("one notice explains reclaiming space once", (ctx: SettingsWorld) => {
  expect(words(pageText(ctx)).split(RECLAIM_NOTICE)).toHaveLength(2);
});

step(
  /^it lists "([^"]*)" with ([\d.]+) GiB before "([^"]*)" with ([\d.]+) GiB$/,
  (ctx: SettingsWorld, first: string, firstGib: string, second: string, secondGib: string) => {
    const text = words(pageText(ctx));
    const at = text.indexOf(`${firstGib} GiB on ${first}`);
    expect(at).toBeGreaterThanOrEqual(0);
    expect(text.indexOf(`${secondGib} GiB on ${second}`)).toBeGreaterThan(at);
  },
);

step(
  "each machine's row copies the doctor command for that machine",
  async (ctx: SettingsWorld) => {
    for (const [key, status] of mc(ctx).storeSpace) {
      if (key === "" || !status?.suggestReclaim) continue;
      const name = fixture(ctx).links.find((link) => link.id === key)!.label;
      await chooseRow(ctx, `${(status.reclaimableBytes / GIB).toFixed(1)} GiB on ${name}`);
      expect(ctx.clipboard?.at(-1)).toBe(status.doctorCommand);
      expect(status.doctorCommand).toContain(`/${name}/`);
    }
  },
);

step("the machine's store has less than 1 GiB it could reclaim", (ctx: SettingsWorld) => {
  setStore(ctx, "", storeStatus(0.6, "here", false));
});

step("the machine's store already gives space back while running", (ctx: SettingsWorld) => {
  setStore(ctx, "", { ...storeStatus(0, "here", false), givesSpaceBack: true });
});

step("the MC runs from a dev checkout with its own dev store", (ctx: SettingsWorld) => {
  // A dev store is not this MC's to reclaim: it publishes null.
  setStore(ctx, "", null);
});

step("the user dismissed the notice", async (ctx: SettingsWorld) => {
  setStore(ctx, "", storeStatus(2.7, "here", false));
  await openStorage(ctx);
  await chooseRow(ctx, `Dismiss ${fixture(ctx).local.label}`);
  await settle(ctx);
});

step("no reclaim notice is shown", async (ctx: SettingsWorld) => {
  // The page follows this machine's store, and it answered.
  expect(mc(ctx).storeSpaceWatchers()).toContain("");
  expect(words(pageText(ctx))).not.toContain(RECLAIM_NOTICE);
  expect(await paneWords(ctx)).not.toContain("on This machine");
});

// Where new worktrees go (upstream #16231): a machine setting, the first
// worktree row, empty for the default.
step("the user opens the storage settings", openStorage);

step(
  "the worktree location is at the top of the worktrees section, empty for the default",
  async (ctx: SettingsWorld) => {
    const text = words(pageText(ctx));
    expect(text).toContain("Worktree location default");
    expect(text.indexOf("Worktree location")).toBeLessThan(
      text.indexOf("Keep worktrees with local changes"),
    );
    await chooseRow(ctx, "Worktree location");
    ctx.host!.dispatch("section.input.submit", { text: " ~/worktrees " });
    await ctx.host!.settled();
    expect(documentOf(ctx).settings.worktreesDirectory).toBe("~/worktrees");
    expect(words(pageText(ctx))).toContain("Worktree location ~/worktrees");
  },
);

// The terminal's storage page has no project scope: its rules are the
// machines' own, so the location is never offered for a project.
step("it is hidden at project scope", (ctx: SettingsWorld) => {
  expect(words(pageText(ctx))).not.toMatch(/Applies to .*api/);
});

// --- Directories agents registered to their threads (the MC's own steps prove the sweep) ------

const REGISTERED = "Delete registered directories of merged threads";

step("the rule deleting registered directories is off", async (ctx: SettingsWorld) => {
  documentOf(ctx).settings = { theme: "kept", storageCleanup: { worktreeOnMerge: true } };
  await openStorage(ctx);
  expect(words(pageText(ctx))).toContain(`${REGISTERED} off`);
});

step("the user turns it on in storage settings", async (ctx: SettingsWorld) => {
  // It asks first, saying what goes; no leaves it off.
  await chooseRow(ctx, REGISTERED);
  const question = words(sectionState(ctx).confirm!.lines.join(" "));
  expect(question).toContain(`${REGISTERED} on This machine?`);
  expect(question).toContain(
    "deleted with everything in it once all the thread's pull requests are merged or closed",
  );
  // The MC cleans up as soon as a rule changes.
  expect(question).toContain("Those of threads already done go right away.");
  await pressKey(ctx, "n");
  await settle(ctx);
  expect(documentOf(ctx).writes).toEqual([]);
  await chooseRow(ctx, REGISTERED);
  await pressKey(ctx, "y");
  await settle(ctx);
});

step(
  "the machine deletes a thread's registered directories once its pull requests are merged or closed",
  async (ctx: SettingsWorld) => {
    // The MC reads this key before each sweep; the rest of its settings are as they were.
    expect(documentOf(ctx).settings).toEqual({
      theme: "kept",
      storageCleanup: { worktreeOnMerge: true, threadDirectoriesOnMerge: true },
    });
    expect(await paneWords(ctx)).toContain(`${REGISTERED} on`);
    // Turning it off again asks nothing.
    await chooseRow(ctx, REGISTERED);
    expect(sectionState(ctx).confirm).toBeNull();
    expect(cleanupOf(ctx).threadDirectoriesOnMerge).toBe(false);
  },
);
