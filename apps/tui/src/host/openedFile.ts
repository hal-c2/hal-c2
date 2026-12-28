// What the file viewer knows of the file it opens: whether it is the project's own, why it
// cannot be edited here, and what to say when it cannot be read.
import * as NodePath from "node:path";

import { pathLine } from "../controlCharacters.ts";

/** Why a file outside the project that a link led to cannot be edited here. */
export const LINKED_READ_ONLY = "A file outside the project opens read-only from a link.";

/** Path rules of the machine `cwd` is on, which need not be this one. */
const pathsOf = (cwd: string) =>
  /^(?:[A-Za-z]:|\\\\)/.test(cwd) ? NodePath.win32 : NodePath.posix;

/** Whether `path`, from the workspace `cwd` or whole, lands outside that workspace. */
export function outsideWorkspace(cwd: string, path: string): boolean {
  if (/^~(?:[\\/]|$)/.test(path)) return true;
  const paths = pathsOf(cwd);
  const inside = paths.relative(cwd, paths.resolve(cwd, path));
  return paths.isAbsolute(inside) || inside === ".." || inside.startsWith(`..${paths.sep}`);
}

/** `link` as the document at `path` has it, from the workspace or whole. */
export function linkFromDocument(cwd: string, path: string, link: string): string {
  if (/^(?:[\\/~]|[A-Za-z]:)/.test(link)) return link;
  const paths = pathsOf(cwd);
  return paths.join(paths.dirname(path), link);
}

/** A file that is not there: its whole path, on which machine, and the folder it was looked up in. */
export function missingFile(cwd: string, path: string, machine: string | null): string {
  const whole = cwd.startsWith("/") && !/^(?:~\/|[A-Za-z]:)/.test(path);
  const tried = whole ? NodePath.posix.resolve(cwd, path) : path;
  return `there is no ${pathLine(tried)} ${machine ? `on ${machine}` : "here"} (looked up in ${cwd}).`;
}

/**
 * Why the MC could not read `path`: its own words where it judged the file, else only that it
 * could not, since what its platform said ("ENOENT", a stack) helps nobody reading it.
 */
export function unreadableFile(cwd: string, path: string, error: unknown): string {
  const failed = error as { readonly failure?: unknown; readonly message?: unknown } | null;
  const judged = typeof failed?.failure === "string" && failed.failure !== "operation_failed";
  if (judged && typeof failed.message === "string") return failed.message;
  return `${pathLine(path)} (looked up in ${cwd}).`;
}
