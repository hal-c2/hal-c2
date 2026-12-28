import type { TuiClient } from "../connection.ts";
import type { StoreState } from "../store.ts";

// What the automations that wrote into the open thread are called. A message carries its
// automation's id only, so the list is followed while the open thread has such a message, on
// the machine the thread lives on: ids of another machine's automations mean nothing here.

export interface AutomationTitles {
  /** The open thread, and whether an automation wrote into it. */
  readonly follow: (next: Pick<StoreState, "detail" | "shell">, wanted: boolean) => void;
  /** The automation's title; null when it was deleted, undefined until the list has come. */
  readonly title: (taskId: string) => string | null | undefined;
  /** The machine they are on, as `section.open` takes it; undefined is the connected one. */
  readonly environmentId: () => string | undefined;
  readonly dispose: () => void;
}

export function createAutomationTitles(options: {
  readonly client: Pick<TuiClient, "subscribeScheduledTasks">;
  /** A title came, changed or went. */
  readonly changed: () => void;
}): AutomationTitles {
  let titles: ReadonlyMap<string, string> | null = null;
  let environmentId: string | undefined;
  let followed: string | null = null;
  let stop: (() => void) | null = null;

  const unfollow = () => {
    stop?.();
    stop = null;
    followed = null;
  };

  return {
    follow: ({ detail, shell }, wanted) => {
      if (!detail || !wanted) {
        unfollow();
        titles = null;
        return;
      }
      const row = shell?.threads.find(({ id }) => id === detail.id);
      const id = shell?.projects.find((project) => project.id === row?.projectId)?.machineId;
      const peer =
        id === undefined || id === shell?.machines?.[0]?.id
          ? null
          : shell?.machines?.find((machine) => machine.id === id);
      const machine = peer === null ? undefined : id;
      // A machine that comes back is asked again; meanwhile its titles are the last ones known.
      const key = peer === null ? "home" : `${id}\0${peer?.online === true}`;
      if (key === followed) return;
      unfollow();
      if (machine !== environmentId) titles = null;
      environmentId = machine;
      followed = key;
      if (peer !== null && peer?.online !== true) return;
      stop = options.client.subscribeScheduledTasks((tasks) => {
        if (followed !== key) return;
        const next = new Map(tasks.map((task) => [task.id as string, task.title]));
        const same =
          titles?.size === next.size &&
          [...next].every(([task, title]) => titles?.get(task) === title);
        titles = next;
        if (!same) options.changed();
      }, machine);
    },
    title: (taskId) => (titles === null ? undefined : (titles.get(taskId) ?? null)),
    environmentId: () => environmentId,
    dispose: unfollow,
  };
}
