import {
  type ProjectMutation,
  OrchestrationV2AppThread,
  ORCHESTRATION_V2_WS_METHODS,
  type OrchestrationV2ThreadStreamItem,
  type OrchestrationV2ShellStreamItem,
  OrchestrationV2ThreadShell,
  OrchestrationV2TurnItem,
  WS_METHODS,
} from "@hal-c2/contracts";
import { describe, expect, it } from "@hal-c2/shared/testing";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as Schema from "effect/Schema";
import * as Stream from "effect/Stream";

import { refusedFolderOwner } from "../operations/projects.ts";
import { refusalExplanation } from "../operations/refusalExplanation.ts";
import { v2Projection, v2ThreadId, v2ThreadShell } from "../state/orchestrationV2TestFixtures.ts";
import {
  ClusterDisconnectedError,
  ClusterRpcError,
  type ClusterSocket,
  type ShapeFrame,
  type StreamResumePoint,
  type WindowCut,
} from "./clusterSocket.ts";
import { makeV3Session, ThreadResumes } from "./session.ts";

const ENVIRONMENT = "environment-here";

/** The smallest config a protocol-3 client decodes (as the TUI's fake MC sends it). */
const CONFIG = {
  auth: {
    policy: "loopback-browser",
    bootstrapMethods: ["one-time-token"],
    sessionMethods: ["bearer-access-token"],
    sessionCookieName: "hal_c2_session",
  },
  availableEditors: [],
  cwd: "/srv/mc",
  environment: {
    environmentId: ENVIRONMENT,
    label: "Here",
    platform: { os: "linux", arch: "x64" },
    serverVersion: "0.0.0",
    orchestrationProtocolVersion: 3,
    capabilities: {},
  },
  issues: [],
  keybindingRules: [],
  keybindings: [],
  keybindingsConfigPath: "/srv/mc/keybindings.json",
  observability: {
    localTracingEnabled: false,
    logsDirectoryPath: "/srv/mc/logs",
    otlpLogsEnabled: false,
    otlpMetricsEnabled: false,
    otlpTracesEnabled: false,
  },
  providers: [],
  settings: {},
};

/**
 * A socket whose MC answers the config shape, with the `capabilities` it has when asked, and
 * each RPC with `answer`.
 */
function socketAnswering(
  answer: (method: string, payload: unknown) => Promise<unknown>,
  capabilities: () => Record<string, boolean> = () => ({}),
) {
  const calls: Array<{ environment: string; method: string; payload: unknown }> = [];
  const socket = {
    subscribe: (_shape: unknown, listener: (frame: ShapeFrame) => void) => {
      const environment = { ...CONFIG.environment, capabilities: capabilities() };
      const config = { ...CONFIG, environment };
      queueMicrotask(() => listener({ t: "config", mc: "hal_c2@here", config }));
      return () => {};
    },
    call: (environment: string, method: string, payload: unknown) => {
      calls.push({ environment, method, payload });
      return answer(method, payload);
    },
  } as unknown as ClusterSocket;
  return { socket, calls };
}

/** A thread and one of its items, as `hal-c2.threadRows` sends them. */
const pagedThread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2AppThread))(
  v2Projection.thread,
);
const pagedItem = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2TurnItem))({
  id: "item-1",
  threadId: v2ThreadId,
  runId: null,
  nodeId: null,
  providerThreadId: null,
  providerTurnId: null,
  nativeItemRef: null,
  parentItemId: null,
  ordinal: 1,
  status: "completed",
  title: null,
  startedAt: v2Projection.updatedAt,
  completedAt: v2Projection.updatedAt,
  updatedAt: v2Projection.updatedAt,
  type: "assistant_message",
  messageId: "message-1",
  text: "Hello",
  streaming: false,
} as unknown as OrchestrationV2TurnItem);

describe("makeV3Session", () => {
  it.effect("keeps why the MC refused a project", () =>
    Effect.gen(function* () {
      const detail = { _tag: "WorkspaceInUse", projectId: "p1" };
      const { socket } = socketAnswering(() =>
        Promise.reject(new ClusterRpcError("already a project's folder", detail)),
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const create = { type: "project.create", commandId: "c1", workspaceRoot: "/work/notes " };

      const error = yield* Effect.flip(
        session.client[WS_METHODS.projectsMutate](create as unknown as ProjectMutation),
      );

      expect(error.message).toBe("already a project's folder");
      expect(refusedFolderOwner(error)).toBe("p1");
    }),
  );

  it.effect("keeps the MC's full explanation of a command or launch it refused", () =>
    Effect.gen(function* () {
      const told = {
        message: "The disk is full.",
        explanation: "The disk is full. SQLite said so.",
      };
      const { socket } = socketAnswering(() =>
        Promise.reject(new ClusterRpcError(told.message, told)),
      );
      const { client } = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const input = { commandId: "c1", type: "thread.settle", projectId: "p1" } as never;
      const command = yield* Effect.flip(
        client[ORCHESTRATION_V2_WS_METHODS.dispatchCommand](input),
      );
      const launch = yield* Effect.flip(client[ORCHESTRATION_V2_WS_METHODS.launchThread](input));

      expect(refusalExplanation(command)).toEqual(told);
      expect(refusalExplanation(launch)).toEqual(told);
    }),
  );

  it.effect("asks the MC for a method it has nothing of its own to do for", () =>
    Effect.gen(function* () {
      const commit = {
        sha: "a1b2c3d",
        subject: "Round the tax",
        authorName: "Sam",
        committedAt: "2026-01-02T03:04:05+00:00",
      };
      const listed = { commits: [commit], truncated: false, baseRef: "main" };
      const { socket, calls } = socketAnswering(() => Promise.resolve(listed));
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const input = { cwd: "/work/shop" };

      const commits = yield* session.client[WS_METHODS.reviewGetBranchCommits](input as never);

      expect(commits).toEqual(listed);
      const [method, payload] = [WS_METHODS.reviewGetBranchCommits, input];
      expect(calls).toEqual([{ environment: ENVIRONMENT, method, payload }]);
    }),
  );

  it.effect("sends the MC what the terminal asks of a call, a project and a setup", () =>
    Effect.gen(function* () {
      const { socket, calls } = socketAnswering(() => Promise.resolve(null));
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const methods = [
        ORCHESTRATION_V2_WS_METHODS.getCommandOutput,
        ORCHESTRATION_V2_WS_METHODS.getFileChangeDiff,
        WS_METHODS.projectsCreateNew,
        WS_METHODS.worktreeSetupRetry,
      ] as const;

      for (const method of methods)
        yield* Effect.exit(session.client[method]({} as never) as Effect.Effect<unknown, Error>);

      expect(calls.map(({ method }) => method)).toEqual([...methods]);
    }),
  );

  it.effect("keeps the contract's own error of such a method, else the MC's words", () =>
    Effect.gen(function* () {
      const detail = {
        _tag: "ReviewCommitUnavailableError",
        operation: "review.getCommitDiff",
        cwd: "/work/shop",
        reason: "parent-missing",
        detail: "The clone ends at a1b2c3d.",
      };
      let failure: Error = new ClusterRpcError("refused", detail);
      const { socket } = socketAnswering(() => Promise.reject(failure));
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const ask = session.client[WS_METHODS.reviewGetCommitDiff]({} as never);

      expect(yield* Effect.flip(ask)).toMatchObject({
        _tag: "ReviewCommitUnavailableError",
        reason: "parent-missing",
        message: "The clone ends at a1b2c3d.",
      });
      for (failure of [
        new ClusterRpcError("the MC's words", undefined),
        new ClusterDisconnectedError("disconnected", true),
      ])
        expect(yield* Effect.flip(ask)).toBe(failure as never);
    }),
  );

  it.effect("tells a call the connection was lost under from one the MC refused", () =>
    Effect.gen(function* () {
      const lost = new ClusterDisconnectedError("disconnected");
      const refused = new ClusterRpcError("no such project", { code: "not_found" });
      const { socket } = socketAnswering((method) =>
        Promise.reject(method === "lost" ? lost : refused),
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const call = (method: string) =>
        Effect.flip(Effect.asVoid(session.callEnvironment!("other", method, {})));

      expect((yield* call("lost")).cause).toBe(lost);
      expect(yield* call("refused")).toBe(refused);
    }),
  );

  for (const [what, frame, message] of [
    [
      "the MC ends it",
      { t: "error", reason: "MC unavailable: nodedown" },
      "MC unavailable: nodedown",
    ],
    [
      "it sends what the client cannot read",
      {
        t: "snapshot",
        rows: [["thread", v2ThreadId, { id: 7 }]],
        part: 0,
        done: true,
        offset: 1,
        floor: null,
      },
      "The MC sent something this client cannot read.",
    ],
  ] as const) {
    it.effect(`fails a thread's stream when ${what}`, () =>
      Effect.gen(function* () {
        const { socket } = socketAnswering(async () => null);
        const session = yield* makeV3Session({
          environmentId: ENVIRONMENT,
          socket: {
            ...socket,
            subscribeWindow: (
              _shape: unknown,
              _items: number,
              listener: (frame: ShapeFrame) => void,
            ) => {
              queueMicrotask(() => listener(frame as unknown as ShapeFrame));
              return { more: () => false, resumePoint: () => null, unsubscribe: () => {} };
            },
          } as unknown as ClusterSocket,
        });

        const error = yield* Effect.flip(
          session.client[ORCHESTRATION_V2_WS_METHODS.subscribeThread]({
            threadId: v2ThreadId,
          } as never).pipe(Stream.runDrain),
        );

        expect((error as Error).message).toBe(message);
      }),
    );
  }

  it.effect("follows the installation of an instance's runtime on its own MC", () =>
    Effect.gen(function* () {
      const state = {
        driver: "antigravity",
        operationId: "op-1",
        phase: "downloading",
        downloadedBytes: 5,
        totalBytes: 10,
        version: "1.2.0",
        installedVersion: null,
        canRemove: false,
        message: null,
      };
      const { socket } = socketAnswering(async () => null);
      const shapes: unknown[] = [];
      const session = yield* makeV3Session({
        environmentId: ENVIRONMENT,
        socket: {
          ...socket,
          subscribe: (shape: { type: string }, listener: (frame: ShapeFrame) => void) => {
            if (shape.type !== "providerInstall") return socket.subscribe(shape as never, listener);
            shapes.push(shape);
            queueMicrotask(() =>
              listener({ t: "providerInstall", state } as unknown as ShapeFrame),
            );
            return () => {};
          },
        } as unknown as ClusterSocket,
      });

      const told = yield* session.client[WS_METHODS.providerInstallSubscribe]({
        instanceId: "work",
      } as never).pipe(Stream.take(1), Stream.runCollect);

      expect([...told]).toEqual([state]);
      expect(shapes).toEqual([{ type: "providerInstall", mc: "hal_c2@here", instanceId: "work" }]);
    }),
  );

  it.effect("asks its own MC where another machine's file is here", () =>
    Effect.gen(function* () {
      const { socket, calls } = socketAnswering(async () => ({
        path: "/home/user/.local/state/hal-c2/elixir/machines/laptop/src/app.ts",
      }));
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const payload = { environmentId: "environment-laptop", path: "/home/me/src/app.ts" };

      const answer = yield* session.client[WS_METHODS.filesLocalPath](payload as never);

      expect(answer).toEqual({
        path: "/home/user/.local/state/hal-c2/elixir/machines/laptop/src/app.ts",
      });
      expect(calls).toEqual([
        { environment: ENVIRONMENT, method: WS_METHODS.filesLocalPath, payload },
      ]);
    }),
  );

  describe("settings with source control hosts", () => {
    const saved = { provider: "github", token: { valueRedacted: true } };
    const change = {
      "ghe.example.com": { provider: "github", token: { value: "ghp_new" } },
    } as const;

    /** The settings an MC with `capabilities` was sent for `patch`, and how that went. */
    const update = (patch: object, capabilities: () => Record<string, boolean>) =>
      Effect.gen(function* () {
        const { socket, calls } = socketAnswering(
          async (method) =>
            method === "hal-c2.readSettings"
              ? { settings: { sourceControlHosts: { "github.com": saved } }, version: 4 }
              : { version: 5 },
          capabilities,
        );
        const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
        const result = yield* Effect.result(
          session.client[WS_METHODS.serverUpdateSettings]({ patch } as never),
        );
        const written = calls
          .filter((call) => call.method === "hal-c2.writeSettings")
          .map((call) => (call.payload as { settings: Record<string, unknown> }).settings);
        return { result, written };
      });

    it.effect("names the hosts only when it changes them", () =>
      Effect.gen(function* () {
        const other = yield* update({ threadTitleInstructions: "Short" }, () => ({}));
        expect(other.written).toHaveLength(1);
        expect(other.written[0]).not.toHaveProperty("sourceControlHosts");
        // Nor does it save the defaults of what nobody changed.
        expect(other.written).toEqual([{ threadTitleInstructions: "Short" }]);

        const hosts = yield* update({ sourceControlHosts: change }, () => ({
          sourceControlHostTokens: true,
        }));
        expect(hosts.written.map((settings) => settings.sourceControlHosts)).toEqual([change]);
      }),
    );

    it.effect("sends no token to an MC that would keep it in the open", () =>
      Effect.gen(function* () {
        // The second was newer when the session began.
        let asked = 0;
        for (const capabilities of [
          () => ({}),
          () => ({ sourceControlHostTokens: asked++ === 0 }),
        ]) {
          const { result, written } = yield* update({ sourceControlHosts: change }, capabilities);
          expect(written).toEqual([]);
          expect(result._tag).toBe("Failure");
          const message = result._tag === "Failure" ? String(result.failure) : "";
          expect(message).toContain("Update HAL-C2 on that machine");
          expect(message).not.toContain("ghp_new");
        }
      }),
    );
  });

  describe("a terminal attached with acks", () => {
    const attach = { threadId: "thread-1", terminalId: "term-1" };

    /** A socket whose MC answers an attach with one frame, recording what was asked. */
    function terminalSocket() {
      const { socket, calls: _calls } = socketAnswering(async () => null);
      const acks: number[] = [];
      const shapes: Array<{ readonly acknowledged: boolean; readonly shape: unknown }> = [];
      const answer = (shape: { readonly type: string }, listener: (frame: ShapeFrame) => void) =>
        queueMicrotask(() =>
          listener(
            shape.type === "terminal"
              ? { t: "terminal", event: { type: "output", data: "x", sequence: 1 } }
              : { t: "config", mc: "hal_c2@here", config: CONFIG },
          ),
        );
      socket.subscribe = ((shape: { readonly type: string }, listener: never) => {
        if (shape.type === "terminal") shapes.push({ acknowledged: false, shape });
        answer(shape, listener);
        return () => {};
      }) as never;
      socket.subscribeAcknowledged = ((shape: never, listener: never) => {
        shapes.push({ acknowledged: true, shape });
        answer(shape, listener);
        return { unsubscribe: () => {}, ack: (sequence: number) => acks.push(sequence) };
      }) as never;
      return { socket, acks, shapes };
    }

    const inputOf = (shape: unknown) => (shape as { readonly input: object }).input;

    it.effect("acknowledges on the attach while it lasts, and asks the MC for no acks field", () =>
      Effect.gen(function* () {
        const { socket, acks, shapes } = terminalSocket();
        const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
        const stream = session.client[WS_METHODS.terminalAttach]({
          ...attach,
          acks: true,
        } as never) as unknown as Stream.Stream<unknown>;

        yield* stream.pipe(
          Stream.take(1),
          Stream.runForEach(() =>
            Effect.sync(() => session.ackTerminal?.(attach.threadId, attach.terminalId, 1)),
          ),
        );
        expect(acks).toEqual([1]);
        expect(shapes).toHaveLength(1);
        expect(shapes[0]!.acknowledged).toBe(true);
        expect(inputOf(shapes[0]!.shape)).toEqual(attach);

        // The attach has ended, and an ack still on its way goes nowhere.
        session.ackTerminal?.(attach.threadId, attach.terminalId, 2);
        expect(acks).toEqual([1]);
      }),
    );

    it.effect("leaves an attach without acks to be sent everything", () =>
      Effect.gen(function* () {
        const { socket, acks, shapes } = terminalSocket();
        const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
        const stream = session.client[WS_METHODS.terminalAttach](
          attach as never,
        ) as unknown as Stream.Stream<unknown>;

        yield* stream.pipe(
          Stream.take(1),
          Stream.runForEach(() =>
            Effect.sync(() => session.ackTerminal?.(attach.threadId, attach.terminalId, 1)),
          ),
        );
        expect(shapes.map((shape) => shape.acknowledged)).toEqual([false]);
        expect(acks).toEqual([]);
      }),
    );
  });

  it.effect("welcomes once per connection though the MC sends its config again", () =>
    Effect.gen(function* () {
      const socket = {
        subscribe: (_shape: unknown, listener: (frame: ShapeFrame) => void) => {
          queueMicrotask(() => {
            listener({ t: "config", mc: "hal_c2@here", config: CONFIG });
            // Re-sent once the host's editors or SSH names are found.
            listener({ t: "config", mc: "hal_c2@here", config: CONFIG });
            listener({ t: "config.ready", environment: CONFIG.environment });
          });
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const events = yield* session.client[WS_METHODS.subscribeServerLifecycle]({} as never).pipe(
        Stream.take(3),
        Stream.runCollect,
      );

      expect(Array.from(events, (event) => [event.type, event.sequence])).toEqual([
        ["welcome", 0],
        ["ready", 1],
        ["ready", 2],
      ]);
    }),
  );

  it.effect("tells the user's own keybinding rules apart from the defaults", () =>
    Effect.gen(function* () {
      const rule = { key: "ctrl+shift+n", command: "chat.new" };
      // The MC keeps any command it is given; one of a later release is still the user's.
      const later = { key: "ctrl+shift+y", command: "chat.fromTheFuture", when: "!terminalFocus" };
      const socket = {
        subscribe: (_shape: unknown, listener: (frame: ShapeFrame) => void) => {
          queueMicrotask(() => {
            const config = { ...CONFIG, keybindingRules: [rule] };
            listener({ t: "config", mc: "hal_c2@here", config });
            listener({ t: "config.keybindings", rules: [rule, { key: 1 }, later] });
            listener({ t: "config.keybindings", rules: [] });
          });
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const events = yield* session.client[WS_METHODS.subscribeServerConfig]({} as never).pipe(
        Stream.take(3),
        Stream.runCollect,
      );

      const told = Array.from(events, (event) =>
        event.type === "snapshot"
          ? event.config
          : event.type === "keybindingsUpdated"
            ? event.payload
            : null,
      );
      expect(told.map((config) => config?.keybindingRules as unknown)).toEqual([
        [rule],
        [rule, later],
        [],
      ]);
      for (const config of told) expect(config!.keybindings.length).toBeGreaterThan(1);
    }),
  );

  it.effect("follows who else is on a page, by the page's own shape", () =>
    Effect.gen(function* () {
      const shapes: Array<{ readonly type: string }> = [];
      const socket = {
        subscribe: (shape: { readonly type: string }, listener: (frame: ShapeFrame) => void) => {
          shapes.push(shape);
          queueMicrotask(() =>
            listener(
              shape.type === "spacePresence"
                ? {
                    t: "spacePresence",
                    viewers: [{ type: "agent", threadId: "t1", title: "Plans" }],
                  }
                : { t: "config", mc: "hal_c2@here", config: CONFIG },
            ),
          );
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const first = yield* session.client[WS_METHODS.subscribeSpacePresence]({
        spaceId: "s1",
        pageId: "p1",
      } as never).pipe(Stream.runHead);

      expect(Option.getOrThrow(first)).toEqual({
        viewers: [{ type: "agent", threadId: "t1", title: "Plans" }],
      });
      expect(shapes.at(-1)).toEqual({
        type: "spacePresence",
        mc: "hal_c2@here",
        spaceId: "s1",
        pageId: "p1",
      });
    }),
  );

  it.effect("fails who else is on a page when the MC cannot say", () =>
    Effect.gen(function* () {
      const socket = {
        subscribe: (shape: { readonly type: string }, listener: (frame: ShapeFrame) => void) => {
          queueMicrotask(() =>
            listener(
              shape.type === "spacePresence"
                ? { t: "error", reason: "MC unavailable: noconnection" }
                : { t: "config", mc: "hal_c2@here", config: CONFIG },
            ),
          );
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const error = yield* Effect.flip(
        session.client[WS_METHODS.subscribeSpacePresence]({
          spaceId: "s1",
          pageId: "p1",
        } as never).pipe(Stream.runDrain),
      );

      expect(error).toBeInstanceOf(ClusterRpcError);
      expect((error as unknown as ClusterRpcError).message).toBe("MC unavailable: noconnection");
    }),
  );

  it.effect("fails the OpenShell operation's stream when the MC refuses it", () =>
    Effect.gen(function* () {
      const socket = {
        subscribe: (shape: { readonly type: string }, listener: (frame: ShapeFrame) => void) => {
          queueMicrotask(() =>
            listener(
              shape.type === "openShell"
                ? { t: "error", reason: "MC unavailable: noconnection" }
                : { t: "config", mc: "hal_c2@here", config: CONFIG },
            ),
          );
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const error = yield* Effect.flip(
        session.client[WS_METHODS.serverSubscribeOpenShellOperation]({} as never).pipe(
          Stream.runDrain,
        ),
      );

      expect(error).toBeInstanceOf(ClusterRpcError);
      expect((error as unknown as ClusterRpcError).message).toBe("MC unavailable: noconnection");
    }),
  );

  it.effect("asks the MC for a webhook task's URL, deliveries and a new token", () =>
    Effect.gen(function* () {
      const { socket, calls } = socketAnswering(async (method) =>
        method === WS_METHODS.scheduledTasksListWebhookDeliveries
          ? { deliveries: [] }
          : { path: "/hooks/scheduled-tasks/task-1/token" },
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const payload = { id: "task-1" };

      const url = yield* session.client[WS_METHODS.scheduledTasksWebhookUrl](payload as never);
      const rotated = yield* session.client[WS_METHODS.scheduledTasksRotateWebhookToken](
        payload as never,
      );
      const log = yield* session.client[WS_METHODS.scheduledTasksListWebhookDeliveries](
        payload as never,
      );

      expect(url).toEqual({ path: "/hooks/scheduled-tasks/task-1/token" });
      expect(rotated).toEqual({ path: "/hooks/scheduled-tasks/task-1/token" });
      expect(log).toEqual({ deliveries: [] });
      expect(calls.map((call) => call.method)).toEqual([
        WS_METHODS.scheduledTasksWebhookUrl,
        WS_METHODS.scheduledTasksRotateWebhookToken,
        WS_METHODS.scheduledTasksListWebhookDeliveries,
      ]);
    }),
  );

  it.effect("fails as the contract's error when the MC refuses", () =>
    Effect.gen(function* () {
      const { socket } = socketAnswering(() =>
        Promise.reject(new ClusterRpcError("path must be absolute", undefined)),
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const error = yield* Effect.flip(
        session.client[WS_METHODS.filesLocalPath]({
          environmentId: "environment-laptop",
          path: "src/app.ts",
        } as never),
      );

      expect(error).toMatchObject({
        _tag: "FilesLocalPathError",
        path: "src/app.ts",
        message: "path must be absolute",
      });
    }),
  );

  it.effect("reads a thread's projection a page at a time", () =>
    Effect.gen(function* () {
      const next = [3, "thread", v2ThreadId];
      const { socket, calls } = socketAnswering(async (_method, payload) =>
        (payload as { readonly after: unknown }).after == null
          ? { rows: [["thread", v2ThreadId, pagedThread]], next, offset: 7, at: 1 }
          : { rows: [["turn-item", "item-1", pagedItem]], next: null, offset: 8, at: 2 },
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const projection = yield* session.client[ORCHESTRATION_V2_WS_METHODS.getThreadProjection]({
        threadId: v2ThreadId,
      } as never);

      expect(calls.map((call) => call.payload)).toEqual([
        { threadId: v2ThreadId, after: null },
        { threadId: v2ThreadId, after: next },
      ]);
      expect(projection.thread.title).toBe(v2Projection.thread.title);
      expect(projection.turnItems.map((i) => i.id)).toEqual(["item-1"]);
    }),
  );

  it.effect("tells why the MC refused a terminal", () =>
    Effect.gen(function* () {
      const { socket } = socketAnswering(() =>
        Promise.reject(
          new ClusterRpcError("refused", {
            _tag: "TerminalProviderEnvironmentError",
            providerInstanceId: "codex",
            cause: "settings.json cannot be read",
            reason: "settings.json cannot be read",
          }),
        ),
      );
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });

      const error = yield* Effect.flip(
        session.client[WS_METHODS.terminalOpen]({
          threadId: "thread-1",
          terminalId: "term-1",
          cwd: "/work/app",
          providerInstanceId: "codex",
        } as never),
      );

      expect(error.message).toContain("settings.json cannot be read");
    }),
  );
});

describe("makeV3Session thread resumes", () => {
  const thread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2AppThread))(
    v2Projection.thread,
  ) as Record<string, unknown>;

  /** A socket whose thread stream sends a snapshot at offset 9 and an event at 12. */
  function socketStreaming(window: { readonly floor: number | null; readonly cut?: WindowCut }) {
    const resumes: Array<StreamResumePoint | undefined> = [];
    const socket = {
      subscribe: (_shape: unknown, listener: (frame: ShapeFrame) => void) => {
        queueMicrotask(() => listener({ t: "config", mc: "hal_c2@here", config: CONFIG }));
        return () => {};
      },
      subscribeWindow: (
        _shape: unknown,
        _items: number,
        listener: (frame: ShapeFrame) => void,
        _floor: unknown,
        resume?: StreamResumePoint,
      ) => {
        resumes.push(resume);
        queueMicrotask(() => {
          listener({
            t: "snapshot",
            rows: [["thread", v2ThreadId, pagedThread]],
            part: 0,
            done: true,
            offset: 9,
            ...window,
          });
          listener({ t: "events", offset: 12, events: [[12, "thread", v2ThreadId, {}, 12]] });
        });
        return {
          unsubscribe: () => {},
          more: () => true,
          resumePoint: () => ({ offset: 12, ...window, handle: "log-1" }),
        };
      },
    } as unknown as ClusterSocket;
    return { socket, resumes };
  }

  const subscribe = (
    socket: ClusterSocket,
    store: ThreadResumes,
    request: Record<string, unknown>,
  ) =>
    Effect.gen(function* () {
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT, resumes: store });
      const thread = session.client[ORCHESTRATION_V2_WS_METHODS.subscribeThread] as unknown as (
        request: unknown,
      ) => Stream.Stream<OrchestrationV2ThreadStreamItem>;
      return yield* Stream.runCollect(
        thread({ threadId: v2ThreadId, ...request }).pipe(Stream.take(2)),
      );
    });

  it.effect("carries a replaced session's stream on when the thread state holds all of it", () =>
    Effect.gen(function* () {
      const { socket, resumes } = socketStreaming({ floor: null });
      const store = new ThreadResumes();
      yield* subscribe(socket, store, {});
      yield* subscribe(socket, store, { afterSequence: 12 });
      expect(resumes).toEqual([undefined, { offset: 12, floor: null, handle: "log-1" }]);
    }),
  );

  it.effect("loads the thread again when the thread state is behind the stream", () =>
    Effect.gen(function* () {
      const { socket, resumes } = socketStreaming({ floor: null });
      const store = new ThreadResumes();
      yield* subscribe(socket, store, {});
      yield* subscribe(socket, store, { afterSequence: 9 });
      expect(resumes).toEqual([undefined, undefined]);
    }),
  );

  it.effect("carries on a stream that starts inside a run from where it starts", () =>
    Effect.gen(function* () {
      const cut = { run: "run-2", from: 40, keep: ["message-1"], items: 450 };
      const { socket, resumes } = socketStreaming({ floor: 7, cut });
      const store = new ThreadResumes();
      const [first] = yield* subscribe(socket, store, {});
      expect(first).toMatchObject({
        kind: "snapshot",
        historyCursor: "7",
        partialRun: { runId: "run-2", missingItems: 450 },
      });
      yield* subscribe(socket, store, { afterSequence: 12 });
      expect(resumes).toEqual([undefined, { offset: 12, floor: 7, cut, handle: "log-1" }]);
    }),
  );
});

const encodedShell = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2ThreadShell))(
  v2ThreadShell,
) as Record<string, unknown>;

describe("the settled threads a shell leaves out", () => {
  const MC = "hal_c2@here";
  const shellRow = (id: string) => {
    const at = `2026-01-0${id === "newest" ? 2 : 1}T00:00:00.000Z`;
    return [MC, id, "thread", { ...encodedShell, id, settledOverride: "settled", settledAt: at }];
  };
  const projectId = v2ThreadShell.projectId;
  const NONE = { settledLeftOut: {}, settledPluginLeftOut: {} };

  /** An MC whose shell leaves three settled threads out; `whole` sends its rows again. */
  const leavingOut = (
    settledThreads: boolean,
    answer: (payload: Record<string, unknown>, call: number) => unknown,
  ) => {
    let calls = 0;
    const { socket, calls: asked } = socketAnswering(
      async (_method, payload) => answer(payload as Record<string, unknown>, ++calls),
      () => ({ settledThreads }),
    );
    const limits: Array<number | undefined> = [];
    let listener: (frame: ShapeFrame) => void = () => {};
    const whole = () =>
      listener({
        t: "shell",
        mcs: [
          {
            mc: MC,
            epoch: "e1",
            rev: 1,
            ...(settledThreads ? { ...NONE, settledLeftOut: { [projectId]: 3 } } : {}),
          },
        ],
        rows: [shellRow("newest")],
      } as unknown as ShapeFrame);
    const shellSocket = {
      ...socket,
      subscribeShell: (onFrame: typeof listener, _have: unknown, limit?: number) => {
        limits.push(limit);
        listener = onFrame;
        queueMicrotask(whole);
        return () => {};
      },
    } as unknown as ClusterSocket;
    return { socket: shellSocket, asked, limits, whole };
  };
  const shellOf = (session: Effect.Success<ReturnType<typeof makeV3Session>>) =>
    (
      session.client[ORCHESTRATION_V2_WS_METHODS.subscribeShell] as unknown as (
        request: unknown,
      ) => Stream.Stream<OrchestrationV2ShellStreamItem>
    )({});
  const said = (item: OrchestrationV2ShellStreamItem) =>
    item.kind === "settled.leftOut"
      ? item.leftOut.map(({ count }) => count)
      : item.kind === "thread.updated"
        ? item.thread.id
        : item.kind;

  it.effect("reach the open shell once read, with what is still left out", () =>
    Effect.gen(function* () {
      const { socket, asked, limits } = leavingOut(true, () => ({
        ...NONE,
        rows: [shellRow("older")],
        settledLeftOut: { [projectId]: 2 },
      }));
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      const ask = { projectIds: [projectId], plugin: false, limit: 1 };
      const items = yield* shellOf(session).pipe(
        Stream.tap((item) =>
          item.kind === "settled.leftOut" && item.leftOut[0]?.count === 3
            ? Effect.orDie(session.readSettled!(ask)).pipe(
                Effect.map((ids) => expect(ids).toEqual(["older"])),
              )
            : Effect.void,
        ),
        Stream.take(5),
        Stream.runCollect,
      );
      expect([...items].map(said)).toEqual(["snapshot", "synchronized", [3], "older", [2]]);
      expect(limits).toEqual([25]);
      expect(asked.map(({ method, payload }) => ({ method, payload }))).toEqual([
        {
          method: "hal-c2.settledThreads",
          payload: {
            shelves: [[projectId, false, "2026-01-02T00:00:00.000Z", "newest"]],
            limit: 1,
          },
        },
      ]);
    }),
  );

  it.effect("are asked for again when the rows were sent whole while they were read", () =>
    Effect.gen(function* () {
      const mc = leavingOut(true, (_payload, call) => {
        if (call === 1) mc.whole();
        return { ...NONE, rows: [shellRow(`answer-${call}`)], settledLeftOut: { [projectId]: 2 } };
      });
      const session = yield* makeV3Session({ socket: mc.socket, environmentId: ENVIRONMENT });
      const ask = { projectIds: [projectId], plugin: false, limit: 1 };
      let reading = false;
      const items = yield* shellOf(session).pipe(
        Stream.tap((item) => {
          if (item.kind !== "settled.leftOut" || reading) return Effect.void;
          reading = true;
          return Effect.orDie(session.readSettled!(ask));
        }),
        Stream.takeUntil((item) => item.kind === "thread.updated"),
        Stream.runCollect,
      );
      expect([...items].map(said).at(-1)).toBe("answer-2");
      expect(mc.asked).toHaveLength(2);
    }),
  );

  it.effect("are never asked of an MC that leaves none out", () =>
    Effect.gen(function* () {
      const { socket, asked, limits } = leavingOut(false, () => null);
      const session = yield* makeV3Session({ socket, environmentId: ENVIRONMENT });
      yield* shellOf(session).pipe(Stream.take(1), Stream.runDrain);
      yield* session.readSettled!({ query: "bill" });
      expect(limits).toEqual([undefined]);
      expect(asked).toEqual([]);
    }),
  );
});

describe("the shell of another machine of the cluster", () => {
  const PEER = "hal_c2@there";
  const row = (mc: string, id: string) => [mc, id, "thread", { ...encodedShell, id }];
  const mcs = [
    { mc: "hal_c2@here", online: true, environment: { environmentId: "env-here" } },
    { mc: PEER, online: false, environment: { environmentId: "env-there" } },
  ].map((entry) => ({ ...entry, epoch: "e1", rev: 1, reset: true }));

  it.effect("is told as the MC last heard it, and again when it changes", () =>
    Effect.gen(function* () {
      let listener: (frame: ShapeFrame) => void = () => {};
      const send = (frame: unknown) => listener(frame as ShapeFrame);
      const { socket } = socketAnswering(
        async () => null,
        () => ({}),
      );
      const shellSocket = {
        ...socket,
        subscribeShell: (onFrame: typeof listener) => {
          listener = onFrame;
          queueMicrotask(() =>
            send({ t: "shell", mcs, rows: [row("hal_c2@here", "ours"), row(PEER, "theirs")] }),
          );
          return () => {};
        },
      } as unknown as ClusterSocket;
      const session = yield* makeV3Session({ socket: shellSocket, environmentId: ENVIRONMENT });
      const subscribeShell = session.client[
        ORCHESTRATION_V2_WS_METHODS.subscribeShell
      ] as unknown as (request: unknown) => Stream.Stream<OrchestrationV2ShellStreamItem>;
      yield* Effect.forkScoped(Stream.runDrain(subscribeShell({})));

      const heard: string[][] = [];
      yield* session.peerShell!("env-there").pipe(
        Stream.tap(({ threads }) =>
          Effect.sync(() => {
            heard.push(threads.map((thread) => thread.id as string));
            if (heard.length > 1) return;
            // Only what changes on that machine is told again.
            const changed = { t: "shell.rows", epoch: "e1", rev: 2 };
            send({
              ...changed,
              mc: "hal_c2@here",
              rows: [["ours-2", "thread", { ...encodedShell, id: "ours-2" }]],
            });
            send({
              ...changed,
              mc: PEER,
              rows: [["theirs-2", "thread", { ...encodedShell, id: "theirs-2" }]],
            });
          }),
        ),
        Stream.take(2),
        Stream.runDrain,
      );
      expect(heard).toEqual([["theirs"], ["theirs", "theirs-2"]]);
    }).pipe(Effect.scoped),
  );
});
