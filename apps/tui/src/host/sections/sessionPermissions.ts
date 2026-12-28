import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { errorText } from "./shared.ts";
import { SESSION_RETRY_MS } from "./updates.ts";

/** What asking the MC about this session came to; null while the first answer is out. */
type Answer =
  | { readonly kind: "scopes"; readonly scopes: ReadonlyArray<string> | null }
  | { readonly kind: "failed"; readonly reason: string };

/**
 * "Your permissions" on the Connections page: what this session may do on the machine the
 * terminal is connected to, or why that is not shown (upstream #27008). Asked on every new
 * connection, and again every `SESSION_RETRY_MS` after a failure: the connection can stay
 * up all the while.
 */
export function sessionPermissions(
  host: SectionHost,
  after: (ms: number, run: () => void) => () => void,
) {
  const { client } = host;
  let connected = false;
  let answer: Answer | null = null;
  let stopFollowing: (() => void) | null = null;
  let callOffRetry: (() => void) | null = null;
  /** Counts connections: an answer belongs to the one it was asked on. */
  let connection = 0;

  // Not tracked: a slow MC can take minutes to answer (`readSession`).
  const read = () => {
    callOffRetry = null;
    const mine = connection;
    (client.getSessionScopes?.() ?? Promise.resolve(null)).then(
      (scopes) => {
        if (mine !== connection) return;
        answer = { kind: "scopes", scopes };
        host.refresh();
      },
      (cause: unknown) => {
        if (mine !== connection) return;
        answer = { kind: "failed", reason: errorText(cause) };
        callOffRetry = after(SESSION_RETRY_MS, read);
        host.refresh();
      },
    );
  };

  /** Forget what an earlier connection said, and what is still out on it. */
  const forget = () => {
    connection += 1;
    callOffRetry?.();
    callOffRetry = null;
    connected = false;
    answer = null;
  };

  const says = (): SectionItem[] => {
    const warn = (text: string): SectionItem => ({ kind: "note", text, tone: "warning" });
    if (!connected) return [warn("Connect to check your permissions.")];
    if (answer === null) return [{ kind: "note", text: "Checking permissions…" }];
    if (answer.kind === "failed") {
      return [
        warn("Could not verify your permissions. Retrying…"),
        { kind: "note", text: answer.reason, tone: "dim" },
      ];
    }
    if (answer.scopes === null) {
      return [{ kind: "note", text: "This machine does not say what this session may do." }];
    }
    if (answer.scopes.length === 0) {
      return [warn("Your session was not accepted. Reconnect to try again.")];
    }
    return [{ kind: "note", text: answer.scopes.join(", ") }];
  };

  return {
    open: () => {
      stopFollowing ??= client.subscribeConnection((phase) => {
        if ((phase === "connected") === connected) return;
        forget();
        connected = phase === "connected";
        if (connected) read();
        host.refresh();
      });
    },
    close: () => {
      stopFollowing?.();
      stopFollowing = null;
      forget();
    },
    items: (): SectionItem[] => [{ kind: "heading", text: "Your permissions" }, ...says()],
  };
}
