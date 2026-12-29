import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** Whether this device has been through the Welcome page, finished or skipped. */
export interface WelcomeStore {
  /** True only when nothing says it was: a file that cannot be read is not a new device. */
  readonly isFresh: () => boolean;
  readonly markDone: () => void;
}

export const WELCOME_FILE = "welcome.json";

/** Kept only while the client runs (what tests use). */
export function memoryWelcome(fresh = true): WelcomeStore {
  let current = fresh;
  return {
    isFresh: () => current,
    markDone: () => {
      current = false;
    },
  };
}

/** Kept in a JSON file that exists once the page is done; what it holds is for people to read. */
export function fileWelcome(path: string): WelcomeStore {
  // A folder that takes no file still has the page shown once a run, not at every reconnect.
  let done = false;
  return {
    isFresh: () => {
      if (done) return false;
      try {
        NodeFS.statSync(path);
        return false;
      } catch (cause) {
        return (cause as NodeJS.ErrnoException).code === "ENOENT";
      }
    },
    markDone: () => {
      done = true;
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        NodeFS.writeFileSync(path, `${JSON.stringify({ done: true })}\n`);
      } catch {
        // The mark still holds for this run.
      }
    },
  };
}
