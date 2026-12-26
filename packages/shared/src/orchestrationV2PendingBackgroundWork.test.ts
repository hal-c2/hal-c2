import { describe, expect, it } from "bun:test";
import type { RunId } from "@hal-c2/contracts";
import {
  derivePendingBackgroundWork,
  holdingBackgroundWork,
} from "./orchestrationV2PendingBackgroundWork.ts";

type Input = Parameters<typeof derivePendingBackgroundWork>[0];
type Run = NonNullable<Input["latestRun"]>;
type Item = Input["turnItems"][number];
type Roster = NonNullable<Input["providerThreads"][number]["pendingBackgroundTasks"]>;

const run = (id: string, ordinal: number, status: Run["status"]): Run => ({
  id: id as RunId,
  ordinal,
  status,
});

const command = (
  id: string,
  status: Item["status"],
  title: string,
  extra: Partial<Item> = {},
): Item => ({ id, type: "command_execution", status, title, ...extra });

const native = (id: string) => ({ nativeItemRef: { nativeId: id } });

const roster = (id: string, pendingBackgroundTasks: Roster) => ({
  id: id as never,
  pendingBackgroundTasks,
});

const ids = (tasks: ReadonlyArray<{ readonly taskId: string }>) => tasks.map((task) => task.taskId);

// The cases of the MC's apps/server-ex/test/hal_c2/projection/background_work_test.exs, by the
// same names and in the same order: a case changed there changes here.
describe("as the MC's BackgroundWork", () => {
  it("nothing is pending while the latest run is not settled", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "running"),
        providerThreads: [roster("pt-1", [{ taskId: "bg-1" }])],
        turnItems: [command("item-1", "running", "npm test")],
      }),
    ).toEqual([]);
  });

  it("an idle subagent does not keep a settled parent waiting", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [],
        turnItems: [{ id: "idle-child", type: "subagent", status: "idle", title: "Review" }],
      }),
    ).toEqual([]);
  });

  it("a waiting run (succeeded, checkpoint pending) surfaces active items", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "waiting"),
        providerThreads: [{ id: "pt-1" as never }],
        turnItems: [command("item-1", "running", "npm test", native("cmd-1"))],
      }),
    ).toEqual([{ taskId: "cmd-1", description: "npm test", taskType: "command_execution" }]);
  });

  it("the provider thread roster counts once the run settles", () => {
    const task = { taskId: "bg-1", description: "Run Codex review", taskType: "local_bash" };
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [roster("pt-1", [task]), roster("pt-2", [{ taskId: "other" }])],
        turnItems: [],
        activeProviderThreadId: "pt-1",
      }),
    ).toEqual([task]);
  });

  it("completed items are not pending", () => {
    expect(
      ids(
        derivePendingBackgroundWork({
          latestRun: run("run-1", 1, "completed"),
          providerThreads: [],
          turnItems: [
            command("item-1", "running", "npm test", native("cmd-1")),
            command("item-2", "completed", "done", native("cmd-2")),
          ],
        }),
      ),
    ).toEqual(["cmd-1"]);
  });

  it("descriptions are trimmed and fall back to the tool name", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [
          roster("pt-1", [{ taskId: "native-task", description: "  native work  " }]),
        ],
        turnItems: [
          command("item-command", "running", "  npm test  "),
          {
            id: "item-tool",
            type: "dynamic_tool",
            status: "running",
            title: null,
            toolName: "  browser.search  ",
          },
        ],
      }),
    ).toEqual([
      { taskId: "native-task", description: "native work" },
      { taskId: "item-command", description: "npm test", taskType: "command_execution" },
      { taskId: "item-tool", description: "browser.search", taskType: "dynamic_tool" },
    ]);
  });

  it("a many-line prompt or description is its first line that says anything", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [
          roster("pt-1", [{ taskId: "native-task", description: "  \r\nwatch CI\r\nthen merge" }]),
        ],
        turnItems: [
          {
            id: "item-subagent",
            type: "subagent",
            status: "running",
            title: null,
            prompt: "\n  Read the issue first.\n\nWhat to build:\n- the style\n",
          },
        ],
      }),
    ).toEqual([
      { taskId: "native-task", description: "watch CI" },
      { taskId: "item-subagent", description: "Read the issue first.", taskType: "subagent" },
    ]);
  });

  it("roster entries and turn items with the same native id are one task, roster first", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [roster("pt-1", [{ taskId: "task-9", description: "Agent review" }])],
        turnItems: [
          {
            id: "item-sub",
            type: "subagent",
            status: "running",
            title: "Agent review",
            ...native("task-9"),
          },
        ],
      }),
    ).toEqual([{ taskId: "task-9", description: "Agent review" }]);
  });

  it("a monitor is listed as one, however long it runs, and holds nothing", () => {
    const monitor = (id: string, input: unknown, toolName = "Monitor"): Item => ({
      id,
      type: "dynamic_tool",
      toolName,
      status: "running",
      title: null,
      input,
    });
    const tasks = derivePendingBackgroundWork({
      latestRun: run("run-1", 1, "completed"),
      providerThreads: [],
      turnItems: [
        monitor("tail", { persistent: true, description: "Watch the log" }),
        monitor("finite", { command: "make" }),
        // Grok's keep what they watch in their name.
        monitor("named", { description: "watch the build" }, "Monitor: watch the build"),
      ],
    });
    expect(tasks).toEqual([
      { taskId: "tail", taskType: "monitor", description: "Watch the log" },
      { taskId: "finite", taskType: "monitor", description: "Monitor" },
      { taskId: "named", taskType: "monitor", description: "watch the build" },
    ]);
    expect(holdingBackgroundWork(tasks)).toEqual([]);
  });

  it("a long description is cut at 200 characters of its first line", () => {
    // Characters as they are read, as Elixir's String.slice counts them, not code units.
    for (const character of ["é", "🦊", "e\u0301"]) {
      const [task] = derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [],
        turnItems: [command("c", "running", `\n  ${character.repeat(300)}\nmore`)],
      });
      expect(task?.description).toBe(character.repeat(200));
    }
  });

  it("items of rolled-back runs are abandoned; items without a run stay", () => {
    expect(
      ids(
        derivePendingBackgroundWork({
          latestRun: run("run-2", 2, "completed"),
          providerThreads: [],
          runs: [run("run-1", 1, "rolled_back"), run("run-2", 2, "completed")],
          turnItems: [
            command("old", "running", "old", { runId: "run-1" }),
            command("new", "running", "new", { runId: "run-2" }),
            command("orphan", "running", "orphan", { runId: null }),
          ],
        }),
      ),
    ).toEqual(["new", "orphan"]);
  });

  it("a rolled-back latest run hides even the roster", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "rolled_back"),
        providerThreads: [roster("pt-1", [{ taskId: "bg-1" }])],
        turnItems: [],
      }),
    ).toEqual([]);
  });

  it("an older run still active is foreground work, not background", () => {
    expect(
      derivePendingBackgroundWork({
        latestRun: run("run-2", 2, "cancelled"),
        providerThreads: [roster("pt-1", [{ taskId: "provider-task" }])],
        runs: [run("run-1", 1, "running"), run("run-2", 2, "cancelled")],
        turnItems: [command("item-active", "running", "vp check", { runId: "run-1" })],
      }),
    ).toEqual([]);
  });

  describe("holding/1", () => {
    const settled = (turnItems: ReadonlyArray<Item>, tasks: Roster = []) =>
      derivePendingBackgroundWork({
        latestRun: run("run-1", 1, "completed"),
        providerThreads: [roster("pt-1", tasks)],
        turnItems,
      });

    it("commands and monitors hold only when the agent waits on them", () => {
      const monitor = {
        type: "dynamic_tool",
        toolName: "Monitor",
        status: "running",
        title: null,
      } as const;
      const tasks = settled([
        command("dev", "running", "npm run dev"),
        command("tests", "running", "mix test", { awaited: true }),
        { ...monitor, id: "watch" },
        { ...monitor, id: "deploy", awaited: true },
        command("cleared", "running", "make", { awaited: false }),
      ]);
      expect(ids(tasks)).toEqual(["dev", "tests", "watch", "deploy", "cleared"]);
      expect(holdingBackgroundWork(tasks)).toMatchObject([
        { taskId: "tests", awaited: true },
        { taskId: "deploy" },
      ]);
    });

    it("subagents and other roster tasks always hold", () => {
      const tasks = settled(
        [{ id: "child", type: "subagent", status: "running", title: null, prompt: "Review" }],
        [
          { taskId: "agent", taskType: "local_agent" },
          { taskId: "shell", taskType: "local_bash" },
          { taskId: "build", taskType: "local_bash", awaited: true },
        ],
      );
      expect(ids(holdingBackgroundWork(tasks))).toEqual(["agent", "build", "child"]);
    });

    it("the mark is carried only when set", () => {
      const [task] = settled([command("dev", "running", "npm run dev", { awaited: false })]);
      expect(task).toBeDefined();
      expect(task).not.toHaveProperty("awaited");
    });
  });
});

// `thread_waits/2` and `check_waits/3` are the MC's alone, for its thread list rows; listing
// work beside a running turn is the client's alone, for the open thread.
describe("listing during an active run", () => {
  it("lists a settled run's work while the next run runs", () => {
    const tasks = derivePendingBackgroundWork({
      latestRun: run("run-2", 2, "running"),
      providerThreads: [roster("pt-1", [{ taskId: "bg-1", description: "sleep 20" }])],
      runs: [run("run-1", 1, "completed"), run("run-2", 2, "running")],
      turnItems: [
        {
          id: "item-old",
          type: "dynamic_tool",
          status: "running",
          title: null,
          runId: "run-1",
          toolName: "Monitor",
          ...native("mon-1"),
        },
        command("item-new", "running", "npm test", { runId: "run-2", ...native("cmd-1") }),
      ],
      listDuringActiveRun: true,
    });
    // The roster and the settled run's monitor stay; the running run's own
    // command is foreground work, not background.
    expect(tasks).toEqual([
      { taskId: "bg-1", description: "sleep 20" },
      { taskId: "mon-1", description: "Monitor", taskType: "monitor" },
    ]);
  });
});
