import type { TuiProjectShell } from "../../orchestrationV2Adapter.ts";
import type { MachineFacts } from "../machineFacts.ts";
import type { SettingsSections } from "../settingsSections.ts";
import { autoSettleSection } from "./autoSettle.ts";
import { createAgentImport, type RecentImport } from "./agentImport.ts";
import { awsSection } from "./aws.ts";
import { backgroundActivitySection } from "./backgroundActivity.ts";
import type { ProjectScript } from "@hal-c2/contracts";

import { connectionsSection } from "./connections.ts";
import { diagnosticsSection } from "./diagnostics.ts";
import { environmentsSection } from "./environments.ts";
import { defaultModelSection, fallbackModelSection } from "./modelSetting.ts";
import { flowsSection } from "./flows.ts";
import type { MermaidDiagrams } from "../mermaidDiagrams.ts";
import { projectSearchSection, type SearchWorkspace } from "./projectSearch.ts";
import { loadBalancingSection } from "./loadBalancing.ts";
import type { LoadBalancingController } from "../loadBalancingState.ts";
import { plannerSection } from "./planner.ts";
import { reviewsSection } from "./reviews.ts";
import { mcpConnectorsSection } from "./mcpConnectors.ts";
import { pluginsSection, type PluginsPageHost } from "./plugins.ts";
import { projectsSection } from "./projects.ts";
import { providersSection } from "./providers.ts";
import { resourceMonitorSection } from "./resourceMonitor.ts";
import { sandboxesSection } from "./sandboxes.ts";
import { scheduledTasksSection } from "./scheduledTasks.ts";
import { secretsSection } from "./secrets.ts";
import { slackSection } from "./slack.ts";
import { snoozeOptionsSection } from "./snoozeOptions.ts";
import { sourceControlSection } from "./sourceControl.ts";
import { textGenerationSection } from "./textGeneration.ts";

/** The settings pages the terminal has, in the order the palette lists them. */
import { storageSection } from "./storage.ts";
import { pullRequestWakesSection } from "./pullRequestWakes.ts";
import { subagentsSection } from "./subagents.ts";
import { idleCompactionSection } from "./idleCompaction.ts";
import { updatesSection } from "./updates.ts";
import type { UsageViewStore } from "../usageViewSetting.ts";
import { usageSection } from "./usage.ts";
import { type WelcomeOptions, welcomeSection } from "./welcome.ts";
import { usageLimitsSection } from "./usageLimits.ts";

export function registerSettingsSections(
  sections: SettingsSections,
  options: {
    /** What each machine's MC says of itself. */
    readonly facts: MachineFacts;
    /** The version this app shipped as; null when it was not told. */
    readonly appVersion: string | null;
    readonly after: Parameters<typeof updatesSection>[1]["after"];
    /** Where the usage page keeps the metric, window and providers the user chose. */
    readonly usageView: UsageViewStore;
    /** Whether the client is connected to its MC. */
    readonly connected: () => boolean;
    /** A server was updated: whatever follows its version reads it again. */
    readonly serverUpdated: () => void;
    /** Run a project action in the open thread's terminal; false when it cannot. */
    readonly runProjectAction: (projectId: string, script: ProjectScript) => boolean;
    readonly removeProject: (projectId: string) => void;
    /** The MC that has the project keeps its pin and archive. */
    readonly keepsOrganization: (project: TuiProjectShell) => boolean;
    readonly plugins: PluginsPageHost;
    readonly loadBalancing: LoadBalancingController;
    /** The workspace a content search covers, and opening one of its files at a line. */
    readonly searchWorkspace: () => SearchWorkspace | null;
    readonly openFile: (workspace: SearchWorkspace, path: string, line: number) => boolean;
    /** The environments the client can switch between; null when it was not given any. */
    readonly environments: Parameters<typeof environmentsSection>[1] | null;
    /** The diagrams the MC drew, shared with replies and pages. */
    readonly diagrams: MermaidDiagrams;
    readonly welcome: Pick<WelcomeOptions, "store" | "setup">;
  },
): void {
  sections.register("projects", (host) =>
    projectsSection(host, {
      runAction: options.runProjectAction,
      removeProject: options.removeProject,
      keepsOrganization: options.keepsOrganization,
    }),
  );
  sections.register("projectSearch", (host) =>
    projectSearchSection(host, {
      workspace: options.searchWorkspace,
      openFile: options.openFile,
    }),
  );
  let recent: RecentImport;
  sections.register("agentImport", (host) => {
    const agentImport = createAgentImport(host);
    recent = agentImport.recent;
    return agentImport.section;
  });
  sections.register("welcome", (host) =>
    welcomeSection(host, {
      ...options.welcome,
      recent,
      leave: () => sections.close(),
      visit: (payload) =>
        void sections.dispatch("section.open", { ...payload, returnTo: "welcome" }),
    }),
  );
  sections.register("flows", (host) => flowsSection(host, { diagrams: options.diagrams }));
  const { environments } = options;
  if (environments)
    sections.register("environments", (host) => environmentsSection(host, environments));
  sections.register("connections", (host) => connectionsSection(host, { after: options.after }));
  sections.register("loadBalancing", () => loadBalancingSection(options.loadBalancing));
  sections.register("secrets", secretsSection);
  sections.register("aws", awsSection);
  sections.register("scheduledTasks", scheduledTasksSection);
  sections.register("storage", (host) =>
    storageSection(host, { facts: options.facts, after: options.after }),
  );
  sections.register("sourceControl", sourceControlSection);
  sections.register("backgroundActivity", backgroundActivitySection);
  sections.register("subagents", subagentsSection);
  sections.register("idleCompaction", idleCompactionSection);
  sections.register("pullRequestWakes", pullRequestWakesSection);
  sections.register("autoSettle", autoSettleSection);
  sections.register("snoozeOptions", snoozeOptionsSection);
  sections.register("defaultModel", defaultModelSection);
  sections.register("fallbackModel", fallbackModelSection);
  sections.register("textGeneration", textGenerationSection);
  sections.register("mcpConnectors", mcpConnectorsSection);
  sections.register("sandboxes", sandboxesSection);
  sections.register("diagnostics", diagnosticsSection);
  sections.register("resourceMonitor", resourceMonitorSection);
  sections.register("plugins", (host) => pluginsSection(host, options.plugins));
  sections.register("planner", plannerSection);
  sections.register("reviews", reviewsSection);
  sections.register("providers", providersSection);
  sections.register("slack", slackSection);
  sections.register("usage", (host) => usageSection(host, options.usageView, options.connected));
  sections.register("usageLimits", (host) => usageLimitsSection(host, options.usageView));
  sections.register("updates", (host) =>
    updatesSection(host, {
      appVersion: options.appVersion,
      updated: options.serverUpdated,
      facts: options.facts,
      after: options.after,
      showWelcome: () =>
        void sections.dispatch("section.open", { id: "welcome", returnTo: "updates" }),
    }),
  );
}
