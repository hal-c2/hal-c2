// Steps for settings/source-control.feature (@tui): the source control settings
// page lists the server's version-control and hosting tools with their state.
import { expect } from "bun:test";
import type { SourceControlDiscoveryResult } from "@hal-c2/contracts";
import * as Option from "effect/Option";

import { step } from "../../steps.ts";
import { toolRows } from "../../../src/host/sections/sourceControl.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { chooseRow, connected, pageText, paneWords, sectionState } from "../settingsWorld.ts";
import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { settle, useClient, type World } from "../world.ts";

const shared = { installHint: "Install it on the server.", detail: Option.none() };

/** Git, a signed-in GitHub, a signed-out GitLab and no Bitbucket CLI. */
const DISCOVERY = {
  versionControlSystems: [
    {
      kind: "git",
      implemented: true,
      label: "Git",
      status: "available",
      version: Option.some("2.45.0"),
      ...shared,
    },
  ],
  sourceControlProviders: [
    {
      kind: "github",
      label: "GitHub",
      status: "available",
      version: Option.some("2.60.0"),
      ...shared,
      auth: {
        status: "authenticated",
        account: Option.some("octocat"),
        host: Option.some("github.com"),
        detail: Option.none(),
      },
    },
    {
      kind: "gitlab",
      label: "GitLab",
      status: "available",
      version: Option.some("1.40.0"),
      ...shared,
      auth: {
        status: "unauthenticated",
        account: Option.none(),
        host: Option.none(),
        detail: Option.some("Run glab auth login"),
      },
    },
    {
      kind: "bitbucket",
      label: "Bitbucket",
      status: "missing",
      version: Option.none(),
      ...shared,
      installHint: "Install the Bitbucket CLI",
      auth: {
        status: "unknown",
        account: Option.none(),
        host: Option.none(),
        detail: Option.none(),
      },
    },
  ],
} as unknown as SourceControlDiscoveryResult;

step("the user is connected to an environment and opens Settings, Source Control", (ctx: World) => {
  useClient(ctx, { discoverSourceControl: async () => DISCOVERY });
});

step("the user opens source control settings in the terminal client", async (ctx: World) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Source Control");
  expect(sectionState(ctx).id).toBe("sourceControl");
  expect(ctx.host!.state.get("mode")).toBe("section");
});

step("each tool is shown as authenticated, unavailable or needing setup", async (ctx: World) => {
  const screen = await paneWords(ctx);
  expect(toolRows(DISCOVERY).map((row) => `${row.label}: ${row.state}`)).toEqual([
    "Git: available",
    "GitHub: authenticated",
    "GitLab: needs setup",
    "Bitbucket: unavailable",
  ]);
  expect(screen).toContain("GitHub authenticated · as octocat");
  expect(screen).toContain("GitLab needs setup · Run glab auth login");
  expect(screen).toContain("Bitbucket unavailable · Install the Bitbucket CLI");
  expect(screen).toContain("Git available · 2.45.0");
  expect(pageText(ctx)).toContain("Rescan Git and hosting tools");
});

interface ProbeWorld extends World {
  /** What a scan answers now and once the tool is broken, and the MC's advice for it. */
  probe?: {
    found: SourceControlDiscoveryResult;
    broken: SourceControlDiscoveryResult;
    advice: string;
  };
}

/** The scan with `kind` answering what the MC says of a tool whose version probe failed. */
function withBroken(kind: string, label: string, advice: string): SourceControlDiscoveryResult {
  const others = DISCOVERY.sourceControlProviders.filter((tool) => tool.kind !== kind);
  const broken = {
    kind,
    label,
    status: "missing",
    version: Option.none(),
    installHint: advice,
    detail: Option.none(),
    auth: {
      status: "unknown",
      account: Option.none(),
      host: Option.none(),
      detail: Option.none(),
    },
  };
  return {
    ...DISCOVERY,
    sourceControlProviders: [...others, broken],
  } as unknown as SourceControlDiscoveryResult;
}

step(
  /^(gh|fj) is on the MC's PATH but its version probe (times out|exits with a non-zero status|times out and tea is absent)$/,
  (ctx: ProbeWorld, cli: string, failure: string) => {
    const what = failure.startsWith("times out")
      ? "timed out after 10000 ms"
      : "exited with status 3";
    const advice = `\`/opt/tools/${cli} --version\` ${what}. Run it on the server to see why, then rescan.`;
    const broken =
      cli === "gh"
        ? withBroken("github", "GitHub", advice)
        : withBroken("forgejo", "Forgejo / Gitea", advice);
    // The tool breaks after the page's own scan, so only the rescan can show it.
    ctx.probe = { found: DISCOVERY, broken, advice };
    useClient(ctx, { discoverSourceControl: async () => ctx.probe!.found });
  },
);

step("the user rescans Git and hosting integrations", async (ctx: ProbeWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Source Control");
  expect(await paneWords(ctx)).not.toContain("/opt/tools/");
  ctx.probe!.found = ctx.probe!.broken;
  await chooseRow(ctx, "Rescan Git and hosting tools");
});

step(
  /^(GitHub|Forgejo \/ Gitea) reports the probe failure and the resolved executable path instead of showing install instructions$/,
  async (ctx: ProbeWorld, host: string) => {
    const { advice } = ctx.probe!;
    expect(await paneWords(ctx)).toContain(`${host} unavailable · ${advice}`);
    // The same tool in the repository menu.
    await runPaletteCommand(ctx, "Source-control providers");
    await settle(ctx);
    const select = ctx.host!.state.get("select") as TuiSelectState;
    expect(select.options.find((option) => option.label === host)?.description).toBe(
      `unavailable: ${advice} · sign-in unknown`,
    );
  },
);
