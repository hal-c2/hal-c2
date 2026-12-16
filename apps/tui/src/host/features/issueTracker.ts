import { errorText, type Feature, type FeatureKit } from "./kit.ts";

interface Issue {
  readonly repository: string;
  readonly number: number;
  readonly title: string;
  readonly labels?: ReadonlyArray<string>;
}

interface Run {
  readonly id: string;
  readonly status: string;
  readonly action: string;
  readonly repository?: string;
  readonly number?: number;
  readonly title?: string | null;
  readonly summary?: string | null;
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

/**
 * The issue tracker plugin's queue in the terminal. The plugin's own page draws with the
 * desktop's bricks, which a terminal does not have, so this reads the same `tracker` snapshot
 * through the plugin's calls: the open issues, and the proposals waiting for the user, which
 * only Apply sends to GitHub.
 */
export function createIssueTrackerFeature(kit: FeatureKit): Feature {
  const call = <T>(method: string, input: unknown = {}) =>
    kit.client.mcCall<T>("plugins.call", { id: "issue-tracker", method, input });

  const proposal = (run: Run) =>
    kit.menu({
      title: runTitle(run),
      options: [
        {
          label: "Apply",
          description: run.summary ?? "Sends its labels and comments to GitHub.",
          value: "apply",
        },
        {
          label: "Dismiss",
          description: "Drops the proposal without changing GitHub.",
          value: "discard",
        },
      ],
      returnMode: "compose",
      onChoose: (method) => {
        void kit.track(
          call(method, { runId: run.id }).then(
            () =>
              kit.status(
                method === "apply" ? `Applied: ${runTitle(run)}.` : "Proposal dismissed.",
                "success",
              ),
            (error: unknown) => kit.status(`Could not ${method}: ${errorText(error)}`, "error"),
          ),
        );
      },
    });

  const issue = (entry: Issue) =>
    kit.menu({
      title: `${entry.repository}#${entry.number}`,
      options: [
        { label: "Ask for a follow-up", description: entry.title, value: "followUp" },
        { label: "Summarise", description: entry.title, value: "summarise" },
      ],
      onChoose: (method) => {
        void kit.track(
          call(method, { repository: entry.repository, number: entry.number }).then(
            () =>
              kit.status(
                `Asked for a ${method === "followUp" ? "follow-up" : "summary"} on ${entry.repository}#${entry.number}; its proposal appears in the queue.`,
                "info",
              ),
            (error: unknown) => kit.status(`Could not ask: ${errorText(error)}`, "error"),
          ),
        );
      },
    });

  const open = () => {
    void kit.track(
      call<Snapshot>("tracker").then(
        (snapshot) => {
          const waiting = (snapshot.runs ?? []).filter((run) => run.status === "proposed");
          const issues = snapshot.issues ?? [];
          if (waiting.length + issues.length === 0) {
            kit.status(snapshot.problem ?? "The issue queue is empty.", "info");
            return;
          }
          kit.menu({
            title: "issue queue",
            searchable: true,
            options: [
              ...waiting.map((run) => ({
                label: `Proposal: ${runTitle(run)}`,
                description: run.summary ?? "Waiting for you",
                value: `run:${run.id}`,
              })),
              ...issues.map((entry) => ({
                label: `${entry.repository}#${entry.number} ${entry.title}`,
                description: (entry.labels ?? []).join(", "),
                value: `issue:${entry.repository}#${entry.number}`,
              })),
            ],
            onChoose: (value) => {
              if (value.startsWith("run:")) {
                const run = waiting.find((each) => `run:${each.id}` === value);
                if (run) proposal(run);
                return;
              }
              const entry = issues.find(
                (each) => `issue:${each.repository}#${each.number}` === value,
              );
              if (entry) issue(entry);
            },
          });
        },
        (error: unknown) =>
          kit.status(`Could not read the issue queue: ${errorText(error)}`, "error"),
      ),
    );
  };

  // The plugin is optional: its command exists while this MC runs it, and goes when it
  // stops or is removed (`plugins` follows the MC's own list).
  let running = false;
  const stop = kit.client.subscribePlugins((plugins) => {
    const now = plugins.some(
      (plugin) => plugin.id === "issue-tracker" && plugin.enabled && plugin.status === "running",
    );
    if (now === running) return;
    running = now;
    kit.commandsChanged();
  });

  return {
    dispose: stop,
    commands: () =>
      !running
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
