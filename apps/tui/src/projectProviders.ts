import type { ServerProvider } from "@hal-c2/contracts";

import { flattenModelOptions, type ModelOption } from "./models.ts";

// A project's own provider switches (`projectSettingsOverrides.<id>.providerInstances`,
// upstream #17879): each wins over the environment's in either direction, as
// `HalC2.Settings.provider_on?` decides when a turn starts. Pure.

/** A project's switches by provider instance; one it leaves to the environment is absent. */
export type ProviderSwitches = Readonly<Record<string, boolean>>;

const record = (value: unknown): Readonly<Record<string, unknown>> =>
  typeof value === "object" && value !== null && !Array.isArray(value)
    ? (value as Readonly<Record<string, unknown>>)
    : {};

/** The project's id on its own MC, where a cluster prefixes another machine's with that machine's. */
export const idOnItsMachine = (project: {
  readonly id: string;
  readonly machineId?: string | undefined;
}): string =>
  project.machineId !== undefined && project.id.startsWith(`${project.machineId}:`)
    ? project.id.slice(project.machineId.length + 1)
    : project.id;

/** The switches the project `projectId` has in its MC's `settings`. */
export function providerSwitches(settings: object, projectId: string): ProviderSwitches {
  const own = record(record(record(settings).projectSettingsOverrides)[projectId]);
  return Object.fromEntries(
    Object.entries(record(own.providerInstances)).flatMap(([instance, entry]) => {
      const { enabled } = record(entry);
      return typeof enabled === "boolean" ? [[instance, enabled]] : [];
    }),
  );
}

/** Raw `settings` with the projects' switch for `instance` set, or handed back to the environment (null). */
export function withProviderSwitch(
  settings: Readonly<Record<string, unknown>>,
  projectIds: ReadonlyArray<string>,
  instance: string,
  enabled: boolean | null,
): Record<string, unknown> {
  const overrides: Record<string, unknown> = { ...record(settings.projectSettingsOverrides) };
  for (const id of projectIds) {
    const { providerInstances, ...own } = record(overrides[id]);
    const { [instance]: entry, ...others } = record(providerInstances);
    const { enabled: _was, ...rest } = record(entry);
    const next = enabled === null ? rest : { ...rest, enabled };
    const instances = Object.keys(next).length === 0 ? others : { ...others, [instance]: next };
    overrides[id] =
      Object.keys(instances).length === 0 ? own : { ...own, providerInstances: instances };
  }
  return { ...settings, projectSettingsOverrides: overrides };
}

/** The environment's providers as they stand for a project with these switches. */
export const providersInProject = (
  providers: ReadonlyArray<ServerProvider>,
  switches: ProviderSwitches,
): ReadonlyArray<ServerProvider> =>
  Object.keys(switches).length === 0
    ? providers
    : providers.map((provider) => {
        const enabled = switches[provider.instanceId];
        return enabled === undefined || enabled === provider.enabled
          ? provider
          : { ...provider, enabled };
      });

/** The models a picker offers in such a project: `listed` is what the environment offers. */
export const modelsInProject = (
  listed: ReadonlyArray<ModelOption>,
  providers: ReadonlyArray<ServerProvider>,
  switches: ProviderSwitches,
): ReadonlyArray<ModelOption> =>
  Object.keys(switches).length === 0
    ? listed
    : [
        ...listed.filter((option) => switches[option.instanceId] !== false),
        ...flattenModelOptions(
          providersInProject(
            providers.filter(
              ({ enabled, instanceId }) => enabled === false && switches[instanceId] === true,
            ),
            switches,
          ),
        ),
      ];
