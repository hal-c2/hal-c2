import { wrapWords } from "../settingsSections.ts";
import { environmentOf, type Machine } from "../sections/shared.ts";
import { threadKey } from "../sidebarState.ts";
import { errorText, type Feature, type FeatureKit } from "./kit.ts";

const PLUGIN = "token-economizer";
const TITLE = "TokenEconomizer";

interface Fact {
  readonly id: string;
  readonly claim: string;
  readonly source?: string;
  readonly state?: string;
  readonly staged?: boolean;
  readonly evidence?: {
    readonly confirms?: number;
    readonly contradicts?: number;
    readonly firingRate?: number | null;
  };
}

interface History {
  readonly state?: string;
  readonly reason?: string;
  readonly threads?: number;
  readonly threadsRead?: number;
  readonly turns?: number;
  readonly skipped?: Record<string, number>;
}

/** One project's micro-skills, as the plugin's `microSkills` call and topic carry it. */
interface Skills {
  readonly projectId: string;
  readonly held?: string | null;
  readonly file?: string | null;
  readonly history?: History;
  readonly skills?: ReadonlyArray<Fact>;
  readonly dropped?: ReadonlyArray<string>;
}

interface Tool {
  readonly state?: string;
  readonly unusedSessions?: number;
  readonly unusedPrompts?: number;
  readonly loadedSessions?: number;
}

/** One project's pruning evidence for one provider. */
interface Prune {
  readonly projectId: string;
  readonly provider: string;
  readonly sessions?: number;
  readonly off?: ReadonlyArray<string>;
  readonly proposed?: ReadonlyArray<string>;
  readonly pending?: ReadonlyArray<string>;
  readonly unresolved?: ReadonlyArray<string>;
  readonly away?: ReadonlyArray<string>;
  readonly unreadable?: boolean;
  readonly tools?: Record<string, Tool>;
}

/** One thing the loop guard did to a turn, as the plugin's `loopGuard` topic lists it. */
interface Recent {
  readonly runId: string;
  readonly threadId: string;
  readonly at?: string;
  readonly action?: string;
  readonly reason?: string | null;
}

interface Guard {
  readonly mode?: string;
  readonly watching?: number;
  readonly nudges?: number;
  readonly aborts?: number;
  readonly recent?: ReadonlyArray<Recent>;
}

const LOCAL: Machine = {
  id: "local",
  label: "This machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

/** A redirect as the page lists it: when, what the guard did, and why. */
export function recentLine(recent: Recent): string {
  const at = recent.at ? recent.at.slice(0, 16).replace("T", " ") : "";
  const did = recent.action === "stop" ? "offered to stop" : "redirected";
  return [at, did, recent.reason ?? ""].filter((part) => part !== "").join(" · ");
}

const plural = (count: number, one: string) => `${count} ${one}${count === 1 ? "" : "s"}`;

const SKILLS_MODES: Record<string, string> = {
  envfacts: "Learns environment facts from turns",
  on: "Learns from turns and asks the model",
};

const factState = (state: string | undefined) =>
  state === "ACTIVE"
    ? "active"
    : state === "CANDIDATE"
      ? "forming"
      : state === "RETIRED"
        ? "retired"
        : String(state ?? "").toLowerCase();

const providerLabel = (provider: string) =>
  provider === "claudeAgent" ? "Claude" : provider === "codex" ? "Codex" : provider;

const toolState = (state: string | undefined) =>
  state === "off"
    ? "Off"
    : state === "proposed"
      ? "Proposed"
      : state === "kept"
        ? "Given back"
        : "";

/** A fact's evidence in the words of the plugin's page. */
export function factEvidence(fact: Fact): string {
  const evidence = fact.evidence ?? {};
  const rate = evidence.firingRate;
  return [
    fact.source === "proposer" ? "proposed by the model" : "learned from turns",
    factState(fact.state) + (fact.staged ? ", staged" : ""),
    `confirmed by ${plural(evidence.confirms ?? 0, "turn")}` +
      ((evidence.contradicts ?? 0) > 0 ? `, contradicted by ${evidence.contradicts}` : ""),
    rate === null || rate === undefined ? "not yet exercised" : `fires ${Math.round(rate * 100)}%`,
  ].join(" · ");
}

/** What a project's import from earlier threads came to, and what it left out. */
export function importLine(history: History | undefined): string {
  const read = `read ${history?.threadsRead ?? 0} of ${history?.threads ?? 0} thread(s)`;
  let line: string;
  switch (history?.state ?? "none") {
    case "running":
      line =
        history?.threads === undefined
          ? "Import from earlier threads: planning"
          : `Import from earlier threads: running, ${read}`;
      break;
    case "done":
      line = `Import from earlier threads: done, ${read}, ${plural(history?.turns ?? 0, "turn")} learned from`;
      break;
    case "stopped":
      line = `Import from earlier threads: stopped (${history?.reason ?? ""}), ${read}`;
      break;
    case "skipped":
      line = `Import from earlier threads: skipped, ${history?.reason ?? ""}`;
      break;
    default:
      return "Not imported from earlier threads";
  }
  const skipped = history?.skipped ?? {};
  const left = Object.keys(skipped)
    .sort()
    .map((reason) => `${reason}: ${skipped[reason]}`)
    .join(", ");
  return left ? `${line}; left out ${left}` : line;
}

const toolLine = (tool: Tool) =>
  `unused for the last ${tool.unusedSessions ?? 0} conversation(s) and ${tool.unusedPrompts ?? 0} prompt(s); loaded in ${tool.loadedSessions ?? 0}`;

/**
 * The TokenEconomizer plugin's page in the terminal. The page draws with the desktop's
 * bricks, which a terminal does not have, so this reads and acts through the plugin's own
 * calls (`status`, `microSkills*`, `toolPrune*`) and follows its topics, never polling: what
 * the loop guard did, each project's learned facts (drop, restore, forget, read a held file
 * again) and import, and tool pruning's tools per project and provider (apply, give back).
 */
export function createTokenEconomizerFeature(kit: FeatureKit): Feature {
  // The machine whose page is open: every call and watch addresses it, as Settings does
  // (nothing for the MC the terminal is connected to, else the member's environment id).
  let machine: Machine = LOCAL;
  // With a cluster to pick from, the root's title says whose page it is.
  let several = false;
  const call = <T>(method: string, input: unknown = {}) =>
    kit.client.mcCall<T>("plugins.call", { id: PLUGIN, method, input }, environmentOf(machine));
  const topic = (name: string, onValue: (value: unknown) => void) =>
    kit.client.subscribePluginTopic(PLUGIN, name, onValue, environmentOf(machine));

  let guard: Guard | null = null;
  let pruneTopic: { mode?: string; projects?: Prune[]; unreadable?: string[] } | null = null;
  let named: Prune[] = [];
  const asked = new Set<string>();
  let listing: { mode?: string; projects: Skills[] } | null = null;
  // The projects whose own topic is followed, the root's three topics, and the open view.
  let watches: Array<() => void> = [];
  const projectWatches = new Map<string, () => void>();
  type View = { kind: "root" } | { kind: "skills"; id: string } | { kind: "prune"; key: string };
  let view: View = { kind: "root" };

  const projectName = (id: string) =>
    kit.store.getState().shell?.projects.find((project) => project.id === id)?.title ?? id;
  const machineProjectIds = () => {
    const shell = kit.store.getState().shell;
    const home = machine.local ? shell?.machines?.[0]?.id : machine.id;
    return (shell?.projects ?? [])
      .filter((project) => project.machineId === undefined || project.machineId === home)
      .map((project) => project.id);
  };

  const pruneKey = (prune: Prune) => `${prune.projectId}:${prune.provider}`;
  // The topic's evidence, then what only a call by name found.
  const prunes = (): Prune[] => {
    const listed = pruneTopic?.projects ?? [];
    const keys = new Set(listed.map(pruneKey));
    return [...listed, ...named.filter((each) => !keys.has(pruneKey(each)))];
  };
  const unreadable = (): string[] =>
    pruneTopic?.unreadable ?? [
      ...new Set(
        prunes()
          .filter((each) => each.unreadable)
          .map((each) => each.provider),
      ),
    ];
  const skillsOf = (id: string) => listing?.projects.find((entry) => entry.projectId === id);

  const takeSkills = (entry: Skills | undefined | null) => {
    if (!entry?.projectId || listing === null) return;
    const known = listing.projects.some((each) => each.projectId === entry.projectId);
    listing = {
      ...listing,
      projects: known
        ? listing.projects.map((each) => (each.projectId === entry.projectId ? entry : each))
        : [...listing.projects, entry],
    };
  };

  // --- drawing --------------------------------------------------------------------------

  const guardLine = () => {
    if (guard === null) return "Waiting for TokenEconomizer…";
    const mode =
      (
        { nudge: "Redirects stuck agents", watch: "Only watching", off: "Off" } as Record<
          string,
          string
        >
      )[guard.mode ?? ""] ?? guard.mode;
    return [
      mode,
      `${plural(guard.watching ?? 0, "turn")} watched now`,
      plural(guard.nudges ?? 0, "redirect"),
      `${plural(guard.aborts ?? 0, "stop")} offered`,
    ].join(" · ");
  };

  const rootOptions = () => {
    const options: Array<{ label: string; description?: string; value: string }> = [
      { label: "Loop guard", description: guardLine(), value: "guard" },
    ];
    // The plugin keeps them newest first: the five latest, each with its way to its thread.
    for (const recent of (guard?.recent ?? []).slice(0, 5))
      options.push({
        label: recentLine(recent),
        description: "Open thread",
        value: `recent:${recent.threadId}`,
      });
    const mode = listing ? SKILLS_MODES[listing.mode ?? ""] : undefined;
    const projects = listing?.projects ?? [];
    if (listing === null) options.push({ label: "Micro-skills", description: "…", value: "none" });
    else if (projects.length === 0)
      options.push({
        label: "Micro-skills: nothing learned yet",
        description: mode ?? "Off. Turn them on in the plugin's settings.",
        value: "none",
      });
    for (const entry of projects) {
      options.push({
        label: `Micro-skills: ${projectName(entry.projectId)}${entry.held ? " (held)" : ""}`,
        description: entry.held
          ? "held"
          : `${plural(entry.skills?.length ?? 0, "fact")} · ${importLine(entry.history)}`,
        value: `skills:${entry.projectId}`,
      });
    }
    if (pruneTopic !== null) {
      const modeName =
        (
          {
            auto: "Turns unused tools off once a project is quiet",
            propose: "Proposes unused tools; you apply them",
            off: "Off",
          } as Record<string, string>
        )[pruneTopic.mode ?? ""] ?? pruneTopic.mode;
      if (prunes().length === 0)
        options.push({
          label: "Tool pruning: no evidence yet",
          description: modeName ?? "",
          value: "none",
        });
      const held = unreadable();
      if (held.length > 0)
        options.push({
          label: `Tool pruning held for ${held.map(providerLabel).join(", ")}`,
          description:
            "Uses saved earlier could not be read, so nothing is turned off. Apply or restore that provider's tools, or change the mode in the plugin's settings.",
          value: "none",
        });
    }
    for (const prune of prunes()) {
      options.push({
        label: `Tool pruning: ${projectName(prune.projectId)}, ${providerLabel(prune.provider)}`,
        description: [
          plural(prune.sessions ?? 0, "conversation"),
          `${(prune.off ?? []).length} off`,
          `${(prune.proposed ?? []).length} proposed`,
        ].join(" · "),
        value: `prune:${pruneKey(prune)}`,
      });
    }
    return options;
  };

  const skillsView = (id: string) => {
    const entry = skillsOf(id);
    const options: Array<{ label: string; description?: string; value: string }> = [];
    if (!entry) return { title: `${TITLE} · ${projectName(id)}`, options, trailing: true };
    const width = kit.textWidth();
    if (entry.held) {
      // A held project's file does not read: nothing is learned, stated, dropped or
      // forgotten there until it does, so it shows why and where, and reads again.
      for (const line of wrapWords(
        `Held: ${entry.held} Nothing is learned or stated on this project until it reads again. Repair or remove the file, then read it again.`,
        width,
      ))
        options.push({ label: line, value: "none" });
      if (entry.file) options.push({ label: entry.file, value: "none" });
      options.push({ label: "Read again", value: "readAgain" });
    } else {
      options.push({
        label: importLine(entry.history),
        description: "Choose to forget every fact learned here and import again",
        value: "forget",
      });
      for (const fact of entry.skills ?? [])
        options.push({
          label: fact.claim,
          description: factEvidence(fact),
          value: `fact:${fact.id}`,
        });
      for (const dropped of entry.dropped ?? [])
        options.push({
          label: `Dropped: ${dropped}, never staged or learned again`,
          description: "Choose to restore it",
          value: `dropped:${dropped}`,
        });
    }
    return { title: `${TITLE} · ${projectName(id)}`, options, trailing: true };
  };

  const pruneView = (key: string) => {
    const prune = prunes().find((each) => pruneKey(each) === key);
    const options: Array<{ label: string; description?: string; value: string }> = [];
    const title = prune
      ? `${TITLE} · ${projectName(prune.projectId)}, ${providerLabel(prune.provider)}`
      : TITLE;
    if (!prune) return { title, options, trailing: true };
    const width = kit.textWidth();
    const unresolved = prune.unresolved ?? [];
    if (unresolved.length > 0)
      for (const line of wrapWords(
        `Nothing is turned off for this project's new conversations until ${unresolved.length} thread(s) are read back: turns of them were heard only in part. Each new conversation here tries again; a deleted thread stops holding it.`,
        width,
      ))
        options.push({ label: line, value: "none" });
    for (const thread of unresolved)
      options.push({ label: `Holding pruning off: ${thread}`, value: "none" });
    for (const thread of prune.away ?? [])
      options.push({
        label: `Away on another machine, holding nothing off until it comes back: ${thread}`,
        value: "none",
      });
    if ((prune.pending ?? []).length > 0)
      options.push({
        label: `Waiting for the project to be quiet to turn off: ${prune.pending!.join(", ")}`,
        value: "none",
      });
    if ((prune.proposed ?? []).length > 0)
      options.push({
        label: "Apply proposal",
        description: "Turns the proposed tools off from the project's next conversation.",
        value: "applyAll",
      });
    if ((prune.off ?? []).length > 0) options.push({ label: "Give all back", value: "restoreAll" });
    const tools = prune.tools ?? {};
    for (const name of Object.keys(tools).sort()) {
      const tool = tools[name]!;
      if (!["off", "proposed", "kept"].includes(tool.state ?? "")) continue;
      options.push({
        label: `${name} · ${toolState(tool.state)}`,
        description: `${toolLine(tool)} — choose to ${tool.state === "off" ? "give it back" : "turn it off"}`,
        value: `tool:${name}`,
      });
    }
    return { title, options, trailing: true };
  };

  const current = () => {
    if (view.kind === "skills") return skillsView(view.id);
    if (view.kind === "prune") return pruneView(view.key);
    return {
      title: several ? `${TITLE} · ${machine.label}` : TITLE,
      options: rootOptions(),
      trailing: false,
    };
  };

  const refused = (error: unknown) => kit.status(`Could not ask: ${errorText(error)}`, "error");

  /** Run one of the plugin's calls; what it refuses is told on the status line. */
  const act = <T>(method: string, input: unknown, done?: (result: T) => void) => {
    busy++;
    return kit.track(
      call<T>(method, input)
        .then((result) => {
          done?.(result);
        }, refused)
        .finally(() => {
          busy--;
          // Choosing closed the picker so the result shows; but a person who has since
          // opened something else is not given the page back over it.
          const select = kit.state.get("select") as { open?: boolean; title?: string };
          render(!(select?.open === true && !select.title?.startsWith(TITLE)));
        }),
    );
  };

  const factMenu = (id: string, factId: string) => {
    const fact = skillsOf(id)?.skills?.find((each) => each.id === factId);
    if (!fact) return;
    kit.menu({
      title: `${TITLE} · fact`,
      options: [{ label: "Drop", description: fact.claim, value: "drop" }],
      returnMode: "compose",
      onChoose: () =>
        void act<{ projects?: Skills[] }>(
          "microSkills.drop",
          { projectId: id, id: factId },
          (result) => takeSkills(result?.projects?.[0]),
        ),
    });
  };

  // The terminal's list holds the threads of every member it reaches, so a redirect's thread
  // opens wherever it lives; one missing from the list is gone, or its machine is out of reach,
  // unless the list left settled threads out.
  const openThread = (threadId: string) => {
    const shell = kit.store.getState().shell;
    const known = shell?.threads.some((thread) => thread.id === threadId);
    if (!known && !shell?.settledLeftOut?.length) {
      kit.status(
        machine.local
          ? "That thread is no longer here."
          : `That thread is not in this terminal's list: it was removed, or ${machine.label} is out of reach.`,
        "info",
      );
      return;
    }
    kit.dispatch("thread.open", { key: threadKey(threadId) });
  };

  const choose = (value: string) => {
    if (value === "back") {
      view = { kind: "root" };
      render(true);
      return;
    }
    if (view.kind === "root") {
      if (value.startsWith("recent:")) {
        openThread(value.slice(7));
        return;
      }
      if (value.startsWith("skills:")) view = { kind: "skills", id: value.slice(7) };
      else if (value.startsWith("prune:")) view = { kind: "prune", key: value.slice(6) };
      render(true);
      return;
    }
    if (view.kind === "skills") {
      const id = view.id;
      const take = (result: { projects?: Skills[] }) => takeSkills(result?.projects?.[0]);
      if (value === "readAgain") void act("microSkills", { projectId: id }, take);
      else if (value === "forget") void act("microSkills.forget", { projectId: id }, take);
      else if (value.startsWith("fact:")) factMenu(id, value.slice(5));
      else if (value.startsWith("dropped:"))
        void act("microSkills.restore", { projectId: id, id: value.slice(8) }, take);
      else render(true);
      return;
    }
    const key = view.key;
    const prune = prunes().find((each) => pruneKey(each) === key);
    if (!prune) return;
    const target = { projectId: prune.projectId, provider: prune.provider };
    if (value === "applyAll") void act("toolPruneApply", target);
    else if (value === "restoreAll") void act("toolPruneRestore", target);
    else if (value.startsWith("tool:")) {
      const name = value.slice(5);
      const off = prune.tools?.[name]?.state === "off";
      void act(off ? "toolPruneRestore" : "toolPruneApply", { ...target, tools: [name] });
    } else render(true);
  };

  // Requests of ours still out: a picker closed by choosing is not a page that was left.
  let busy = 0;

  /**
   * Draw the current view. A live change (`show` false) redraws it in place at the cursor
   * it had, and only while it is the open picker; once the page is left it stops following.
   * Choosing closes the picker first, so what a choice leads to is shown.
   */
  const render = (show = false) => {
    const select = kit.state.get("select") as { open?: boolean; title?: string; index?: number };
    const shown = current();
    const same = select?.open === true && select.title === shown.title;
    if (!show && !same) {
      if (busy === 0 && (select?.open !== true || !select.title?.startsWith(TITLE))) unwatch();
      return;
    }
    kit.menu({
      title: shown.title,
      ...(same && select.index !== undefined ? { index: select.index } : {}),
      options:
        shown.options.length > 0 ? shown.options : [{ label: "Nothing here yet", value: "back" }],
      ...(shown.trailing ? { trailing: { label: "Back", value: "back" } } : {}),
      onChoose: choose,
    });
  };

  // --- following -----------------------------------------------------------------------

  const unwatch = () => {
    for (const stop of watches) stop();
    for (const stop of projectWatches.values()) stop();
    watches = [];
    projectWatches.clear();
  };

  const watchProject = (id: string) => {
    if (projectWatches.has(id)) return;
    projectWatches.set(
      id,
      topic(`microSkills:${id}`, (value) => {
        if (value === null || value === undefined) return;
        takeSkills(value as Skills);
        render();
      }),
    );
  };

  const readSkills = () =>
    call<{ mode?: string; projects: Skills[] }>("microSkills").then((result) => {
      if (!result) return;
      listing = result;
      for (const entry of result.projects) watchProject(entry.projectId);
      // The project shown may have gone from the listing (never listed, or forgotten).
      render();
    });

  // The topic carries only the evidence the plugin has loaded, so each of the machine's
  // projects is also asked for by name: tools turned off before an MC restart show, and can
  // be given back, before the project's next conversation loads them.
  const askPrunes = () => {
    for (const projectId of machineProjectIds()) {
      if (asked.has(projectId)) continue;
      asked.add(projectId);
      void kit.track(
        call<{ projects?: Prune[] }>("toolPrune", { projectId }).then((result) => {
          named = [
            ...named.filter((each) => each.projectId !== projectId),
            ...(result?.projects ?? []).filter(
              (each) =>
                !(pruneTopic?.projects ?? []).some((listed) => pruneKey(listed) === pruneKey(each)),
            ),
          ];
          render();
        }, refused),
      );
    }
  };

  const openOn = (picked: Machine, many: boolean) => {
    unwatch();
    machine = picked;
    several = many;
    guard = null;
    pruneTopic = null;
    named = [];
    asked.clear();
    listing = null;
    view = { kind: "root" };
    busy++;
    // Each topic answers with its last value at once and then on every change; a null is
    // the plugin having published nothing yet.
    watches = [
      topic("loopGuard", (value) => {
        if (value === null || value === undefined) return;
        guard = value as Guard;
        render();
      }),
      topic("toolPrune", (value) => {
        if (value === null || value === undefined) return;
        pruneTopic = value as typeof pruneTopic;
        named = named.filter(
          (each) => !(pruneTopic?.projects ?? []).some((l) => pruneKey(l) === pruneKey(each)),
        );
        render();
      }),
      // A project that first learned something, or was held or freed, changes the listing.
      topic("microSkillsProjects", (value) => {
        if (value === null || value === undefined) return;
        void kit.track(readSkills().catch(refused));
      }),
    ];
    render(true);
    void kit.track(
      Promise.all([
        call<Guard>("status").then((result) => {
          if (result && guard === null) guard = result;
        }),
        call<typeof pruneTopic>("toolPrune").then((result) => {
          if (result && pruneTopic === null) pruneTopic = result;
        }),
        readSkills(),
      ])
        .then(askPrunes, (error: unknown) =>
          kit.status(`Could not read TokenEconomizer: ${errorText(error)}`, "error"),
        )
        .finally(() => {
          busy--;
          render();
        }),
    );
  };

  // This machine and the rest of its cluster, as the issue queue lists them: with more than
  // one, the user picks whose TokenEconomizer to read; an offline machine says so.
  const open = () => {
    void kit.track(
      kit.machines.read().then(
        (machines) => {
          if (machines.length <= 1) {
            openOn(machines[0] ?? LOCAL, false);
            return;
          }
          kit.menu({
            title: `${TITLE} · machine`,
            options: machines.map((each) => ({
              label: each.label,
              description: each.online ? (each.local ? "this machine" : "") : "offline",
              value: each.id,
            })),
            onChoose: (id) => {
              const picked = machines.find((each) => each.id === id);
              if (!picked) return;
              if (!picked.online) {
                kit.status(
                  `${picked.label} is offline; its TokenEconomizer cannot be read.`,
                  "error",
                );
                return;
              }
              openOn(picked, true);
            },
          });
        },
        (error: unknown) => kit.status(`Could not read the machines: ${errorText(error)}`, "error"),
      ),
    );
  };

  // The plugin is optional: its command exists while this MC runs it.
  let running = false;
  const stopPlugins = kit.client.subscribePlugins((plugins) => {
    const now = plugins.some(
      (plugin) => plugin.id === PLUGIN && plugin.enabled && plugin.status === "running",
    );
    if (now === running) return;
    running = now;
    kit.commandsChanged();
  });

  return {
    dispose: () => {
      stopPlugins();
      unwatch();
    },
    commands: () =>
      !running
        ? []
        : [
            {
              id: "tokenEconomizer.open",
              title: "TokenEconomizer…",
              keywords: "tokens loop guard micro-skills tool pruning facts",
              action: "tokenEconomizer.open",
            },
          ],
    dispatch: (action) => {
      if (action !== "tokenEconomizer.open") return false;
      open();
      return true;
    },
  };
}
