import * as NodePath from "node:path";

import { resolveHalC2Dirs, type HalC2DirsEnvironment } from "@hal-c2/shared/xdgDirs";

interface DirsInput {
  readonly env: HalC2DirsEnvironment & Readonly<Record<string, string | undefined>>;
  readonly homeDir: string;
  readonly platform: NodeJS.Platform;
}

const pathOf = ({ platform }: DirsInput) =>
  platform === "win32" ? NodePath.win32 : NodePath.posix;

/**
 * Where a user's `shell.qml` (and extra `qml/` modules) override the default
 * shell: `HAL_C2_TUI_SHELL_DIR`, else `shell/tui` in HAL-C2's config directory
 * (`HAL_C2_HOME/config`, `XDG_CONFIG_HOME/hal-c2` or `~/.config/hal-c2`).
 */
export function resolveShellConfigDir(input: DirsInput): string {
  const explicit = input.env.HAL_C2_TUI_SHELL_DIR?.trim();
  if (explicit) {
    return explicit;
  }
  const { config } = resolveHalC2Dirs(input);
  return pathOf(input).join(config, "shell", "tui");
}

/**
 * Where the prompts set aside in the terminal are kept: with the data the user would miss, so
 * `HAL_C2_TUI_SHELL_DIR` does not move them.
 */
export function resolvePromptStashDir(input: DirsInput): string {
  return pathOf(input).join(resolveHalC2Dirs(input).data, "tui", "stash");
}

/** Where text typed on a Space's pages is kept while no MC has taken it, beside the stash. */
export function resolveSpaceDraftsDir(input: DirsInput): string {
  return pathOf(input).join(resolveHalC2Dirs(input).data, "tui", "space-drafts");
}
