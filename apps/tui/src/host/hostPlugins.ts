import type { VcsStatusResult } from "@hal-c2/contracts";

import type { TuiProjectShell } from "../orchestrationV2Adapter.ts";
import type { MachineFacts } from "./machineFacts.ts";

/** The bundled plugins that serve a host's pull requests, each named as the host's kind is. */
export type HostPlugin = "github" | "forgejo";

const isHostPlugin = (kind: string | undefined): kind is HostPlugin =>
  kind === "github" || kind === "forgejo";

/** The host of a project nobody has a git status of, where its name alone tells it. */
const KNOWN_HOSTS: Readonly<Record<string, HostPlugin>> = {
  "github.com": "github",
  "codeberg.org": "forgejo",
};

/**
 * The plugin that serves the pull requests of `project` and is off on the project's own
 * machine, or null: they are offered then, and wherever the machine or the host is not known.
 * `status` is the git status of a checkout of it, which knows the host for certain.
 */
export function hostPluginOff(
  facts: Pick<MachineFacts, "machine" | "pluginOff">,
  project: Pick<TuiProjectShell, "machineId" | "repositoryIdentity"> | undefined,
  status: Pick<VcsStatusResult, "sourceControlProvider"> | null,
): HostPlugin | null {
  if (!project) return null;
  const host = project.repositoryIdentity?.canonicalKey.split("/")[0] ?? "";
  const plugin = status?.sourceControlProvider?.kind ?? KNOWN_HOSTS[host];
  if (!isHostPlugin(plugin)) return null;
  const machine = facts.machine(project.machineId);
  return machine && facts.pluginOff(machine, plugin) ? plugin : null;
}

export const hostPluginOffText = (plugin: HostPlugin): string =>
  `The ${plugin} plugin isn't running. Turn it on in Settings › Plugins for pull requests.`;
