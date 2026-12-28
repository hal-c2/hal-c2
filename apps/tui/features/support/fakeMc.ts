// A fake protocol-3 MC for launch.feature: just enough of the MC's HTTP
// and socket surface for the client to find it, sign in and open its session.
//
// HTTP: the environment descriptor, `/oauth/token` (a pairing token for a bearer
// session), `/api/auth/session` and `/api/auth/websocket-ticket`, which accept the
// MC's access token or a session's bearer. Socket: `/ws?wsTicket=` (single use),
// a `hello`, a `config` frame for any config subscription, a `shell` snapshot, and
// `unsupported` for every RPC. It records what the client did so steps can check
// it, and can drop every socket. The real MC is covered by `mix features`
// (mc/platform/*.feature).
import type { Server, ServerWebSocket } from "bun";

import {
  OrchestrationProjectShell,
  OrchestrationV2ThreadShell,
  type ServerDirectEndpoint,
} from "@hal-c2/contracts";
import * as Schema from "effect/Schema";

import {
  v2Project,
  v2ThreadShell,
} from "../../../../packages/client-runtime/src/state/orchestrationV2TestFixtures.ts";

export const FAKE_MC_ENVIRONMENT_ID = "fake-mc-environment";
const MC_NAME = "fake@mc";

const AUTH = {
  policy: "loopback-browser",
  bootstrapMethods: ["one-time-token"],
  sessionMethods: ["bearer-access-token"],
  sessionCookieName: "hal_c2_session",
};
const SCOPES = ["orchestration:read", "orchestration:operate", "access:write", "terminal:operate"];

function descriptor(origin: string, options: FakeMcOptions) {
  return {
    environmentId: options.environmentId ?? FAKE_MC_ENVIRONMENT_ID,
    label: options.label ?? `Fake MC ${new URL(origin).port}`,
    platform: { os: "linux", arch: "x64", ...options.platform },
    serverVersion: "0.0.0",
    orchestrationProtocolVersion: options.protocol ?? 3,
    capabilities: {},
  };
}

/** The smallest config a protocol-3 client decodes (captured from a real MC, trimmed). */
function config(origin: string, options: FakeMcOptions) {
  return {
    auth: AUTH,
    availableEditors: [],
    cwd: "/tmp/fake-mc",
    directEndpoints: options.directEndpoints,
    environment: descriptor(origin, options),
    issues: [],
    keybindingRules: [],
    keybindings: [],
    keybindingsConfigPath: "/tmp/fake-mc/keybindings.json",
    observability: {
      localTracingEnabled: false,
      logsDirectoryPath: "/tmp/fake-mc/logs",
      otlpLogsEnabled: false,
      otlpMetricsEnabled: false,
      otlpTracesEnabled: false,
    },
    providers: [],
    settings: {},
  };
}

export interface FakeSession {
  readonly label: string;
  readonly bearerToken: string;
  revoked: boolean;
}

/** A socket the client opened with a ticket, and the shapes it subscribed. */
export interface FakeSocket {
  readonly url: string;
  readonly ticket: string;
  readonly shapes: Array<Record<string, unknown>>;
}

export interface FakeMc {
  readonly origin: string;
  readonly accessToken: string;
  readonly sessions: FakeSession[];
  /** Bearers each ticket request carried, in order. */
  readonly ticketBearers: string[];
  /**
   * Each ticket request, in order: when it arrived (`Date.now()`) and, once the
   * client hung up on it, when (`endedAt`).
   */
  readonly ticketRequests: Array<{ readonly startedAt: number; endedAt?: number }>;
  readonly sockets: FakeSocket[];
  /** How many of them are open now. */
  readonly openSockets: () => number;
  /** Pairing tokens the MC still accepts (each works once). */
  readonly pairingTokens: Set<string>;
  readonly tokenExchanges: number;
  /** Close every open socket, as an MC restart or network drop would. */
  dropConnections(): void;
  /** Send the shell snapshots `holdShell` kept back. */
  releaseShell(): void;
  /** Resolves once `check` holds, re-checked whenever the client does something. */
  until(check: () => boolean, what: string, timeoutMs?: number): Promise<void>;
  stop(): void;
}

/** How long the client gets to do what a step waits for; failing past it is a bug. */
const UNTIL_TIMEOUT_MS = 10_000;

export interface FakeMcOptions {
  readonly accessToken?: string;
  readonly pairingToken?: string;
  /** Answer no socket ticket request, as an MC that accepts the connection and never replies. */
  readonly silentTickets?: boolean;
  /** Keep every `shell` snapshot the client asks for back until `releaseShell()`. */
  readonly holdShell?: boolean;
  /** The orchestration protocol the descriptor declares (3 by default). */
  readonly protocol?: number;
  readonly environmentId?: string;
  readonly label?: string;
  /** What the descriptor adds about the machine (`machine`, `machineId`). */
  readonly platform?: Readonly<Record<string, string>>;
  /**
   * The addresses the MC says it has. The client may go to them once this MC is gone, so
   * the client leaves before it stops.
   */
  readonly directEndpoints?: ReadonlyArray<ServerDirectEndpoint>;
  /** The projects of the `shell` snapshot and the titles of their threads; none by default. */
  readonly projects?: ReadonlyArray<FakeProject>;
}

interface FakeProject {
  readonly title: string;
  readonly threads: ReadonlyArray<string>;
}

const encodeProject = Schema.encodeSync(Schema.toCodecJson(OrchestrationProjectShell));
const encodeThread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2ThreadShell));

/** The `shell` rows of the projects and their threads, `[mc, id, kind, row]` each. */
const shellRows = (projects: ReadonlyArray<FakeProject>) =>
  projects.flatMap(({ title, threads }) => {
    const project = { ...v2Project, id: `project-${title}` as never, title };
    return [
      [MC_NAME, project.id, "project", encodeProject(project)],
      ...threads.map((name) => {
        const id = `thread-${name}` as never;
        const thread = { ...v2ThreadShell, id, projectId: project.id, title: name };
        return [MC_NAME, id, "thread", encodeThread(thread)];
      }),
    ];
  });

interface SocketData {
  readonly record: FakeSocket;
}

function bearer(request: Request): string | null {
  const header = request.headers.get("authorization") ?? "";
  return header.startsWith("Bearer ") ? header.slice("Bearer ".length).trim() : null;
}

async function formOrJson(request: Request): Promise<Record<string, string>> {
  const type = request.headers.get("content-type") ?? "";
  if (type.includes("application/json")) return (await request.json()) as Record<string, string>;
  return Object.fromEntries(new URLSearchParams(await request.text()));
}

export function startFakeMc(options: FakeMcOptions = {}): FakeMc {
  const accessToken = options.accessToken ?? "fake-mc-access-token";
  const sessions: FakeSession[] = [];
  const ticketBearers: string[] = [];
  const ticketRequests: Array<{ startedAt: number; endedAt?: number }> = [];
  const sockets: FakeSocket[] = [];
  const pairingTokens = new Set(options.pairingToken ? [options.pairingToken] : []);
  const tickets = new Set<string>();
  const open = new Set<ServerWebSocket<SocketData>>();
  // Sockets whose `shell` snapshot is held back, with the frame id to answer.
  const heldShells: Array<{ ws: ServerWebSocket<SocketData>; id: number | undefined }> = [];
  let shellReleased = !options.holdShell;
  const rows = shellRows(options.projects ?? []);
  let tokenExchanges = 0;
  let nextId = 1;
  const waiters = new Set<() => void>();
  const changed = () => {
    for (const waiter of waiters) waiter();
  };

  const authenticated = (token: string | null) =>
    token !== null &&
    (token === accessToken || sessions.some((s) => s.bearerToken === token && !s.revoked));

  const handle = async (
    request: Request,
    bun: Server<SocketData>,
  ): Promise<Response | undefined> => {
    const url = new URL(request.url);
    const origin = `http://127.0.0.1:${url.port}`;
    switch (url.pathname) {
      case "/.well-known/hal-c2/environment":
        return Response.json(descriptor(origin, options));
      case "/oauth/token": {
        tokenExchanges++;
        const body = await formOrJson(request);
        // A typed code is folded as HalC2.Auth folds it; a link's token is taken as it is.
        const given = body.subject_token ?? "";
        const folded = given.replace(/[\s-]/g, "").toUpperCase();
        const token = pairingTokens.has(folded) ? folded : given;
        if (!pairingTokens.delete(token)) {
          return Response.json({ error: "invalid_grant" }, { status: 400 });
        }
        const session = {
          label: body.client_label ?? "",
          bearerToken: `fake-session-${nextId++}`,
          revoked: false,
        };
        sessions.push(session);
        return Response.json({
          access_token: session.bearerToken,
          issued_token_type: "urn:ietf:params:oauth:token-type:access_token",
          token_type: "Bearer",
          expires_in: 30 * 24 * 60 * 60,
          scope: SCOPES.join(" "),
        });
      }
      case "/api/auth/session":
        return Response.json(
          authenticated(bearer(request))
            ? {
                authenticated: true,
                auth: AUTH,
                scopes: SCOPES,
                sessionMethod: "bearer-access-token",
                expiresAt: "9999-12-31T23:59:59.999Z",
              }
            : { authenticated: false, auth: AUTH },
        );
      case "/api/auth/websocket-ticket": {
        const token = bearer(request);
        ticketBearers.push(token ?? "");
        const asked: { startedAt: number; endedAt?: number } = { startedAt: Date.now() };
        ticketRequests.push(asked);
        if (options.silentTickets) {
          // The client giving up on the request is the connection closing.
          request.signal.addEventListener("abort", () => {
            asked.endedAt = Date.now();
            changed();
          });
          changed();
          return new Promise<Response>(() => {});
        }
        if (!authenticated(token)) {
          return Response.json(
            { _tag: "EnvironmentAuthInvalidError", reason: "invalid_credential" },
            { status: 401 },
          );
        }
        const ticket = `fake-ticket-${nextId++}`;
        tickets.add(ticket);
        return Response.json({
          ticket,
          expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
        });
      }
      case "/ws": {
        const ticket = url.searchParams.get("wsTicket") ?? "";
        if (!tickets.delete(ticket)) return new Response("unauthorized", { status: 401 });
        const record: FakeSocket = { url: request.url, ticket, shapes: [] };
        sockets.push(record);
        if (bun.upgrade(request, { data: { record } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      default:
        return new Response("not found", { status: 404 });
    }
  };

  const server = Bun.serve<SocketData>({
    hostname: "127.0.0.1",
    port: 0,
    // Never time a request out server-side: in the silent-ticket scenario the only
    // 10s in the race must be the client's, or the scenario passes without it.
    idleTimeout: 0,
    fetch: (request, bun) => handle(request, bun).finally(changed),
    websocket: {
      open: (ws) => {
        open.add(ws);
        changed();
        ws.send(JSON.stringify({ t: "hello", mc: MC_NAME, protocol: 3 }));
      },
      close: (ws) => {
        open.delete(ws);
        for (let i = heldShells.length - 1; i >= 0; i--) {
          if (heldShells[i]!.ws === ws) heldShells.splice(i, 1);
        }
        changed();
      },
      message: (ws, raw) => {
        const frame = JSON.parse(String(raw)) as {
          t: string;
          id?: number;
          shape?: Record<string, unknown>;
        };
        const origin = `http://127.0.0.1:${server.port}`;
        if (frame.t === "ping") ws.send(JSON.stringify({ t: "pong" }));
        if (frame.t === "rpc") {
          ws.send(JSON.stringify({ t: "rpc.error", id: frame.id, error: "unsupported" }));
        }
        if (frame.t !== "sub" || !frame.shape) return;
        ws.data.record.shapes.push(frame.shape);
        changed();
        if (frame.shape.type === "config") {
          ws.send(
            JSON.stringify({
              t: "config",
              id: frame.id,
              mc: MC_NAME,
              config: config(origin, options),
            }),
          );
        }
        if (frame.shape.type === "shell") {
          if (shellReleased) {
            ws.send(JSON.stringify({ t: "shell", id: frame.id, rows: rows, mcs: [] }));
          } else heldShells.push({ ws, id: frame.id });
        }
      },
    },
  });

  return {
    origin: `http://127.0.0.1:${server.port}`,
    accessToken,
    sessions,
    ticketBearers,
    ticketRequests,
    sockets,
    openSockets: () => open.size,
    pairingTokens,
    get tokenExchanges() {
      return tokenExchanges;
    },
    dropConnections: () => {
      for (const ws of open) ws.close(1012, "MC restarting");
    },
    releaseShell: () => {
      shellReleased = true;
      for (const { ws, id } of heldShells.splice(0)) {
        ws.send(JSON.stringify({ t: "shell", id, rows: rows, mcs: [] }));
      }
    },
    until: (check, what, timeoutMs = UNTIL_TIMEOUT_MS) =>
      new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          waiters.delete(waiter);
          reject(new Error(`the fake MC timed out waiting for ${what}`));
        }, timeoutMs);
        const waiter = () => {
          if (!check()) return;
          clearTimeout(timer);
          waiters.delete(waiter);
          resolve();
        };
        waiters.add(waiter);
        waiter();
      }),
    stop: () => server.stop(true),
  };
}
