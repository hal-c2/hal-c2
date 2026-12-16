import { wrapWords } from "../settingsSections.ts";
import { environmentOf, type Machine } from "../sections/shared.ts";
import { errorText, type Feature, type FeatureKit } from "./kit.ts";

interface Issue {
  readonly repository: string;
  readonly number: number;
  readonly title: string;
  readonly labels?: ReadonlyArray<string>;
}

/** One issue in a run's report: what Apply sets on it and posts to it. */
interface Item {
  readonly repository: string;
  readonly number: number;
  readonly priority?: string | null;
  readonly labels?: ReadonlyArray<string>;
  readonly comment?: string | null;
}

interface Run {
  readonly id: string;
  readonly status: string;
  readonly action: string;
  readonly repository?: string;
  readonly number?: number;
  readonly title?: string | null;
  readonly summary?: string | null;
  readonly error?: string | null;
  readonly report?: { readonly summary?: string; readonly items?: ReadonlyArray<Item> } | null;
}

interface Snapshot {
  readonly issues?: ReadonlyArray<Issue>;
  readonly runs?: ReadonlyArray<Run>;
  readonly problem?: string | null;
}

const runTitle = (run: Run) =>
  run.title ||
  (run.action === "prioritise"
    ? `Prioritise ${run.repository}`
    : `${run.action === "followUp" ? "Follow up on" : "Summarise"} ${run.repository}#${run.number}`);

/** A run's status in the words of the plugin's Issues page. */
export function runStatus(status: string): string {
  switch (status) {
    case "running":
      return "Running";
    case "proposed":
      return "Waiting for you";
    case "applying":
      return "Applying…";
    case "applied":
      return "Applied";
    case "done":
      return "Nothing to apply";
    case "discarded":
      return "Dismissed";
    case "failed":
      return "Failed";
    default:
      return status;
  }
}

const isRun = (value: unknown): value is Run =>
  typeof value === "object" && value !== null && typeof (value as Run).status === "string";

/**
 * A proposal as the user reads it before Apply, in lines of at most `width` cells: the whole
 * summary, then each issue with the priority and labels Apply sets and the comment it posts.
 */
export function proposalLines(run: Run, width: number): string[] {
  const summary = run.report?.summary ?? run.summary ?? "";
  const lines = summary ? wrapWords(summary, width) : [];
  for (const item of run.report?.items ?? []) {
    const labels = item.labels ?? [];
    const sets = [
      item.priority ? `priority: ${item.priority}` : null,
      labels.length > 0 ? `labels: ${labels.join(", ")}` : null,
    ].filter((each) => each !== null);
    lines.push(...wrapWords([`${item.repository}#${item.number}`, ...sets].join(" · "), width));
    if (item.comment)
      lines.push(...wrapWords(`Comment: ${item.comment}`, width - 2).map((line) => `  ${line}`));
  }
  return lines.filter((line) => line !== "");
}

/**
 * The issue tracker plugin's queue in the terminal. The plugin's own page draws with the
 * desktop's bricks, which a terminal does not have, so this reads the same `tracker` snapshot
 * through the plugin's calls: the open issues, and the proposals waiting for the user, which
 * only Apply sends to GitHub.
 */
export function createIssueTrackerFeature(kit: FeatureKit): Feature {
  // Every call and watch below addresses the machine whose queue is open, as Settings does:
  // nothing for the MC the terminal is connected to, else the member's environment id.
  const call = <T>(machine: Machine, method: string, input: unknown = {}) =>
    kit.client.mcCall<T>(
      "plugins.call",
      { id: "issue-tracker", method, input },
      environmentOf(machine),
    );

  // Runs whose Apply is still settling, each with its `tracker` watch.
  const following = new Map<string, () => void>();

  // What an Apply came to, from the run as the plugin publishes it: a successful call is not
  // enough, since a caller whose stale claim another took over still gets the run back while
  // that successor applies it, and the successor can fail. False while it is still applying.
  const settled = (run: Run): boolean => {
    if (run.status === "applying") return false;
    if (run.status === "applied") kit.status(`Applied: ${runTitle(run)}.`, "success");
    else if (run.status === "proposed")
      kit.status(`Could not apply: ${run.error || "the proposal is back in the queue."}`, "error");
    else kit.status(`${runStatus(run.status)}: ${runTitle(run)}.`, "info");
    return true;
  };

  const follow = (machine: Machine, run: Run) => {
    const key = `${machine.id}|${run.id}`;
    if (following.has(key)) return;
    kit.status(`Applying: ${runTitle(run)}…`, "info");
    let done = false;
    let stop: (() => void) | null = null;
    const finish = () => {
      done = true;
      following.delete(key);
      stop?.();
    };
    // The topic answers with its last value at once, so this can finish before it returns.
    stop = kit.client.subscribePluginTopic(
      "issue-tracker",
      "tracker",
      (value) => {
        const now = (value as Snapshot | null)?.runs?.find((each) => each.id === run.id);
        if (now && settled(now)) finish();
      },
      environmentOf(machine),
    );
    if (done) stop();
    else following.set(key, stop);
  };

  const apply = (machine: Machine, run: Run) =>
    kit.track(
      call(machine, "apply", { runId: run.id }).then(
        (result) => {
          if (!isRun(result) || !settled(result)) follow(machine, run);
        },
        (error: unknown) => kit.status(`Could not apply: ${errorText(error)}`, "error"),
      ),
    );

  // A run as the user reads it: why it failed, then its proposal, then what it still takes.
  // Its text rows come first, so the cursor walks past everything Apply sends before it
  // reaches Apply; Enter on a text row keeps the run open where it was.
  const runView = (machine: Machine, run: Run, index?: number) => {
    const width = kit.textWidth();
    const lines = [...(run.error ? wrapWords(run.error, width) : []), ...proposalLines(run, width)];
    const actions = [
      ...(run.status === "proposed"
        ? [
            {
              label: "Apply",
              description: "Sets the labels and posts the comments above on GitHub.",
              value: "apply",
            },
          ]
        : []),
      // Like the Issues page: a run with nothing to apply can be dismissed too.
      ...(run.status === "proposed" || run.status === "done"
        ? [
            {
              label: "Dismiss",
              description: "Drops the proposal without changing GitHub.",
              value: "discard",
            },
          ]
        : []),
    ];
    if (lines.length + actions.length === 0) {
      kit.status(`${runStatus(run.status)}: ${runTitle(run)}.`, "info");
      return;
    }
    kit.menu({
      title: `${runTitle(run)} · ${runStatus(run.status)}`,
      ...(index === undefined ? {} : { index }),
      options: [...lines.map((line, at) => ({ label: line, value: `read:${at}` })), ...actions],
      returnMode: "compose",
      onChoose: (method) => {
        if (method.startsWith("read:")) {
          runView(machine, run, Number(method.slice("read:".length)));
          return;
        }
        if (method === "apply") {
          void apply(machine, run);
          return;
        }
        void kit.track(
          call(machine, "discard", { runId: run.id }).then(
            () => kit.status("Proposal dismissed.", "success"),
            (error: unknown) => kit.status(`Could not discard: ${errorText(error)}`, "error"),
          ),
        );
      },
    });
  };

  const issue = (machine: Machine, entry: Issue) =>
    kit.menu({
      title: `${entry.repository}#${entry.number}`,
      options: [
        { label: "Ask for a follow-up", description: entry.title, value: "followUp" },
        { label: "Summarise", description: entry.title, value: "summarise" },
        {
          label: "Implement",
          description: "Starts the implementing agent on this issue in a worktree of its own.",
          value: "implement",
        },
      ],
      onChoose: (method) => {
        const told =
          method === "implement"
            ? "Asked to implement"
            : `Asked for a ${method === "followUp" ? "follow-up" : "summary"} on`;
        void kit.track(
          call(machine, method, { repository: entry.repository, number: entry.number }).then(
            () =>
              kit.status(
                method === "implement"
                  ? `${told} ${entry.repository}#${entry.number}; its thread starts in a worktree of its own.`
                  : `${told} ${entry.repository}#${entry.number}; the queue shows how it goes.`,
                "info",
              ),
            (error: unknown) =>
              kit.status(
                `Could not ${method === "implement" ? "implement" : "ask"}: ${errorText(error)}`,
                "error",
              ),
          ),
        );
      },
    });

  const prioritise = (machine: Machine, repository: string) =>
    kit.track(
      call(machine, "prioritise", { repository }).then(
        () => kit.status(`Asked to prioritise ${repository}; the queue shows how it goes.`, "info"),
        (error: unknown) => kit.status(`Could not prioritise: ${errorText(error)}`, "error"),
      ),
    );

  // One machine's queue: its `tracker` snapshot, read on that machine.
  const openQueue = (machine: Machine, several: boolean) => {
    void kit.track(
      call<Snapshot>(machine, "tracker").then(
        (snapshot) => {
          // Every run, newest first as the plugin keeps them, each saying how it stands, so
          // one still running, failed, or with nothing to apply is not mistaken for none.
          const runs = snapshot.runs ?? [];
          const issues = snapshot.issues ?? [];
          // A repository that could not be read says so, even beside the ones that could.
          if (snapshot.problem) kit.status(snapshot.problem, "error");
          if (runs.length + issues.length === 0) {
            if (!snapshot.problem) kit.status("The issue queue is empty.", "info");
            return;
          }
          // Like the page: prioritising works on a repository that has issues listed.
          const repositories = [...new Set(issues.map((entry) => entry.repository))];
          kit.menu({
            title: several ? `issue queue · ${machine.label}` : "issue queue",
            searchable: true,
            options: [
              ...runs.map((run) => {
                const note = run.error || run.summary;
                return {
                  label: `${runStatus(run.status)}: ${runTitle(run)}`,
                  ...(note ? { description: note } : {}),
                  value: `run:${run.id}`,
                };
              }),
              ...issues.map((entry) => ({
                label: `${entry.repository}#${entry.number} ${entry.title}`,
                description: (entry.labels ?? []).join(", "),
                value: `issue:${entry.repository}#${entry.number}`,
              })),
              ...repositories.map((repository) => ({
                label: `Prioritise ${repository}`,
                description: "Starts the prioritising agent on this repository's queue.",
                value: `prioritise:${repository}`,
              })),
            ],
            onChoose: (value) => {
              if (value.startsWith("run:")) {
                const run = runs.find((each) => `run:${each.id}` === value);
                if (run) runView(machine, run);
                return;
              }
              if (value.startsWith("prioritise:")) {
                void prioritise(machine, value.slice("prioritise:".length));
                return;
              }
              const entry = issues.find(
                (each) => `issue:${each.repository}#${each.number}` === value,
              );
              if (entry) issue(machine, entry);
            },
          });
        },
        (error: unknown) =>
          kit.status(`Could not read the issue queue: ${errorText(error)}`, "error"),
      ),
    );
  };

  // This machine and the rest of its cluster, as the plugin tabs list them: with more than
  // one, the user picks whose queue to read; an offline machine says so.
  const open = () => {
    void kit.track(
      kit.machines.read().then(
        (all) => {
          // Only machines that run the plugin; an offline one cannot say, so it stays and
          // says it is offline when picked.
          const machines = all.filter((machine) => !machine.online || runsOn.has(machine.id));
          if (!machines.some((machine) => runsOn.has(machine.id))) {
            kit.status("No machine runs the issue tracker plugin.", "error");
            return;
          }
          if (all.length <= 1) {
            openQueue(machines[0]!, false);
            return;
          }
          kit.menu({
            title: "issue queue · machine",
            options: machines.map((machine) => ({
              label: machine.label,
              description: machine.online ? (machine.local ? "this machine" : "") : "offline",
              value: machine.id,
            })),
            onChoose: (id) => {
              const machine = machines.find((each) => each.id === id);
              if (!machine) return;
              if (!machine.online) {
                kit.status(`${machine.label} is offline; its issue queue cannot be read.`, "error");
                return;
              }
              openQueue(machine, true);
            },
          });
        },
        (error: unknown) =>
          kit.status(`Could not read the issue queue: ${errorText(error)}`, "error"),
      ),
    );
  };

  // The plugin is optional, and each machine of the cluster runs its own plugins: the command
  // exists while any reachable machine runs it, and goes when none does. Machines are followed
  // as the plugin tabs follow them (`machines.follow`), each with its own plugins list.
  const runsOn = new Set<string>();
  const watching = new Map<string, () => void>();
  let anyRuns = false;
  const refresh = () => {
    const now = runsOn.size > 0;
    if (now === anyRuns) return;
    anyRuns = now;
    kit.commandsChanged();
  };
  const followMachines = (machines: ReadonlyArray<Machine>) => {
    for (const [id, unwatch] of watching) {
      if (machines.some((machine) => machine.id === id)) continue;
      unwatch();
      watching.delete(id);
      runsOn.delete(id);
    }
    for (const machine of machines) {
      if (watching.has(machine.id)) continue;
      watching.set(
        machine.id,
        kit.client.subscribePlugins((plugins) => {
          const runs = plugins.some(
            (plugin) =>
              plugin.id === "issue-tracker" && plugin.enabled && plugin.status === "running",
          );
          if (runs) runsOn.add(machine.id);
          else runsOn.delete(machine.id);
          refresh();
        }, environmentOf(machine)),
      );
    }
    refresh();
  };
  const stop = kit.machines.follow(followMachines);
  // Following delivers the list already known; this read delivers it if it is new.
  void kit.track(kit.machines.read().catch(() => undefined));

  return {
    dispose: () => {
      stop();
      for (const unwatch of watching.values()) unwatch();
      watching.clear();
      for (const unwatch of following.values()) unwatch();
      following.clear();
    },
    commands: () =>
      !anyRuns
        ? []
        : [
            {
              id: "issues.queue",
              title: "Issue queue…",
              keywords: "github triage proposals",
              action: "issues.queue",
            },
          ],
    dispatch: (action) => {
      if (action !== "issues.queue") return false;
      open();
      return true;
    },
  };
}
