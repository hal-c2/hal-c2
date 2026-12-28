import { expect, it } from "bun:test";

import { createAutomationTitles } from "./automationTitles.ts";

/** An MC cluster's scheduled tasks: who listens, by machine, and what each was told. */
function setup() {
  const watchers: Array<{ machine: string | undefined; tell: (tasks: never) => void }> = [];
  let changes = 0;
  const titles = createAutomationTitles({
    client: {
      subscribeScheduledTasks: (tell, machine) => {
        const watcher = { machine, tell };
        watchers.push(watcher);
        return () => void watchers.splice(watchers.indexOf(watcher), 1);
      },
    },
    changed: () => {
      changes += 1;
    },
  });
  return {
    titles,
    watchers,
    changes: () => changes,
    tell: (named: Record<string, string>, to = watchers.at(-1)!) =>
      to.tell(Object.entries(named).map(([id, title]) => ({ id, title })) as never),
  };
}

/** A thread open on `machine`, of a cluster whose other machine is online or not. */
const open = (id: string, machine: string, online = true) =>
  ({
    detail: { id },
    shell: {
      machines: [{ id: "home" }, { id: "laptop", online }],
      projects: [{ id: `${machine}:p`, machineId: machine }],
      threads: [{ id, projectId: `${machine}:p` }],
    },
  }) as never;

it("asks for the list only while an automation wrote into the open thread", () => {
  const { titles, watchers, tell, changes } = setup();
  titles.follow(open("t1", "home"), false);
  expect(watchers).toHaveLength(0);
  titles.follow(open("t1", "home"), true);
  titles.follow(open("t1", "home"), true);
  expect(watchers.map(({ machine }) => machine)).toEqual([undefined]);
  // Not known until the list came; then a task it does not have was deleted.
  expect(titles.title("a")).toBeUndefined();
  tell({ a: "PR dispatcher" });
  expect([titles.title("a"), titles.title("b")]).toEqual(["PR dispatcher", null]);
  expect(changes()).toBe(1);
  // A run that changes no title redraws nothing; a rename does.
  tell({ a: "PR dispatcher" });
  expect(changes()).toBe(1);
  tell({ a: "Dispatcher" });
  expect(changes()).toBe(2);
  titles.follow(open("t2", "home"), false);
  expect(watchers).toHaveLength(0);
  titles.follow(open("t1", "home"), true);
  titles.dispose();
  expect(watchers).toHaveLength(0);
});

it("reads the titles of the machine the thread lives on", () => {
  const { titles, watchers, tell } = setup();
  titles.follow(open("t1", "home"), true);
  const home = watchers[0]!;
  tell({ a: "Home's" });
  titles.follow(open("t2", "laptop"), true);
  expect(watchers.map(({ machine }) => machine)).toEqual(["laptop"]);
  expect(titles.environmentId()).toBe("laptop");
  // The same id is another automation there, and a late word from home changes nothing.
  expect(titles.title("a")).toBeUndefined();
  tell({ a: "Home's again" }, home);
  expect(titles.title("a")).toBeUndefined();
  tell({ a: "The laptop's" });
  expect(titles.title("a")).toBe("The laptop's");
  // Offline it keeps the last ones known, and asks again when it is back.
  titles.follow(open("t2", "laptop", false), true);
  expect(watchers).toHaveLength(0);
  expect(titles.title("a")).toBe("The laptop's");
  titles.follow(open("t2", "laptop"), true);
  expect(watchers.map(({ machine }) => machine)).toEqual(["laptop"]);
});
