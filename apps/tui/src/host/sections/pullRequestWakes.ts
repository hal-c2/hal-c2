import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

/** `settings.pullRequestWakesEnabled` as stored: anything but false leaves the wakes on. */
export const readPullRequestWakes = (settings: Readonly<Record<string, unknown>>): boolean =>
  settings.pullRequestWakesEnabled !== false;

/**
 * Whether a thread's agent is woken when a pull request it links has news
 * (`settings.pullRequestWakesEnabled`). News while off is not marked heard,
 * so turning the wakes back on tells each thread what changed in one message.
 */
export function pullRequestWakesSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  let value: boolean | null = null;
  let error: string | null = null;
  let generation = 0;
  let saves: Promise<void> = Promise.resolve();
  let pendingSaves = 0;
  let reloadWhenDrained = false;

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  const load = () => {
    const asked = ++generation;
    void host.track(
      host
        .machines()
        .then((next) => {
          if (asked !== generation) return null;
          machines = next;
          const target = machine();
          return target ? readSettings(client, target) : null;
        })
        .then(
          (document) => {
            if (asked !== generation || document === null) return;
            // A save queued after this read was taken may store another
            // value: show the stored one only once the saves have settled.
            if (pendingSaves > 0) {
              reloadWhenDrained = true;
              return;
            }
            value = readPullRequestWakes(document.settings);
            error = null;
            host.refresh();
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            error = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  const write = (next: boolean) => {
    const target = machine();
    if (!target) return;
    // A read already in flight predates this press: dropping its result
    // keeps it from overwriting the value this save is about to store.
    generation += 1;
    value = next;
    host.refresh();
    pendingSaves += 1;
    // One save behind the other, in press order: a save that commits after a
    // newer one retries against its version and would store the older value
    // last, while the row keeps showing the newer one.
    saves = saves
      .then(() =>
        changeSettings(client, target, (settings) => ({
          ...settings,
          pullRequestWakesEnabled: next,
        })).then(
          () => host.status("Pull request wakes saved.", "success"),
          (cause: unknown) => {
            host.status(`Could not save pull request wakes: ${errorText(cause)}`, "error");
            // Reload what is stored, but only once every queued save has
            // settled, so the reload cannot read ahead of a newer save.
            reloadWhenDrained = true;
          },
        ),
      )
      .then(() => {
        pendingSaves -= 1;
        if (pendingSaves === 0 && reloadWhenDrained) {
          reloadWhenDrained = false;
          load();
        }
      });
    void host.track(saves);
  };

  return {
    id: "pullRequestWakes",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.pullRequestWakes",
        title: "Pull request wakes",
        keywords: "pull request pr wake agent checks reviews merge queue settings",
        action: "section.open",
        payload: { id: "pullRequestWakes" },
      },
    ],
    open: () => {
      value = null;
      error = null;
      machineId = null;
      load();
    },
    close: () => {
      generation += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      const target = machine();
      if (machines.length > 1 && target) {
        items.push({
          kind: "row",
          id: "machine",
          label: "Machine",
          value: target.label,
          run: () => {
            machineId = machines[(machines.indexOf(target) + 1) % machines.length]!.id;
            value = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      const current = value;
      if (current === null) {
        if (error === null) items.push({ kind: "note", text: "Reading pull request wakes…" });
        return { title: "pull request wakes", items };
      }
      items.push({
        kind: "row",
        id: "pullRequestWakes",
        label: "Pull request wakes",
        value: current ? "On" : "Off",
        tone: "accent",
        run: () => write(!current),
      });
      items.push({
        kind: "note",
        text: current
          ? "A thread's agent is woken when a pull request it links has news — a review, a comment, failing checks, a conflict, the merge queue, a merge or a close — so agents never poll the host themselves."
          : "No thread is woken for its pull requests. Links still sync for the sidebar, and news from meanwhile is told in one message when the wakes are turned back on.",
      });
      return { title: "pull request wakes", items };
    },
  };
}
