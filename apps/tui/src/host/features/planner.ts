import { environmentOf, type Machine } from "../sections/shared.ts";
import { errorText, type Feature, type FeatureKit } from "./kit.ts";

const PLUGIN = "planner";

/**
 * "Planner…": the planner plugin's page (`sections/planner.ts`) for a machine that runs
 * the plugin, picked as the issue queue's machine is when the cluster has several. The
 * command is offered while any reachable machine runs the plugin.
 */
export function createPlannerFeature(kit: FeatureKit): Feature {
  const openOn = (machine: Machine, several: boolean) =>
    kit.dispatch("section.open", {
      id: "planner",
      ...(environmentOf(machine) === undefined ? {} : { environmentId: environmentOf(machine) }),
      ...(several ? { machine: machine.label } : {}),
    });

  const open = () => {
    void kit.track(
      kit.machines.read().then(
        (all) => {
          // An offline machine cannot say whether it runs the plugin: it stays, and says so.
          const machines = all.filter((machine) => !machine.online || runsOn.has(machine.id));
          if (!machines.some((machine) => runsOn.has(machine.id))) {
            kit.status("No machine runs the planner plugin.", "error");
            return;
          }
          if (all.length <= 1) {
            openOn(machines[0]!, false);
            return;
          }
          kit.menu({
            title: "planner · machine",
            options: machines.map((machine) => ({
              label: machine.label,
              description: machine.online ? (machine.local ? "this machine" : "") : "offline",
              value: machine.id,
            })),
            onChoose: (id) => {
              const machine = machines.find((each) => each.id === id);
              if (!machine) return;
              if (!machine.online) {
                kit.status(`${machine.label} is offline; its plan cannot be read.`, "error");
                return;
              }
              openOn(machine, true);
            },
          });
        },
        (error: unknown) => kit.status(`Could not open the planner: ${errorText(error)}`, "error"),
      ),
    );
  };

  // Each machine of the cluster runs its own plugins: follow each one's list.
  const runsOn = new Set<string>();
  const watching = new Map<string, () => void>();
  let anyRuns = false;
  const refresh = () => {
    if (runsOn.size > 0 === anyRuns) return;
    anyRuns = runsOn.size > 0;
    kit.commandsChanged();
  };
  const stop = kit.machines.follow((machines) => {
    for (const [id, unwatch] of watching) {
      if (machines.some((machine) => machine.id === id)) continue;
      unwatch();
      watching.delete(id);
      runsOn.delete(id);
    }
    for (const machine of machines) {
      if (watching.has(machine.id)) continue;
      watching.set(
        machine.id,
        kit.client.subscribePlugins((plugins) => {
          const runs = plugins.some(
            (plugin) => plugin.id === PLUGIN && plugin.enabled && plugin.status === "running",
          );
          if (runs) runsOn.add(machine.id);
          else runsOn.delete(machine.id);
          refresh();
        }, environmentOf(machine)),
      );
    }
    refresh();
  });
  // Following delivers the list already known; this read delivers it if it is new.
  void kit.track(kit.machines.read().catch(() => undefined));

  return {
    dispose: () => {
      stop();
      for (const unwatch of watching.values()) unwatch();
      watching.clear();
    },
    commands: () =>
      anyRuns
        ? [
            {
              id: "planner.open",
              title: "Planner…",
              keywords: "plan tasks milestones board list views gantt",
              action: "planner.open",
            },
          ]
        : [],
    dispatch: (action) => {
      if (action !== "planner.open") return false;
      open();
      return true;
    },
  };
}
