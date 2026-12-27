import { loadPreferenceForWeight } from "../../loadBalancing.ts";
import type { LoadBalancingController } from "../loadBalancingState.ts";
import type { SectionItem, SettingsSection } from "../settingsSections.ts";

const ABOUT =
  "New threads in shared projects start on the machine with the most free CPU and memory, weighted by each machine's preference.";

/**
 * Balancing new threads across the cluster: the switch, and how often each machine that is
 * switched on gets them. The preferences show while balancing is off and wait for it to be
 * turned on.
 */
export function loadBalancingSection(balancing: LoadBalancingController): SettingsSection {
  const items = (): SectionItem[] => {
    const state = balancing.state();
    if (state === null) {
      return [{ kind: "note", text: "Load balancing needs two machines that are switched on." }];
    }
    const { settings, error, machines } = state;
    const failed: SectionItem[] =
      error === null ? [] : [{ kind: "note", text: error, tone: "error" }];
    if (settings === null) {
      return error === null ? [{ kind: "note", text: "Reading load balancing…" }] : failed;
    }
    const { enabled, weights } = settings;
    return [
      ...failed,
      {
        kind: "row",
        id: "enabled",
        label: "Automatically balance load",
        value: enabled ? "On" : "Off",
        tone: "accent",
        run: () => balancing.setEnabled(!enabled),
      },
      { kind: "note", text: ABOUT },
      { kind: "heading", text: "How often each machine gets new threads" },
      ...machines.map((machine): SectionItem => ({
        kind: "row",
        id: `machine:${machine.id}`,
        label: machine.label,
        value: loadPreferenceForWeight(weights[machine.id]).label,
        ...(enabled
          ? { tone: "accent", run: () => balancing.choosePreference(machine.id) }
          : { tone: "dim" }),
      })),
      ...(enabled
        ? []
        : [
            { kind: "note", text: "Turn on load balancing to change these." } satisfies SectionItem,
          ]),
    ];
  };

  return {
    id: "loadBalancing",
    commands: () =>
      balancing.state() === null
        ? []
        : [
            {
              id: "section.loadBalancing",
              title: "Load balancing settings",
              keywords: "cluster machines balance new threads prefer less often manual only",
              action: "section.open",
              payload: { id: "loadBalancing" },
            },
          ],
    open: () => void balancing.refresh(),
    page: () => ({ title: "load balancing", items: items() }),
  };
}
