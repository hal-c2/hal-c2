// What a thread link in a message points at, and what it reads: the thread's title now.
import { clip, oneLine, plainLines } from "../format.ts";
import type {
  TuiProjectShell,
  TuiShellSnapshot,
  TuiThreadShell,
} from "../orchestrationV2Adapter.ts";
import { parseThreadLink, type ThreadLink } from "../threadLinks.ts";
import { mayShow } from "./hiddenThreads.ts";
import type { UnlistedLinks } from "./unlistedLinks.ts";

/** The most cells a title takes in a link's place, and its project's icon. */
const TITLE_CELLS = 60;
const ICON_CELLS = 4;
export const UNREACHABLE_LINK = "Thread on another machine";
export const GONE_LINK = "Thread no longer available";
/** Tags are hidden, and it is a hidden thread, or one nobody can say of that it is not. */
export const HIDDEN_LINK = "Thread not shown";

export type LinkedThread =
  | { readonly kind: "listed"; readonly thread: TuiThreadShell }
  /** It moved to a machine this client has no list from. */
  | {
      readonly kind: "moved";
      readonly to: { readonly label: string; readonly environmentId: string };
    }
  /** The link names an environment this client is not connected to. */
  | { readonly kind: "elsewhere" }
  /** Not in any list held: not loaded yet, or deleted. */
  | { readonly kind: "unlisted" };

/** Looks links up in one shell snapshot, indexing its threads once, on the first link. */
export function linkedThreads(
  shell: TuiShellSnapshot | null,
  ownEnvironmentId: string | null,
): (link: ThreadLink) => LinkedThread {
  let listed: Map<string, TuiThreadShell> | null = null;
  return (link) => {
    listed ??= new Map(shell?.threads.map((thread) => [thread.id as string, thread]));
    const thread = listed.get(link.threadId);
    if (thread) return { kind: "listed", thread };
    const moved = shell?.movedAway?.find((row) => row.id === link.threadId)?.movedTo;
    if (moved) return { kind: "moved", to: moved };
    const env = link.environmentId;
    const connected =
      env === "" ||
      ownEnvironmentId === null ||
      env === ownEnvironmentId ||
      (shell?.machines?.some((machine) => machine.id === env && machine.online) ?? false);
    return { kind: connected ? "unlisted" : "elsewhere" };
  };
}

const cleaned = (text: string, cells: number) => clip(oneLine(plainLines(text)).trim(), cells);

/** The icon the user gave a project, as a terminal can write it: its emoji or its letters. */
function projectMark(project: TuiProjectShell | undefined): string {
  const icon = project?.projectIcon;
  if (icon?.kind === "emoji") return cleaned(icon.emoji, ICON_CELLS);
  return icon?.kind === "monogram" ? `[${cleaned(icon.text, ICON_CELLS)}]` : "";
}

/**
 * What the thread links of one drawing read, by address; null keeps the label as written.
 * A title comes from another machine or an agent, so it is cleaned to one line of plain
 * text and cut to fit; its project's icon stands before it. A link naming an environment
 * whose list is held, and no thread in it, is one that was deleted; when the list left
 * settled threads out, `unlisted` asks for it first. A link without an environment cannot
 * say that its thread is gone.
 */
export function threadLinkLabels(
  shell: TuiShellSnapshot | null,
  ownEnvironmentId: string | null,
  unlisted?: Pick<UnlistedLinks, "ask" | "gone">,
): (url: string) => string | null {
  const find = linkedThreads(shell, ownEnvironmentId);
  const held = (env: string) =>
    env !== "" &&
    ownEnvironmentId !== null &&
    (env === ownEnvironmentId ||
      (shell?.projects.some((project) => project.machineId === env) ?? false));
  const leftOut = new Set(shell?.settledLeftOut?.map(({ projectId }) => projectId as string));
  /** Whether a machine's list left nothing out; no machine named means all of them. */
  const whole = (env: string) =>
    env === ""
      ? leftOut.size === 0
      : !shell?.projects.some(
          (project) => leftOut.has(project.id) && (project.machineId ?? ownEnvironmentId) === env,
        );
  return (url) => {
    const link = parseThreadLink(url);
    if (!link || !shell) return null;
    const found = find(link);
    if (found.kind === "listed") {
      const { title, projectId } = found.thread;
      const words = cleaned(title, TITLE_CELLS);
      const mark = projectMark(shell.projects.find((project) => project.id === projectId));
      return words && mark ? `${mark} ${words}` : words || null;
    }
    if (found.kind !== "unlisted") return UNREACHABLE_LINK;
    if (!mayShow(shell, link.threadId)) return HIDDEN_LINK;
    const gone = unlisted?.gone(link.threadId) || whole(link.environmentId);
    if (!gone) unlisted?.ask(link.threadId);
    return gone && held(link.environmentId) ? GONE_LINK : null;
  };
}
