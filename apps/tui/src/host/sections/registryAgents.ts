import {
  type AcpRegistrySearchAgent,
  type AcpRegistrySearchResult,
  resolveOfficialAcpRegistryIconUrl,
} from "@hal-c2/contracts";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { type Json, object, withInstance } from "./providerInstance.ts";
import { changeSettings, errorText, LOCAL } from "./shared.ts";
import { oneLine } from "./welcomeAgents.ts";

// Agents from the ACP Registry, found by name and added as provider instances the way the
// desktop's Providers page adds them (`provider/drivers.rs` names them the same).

const DRIVER = "acpRegistry";
/** The longest query the MC takes. */
const LONGEST_QUERY = 120;

/** The agents the settings already have, by registry id. */
const addedIn = (settings: Json): Set<unknown> =>
  new Set(
    Object.values(object(settings.providerInstances))
      .map(object)
      .filter(({ driver }) => driver === DRIVER)
      .map(({ config }) => object(config).agentId),
  );

/** The id for an agent called `name`, numbered past the ones the settings hold. */
export function registryInstanceId(name: string, settings: Json): string {
  const slug = name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "")
    .slice(0, 48);
  const base = `${DRIVER}_${slug || "custom"}`;
  const taken = object(settings.providerInstances);
  let id = base;
  for (let number = 2; Object.hasOwn(taken, id); number += 1) id = `${base}_${number}`;
  return id;
}

export function registryAgents(
  host: SectionHost,
  /** An agent was added: what the machine has is read again. */
  added: () => void,
) {
  const { client } = host;
  let view: {
    readonly query: string;
    readonly agents: ReadonlyArray<AcpRegistrySearchAgent> | null;
    readonly error: string | null;
  } | null = null;
  /** By registry id: how adding it goes. */
  const adding = new Map<string, "adding" | "added">();

  const search = (query: string) => {
    const mine = { query, agents: null, error: null };
    view = mine;
    host.refresh();
    void host.track(
      client.mcCall<AcpRegistrySearchResult>("server.searchAcpRegistry", { query }).then(
        ({ agents }) => {
          if (view === mine) view = { ...mine, agents };
          host.refresh();
        },
        (cause) => {
          if (view === mine) view = { ...mine, error: errorText(cause) };
          host.refresh();
        },
      ),
    );
  };

  const add = async (agent: AcpRegistrySearchAgent, name: string) => {
    adding.set(agent.id, "adding");
    host.refresh();
    try {
      await client.mcCall("server.prepareAcpRegistryAgent", { agentId: agent.id });
      const icon = resolveOfficialAcpRegistryIconUrl(agent.icon);
      await changeSettings(client, LOCAL, (settings) =>
        // Another client may have added it while it was downloaded.
        addedIn(settings).has(agent.id)
          ? null
          : withInstance(settings, registryInstanceId(name, settings), {
              driver: DRIVER,
              displayName: name,
              enabled: true,
              config: {
                agentId: agent.id,
                distribution: "auto",
                ...(icon === null ? {} : { registryIconUrl: icon }),
              },
            }),
      );
      adding.set(agent.id, "added");
      host.status(`${name} was added.`, "success");
      added();
    } catch (cause) {
      adding.delete(agent.id);
      host.status(`Could not add ${name}: ${errorText(cause)}`, "error");
    }
    host.refresh();
  };

  const ask = () =>
    host.ask({ label: "Search the ACP Registry", placeholder: "an agent's name" }, (typed) =>
      search(typed.slice(0, LONGEST_QUERY)),
    );

  return {
    ask,
    isOpen: () => view !== null,
    /** Leaves the results; false when none show. */
    close: () => {
      const open = view !== null;
      view = null;
      return open;
    },
    page: (settings: Json): SectionItem[] => {
      if (view === null) return [];
      const items: SectionItem[] = [
        {
          kind: "heading",
          text: `ACP Registry: ${view.query === "" ? "all" : oneLine(view.query)}`,
        },
      ];
      if (view.error !== null) {
        const text = `Could not search the registry: ${oneLine(view.error)}`;
        items.push({ kind: "note", text, tone: "error" });
      } else if (view.agents === null) items.push({ kind: "note", text: "Searching…" });
      else if (view.agents.length === 0) items.push({ kind: "note", text: "No agent matches." });
      const known = addedIn(settings);
      for (const agent of view.agents ?? []) {
        const name = oneLine(agent.name);
        const stands = known.has(agent.id) ? "added" : adding.get(agent.id);
        items.push({
          kind: "row",
          id: `registry-${agent.id}`,
          label: name,
          value: stands === "added" ? "Added" : stands === "adding" ? "Adding…" : "Add",
          tone: stands === "added" ? "success" : stands === "adding" ? "warning" : "accent",
          ...(stands === undefined
            ? {
                run: () =>
                  host.confirm(
                    `Add ${name} ${oneLine(agent.version)} from the ACP Registry? HAL-C2 downloads it and runs it on this machine.`,
                    () => {
                      if (!adding.has(agent.id)) void host.track(add(agent, name));
                    },
                  ),
              }
            : {}),
        });
        if (agent.description !== "") {
          items.push({ kind: "note", text: oneLine(agent.description), indent: 2 });
        }
      }
      items.push({ kind: "blank" });
      items.push({ kind: "row", id: "registry-search", label: "Search again", run: ask });
      return items;
    },
  };
}
