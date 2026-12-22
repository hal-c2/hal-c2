// Steps for the @tui scenarios of settings/mcp-connectors.feature: the MCP connectors page
// of the terminal's settings, over the settings RPCs the desktop uses and the MC's
// `mcpConnectors.projectConfigs`. The fake answers as the MC does (apps/server-ex
// `HalC2.Mcp.Connectors.seal/2`, `HalC2.Mcp.ProjectConfig.status/2`): a secret goes to a
// store of its own and the document keeps `{value: "", valueRedacted: true}`.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { pressKey, settle } from "../world.ts";
import {
  chooseRow,
  documentOf,
  fillField,
  fixture,
  mc,
  openSection,
  pageText,
  sectionState,
  selectRow,
  type SettingsWorld,
} from "../settingsWorld.ts";

const words = (text: string) => text.replace(/\s+/g, " ");
const TOKEN = "ghp_s3cret-token-value";

interface World extends SettingsWorld {
  secrets?: Map<string, string>;
}

/** What the MC keeps of a settings write: sensitive values move to its secret store. */
function sealing(ctx: World): void {
  const secrets = (ctx.secrets = new Map<string, string>());
  fixture(ctx);
  mc(ctx).on("hal-c2.writeSettings", (payload, environmentId) => {
    const document = documentOf(ctx, environmentId ?? "");
    if (document.refuseWrites !== null) throw new Error(document.refuseWrites);
    if (payload.version !== document.version) throw new Error("settings changed");
    const next = { ...payload.settings };
    next.mcpConnectors = (next.mcpConnectors ?? []).map((connector: any) => {
      const seal = (entries: any[] | undefined) =>
        entries?.map((entry) => {
          const key = `${connector.id}/${entry.name}`;
          if (!entry.sensitive) {
            secrets.delete(key);
            const { valueRedacted: _r, ...plain } = entry;
            return plain;
          }
          if (entry.value !== "") secrets.set(key, entry.value);
          return secrets.has(key) ? { ...entry, value: "", valueRedacted: true } : entry;
        });
      return {
        ...connector,
        ...(connector.env ? { env: seal(connector.env) } : {}),
        ...(connector.headers ? { headers: seal(connector.headers) } : {}),
      };
    });
    // A connector that is gone takes its secrets with it.
    const kept = new Set<string>(next.mcpConnectors.map((connector: any) => `${connector.id}/`));
    for (const key of secrets.keys()) {
      if (!Array.from(kept).some((prefix) => key.startsWith(prefix))) secrets.delete(key);
    }
    document.settings = next;
    document.version += 1;
    document.writes.push(next);
    return { version: document.version };
  });
}

const connectorsOf = (ctx: World): any[] => documentOf(ctx).settings.mcpConnectors ?? [];

async function openPage(ctx: World): Promise<void> {
  await openSection(ctx, "mcpConnectors");
}

/** Pick a row and type the answer to the question it asks. */
async function chooseAndFill(ctx: World, row: string, text: string): Promise<void> {
  await chooseRow(ctx, row);
  await fillField(ctx, text);
}

// --- Seeing project MCP servers ----------------------------------------------------

step("the servers each trusted project's .mcp.json adds are listed", async (ctx: World) => {
  documentOf(ctx).settings = {
    mcpConnectors: [{ id: "mcp-1", name: "github", transport: "stdio", command: "github-mcp" }],
  };
  mc(ctx).on("mcpConnectors.projectConfigs", () => ({
    projects: [
      {
        projectId: "shop",
        projectTitle: "Shop",
        source: ".mcp.json",
        state: "loaded",
        errors: [],
        servers: [
          { name: "lint", transport: "stdio", command: "npx", args: ["lint-mcp", "--fast"] },
          { name: "github", transport: "stdio", command: "gh-mcp", overriddenBy: "connector" },
          { name: "docs", transport: "http", url: "https://docs.example.test/mcp" },
        ],
      },
      {
        projectId: "wiki",
        projectTitle: "Wiki",
        source: ".mcp.json",
        state: "untrusted",
        errors: [],
        servers: [],
      },
      {
        projectId: "ops",
        projectTitle: "Ops",
        source: ".mcp.json",
        state: "error",
        errors: [".mcp.json is not valid JSON"],
        servers: [],
      },
    ],
  }));
  await openPage(ctx);
  const text = words(pageText(ctx));
  // Under the project, from its file, with what each runs.
  expect(text).toContain("Shop · .mcp.json");
  expect(text).toContain("lint npx lint-mcp --fast");
  expect(text).toContain("docs https://docs.example.test/mcp");
  // A name the user's own connector has is theirs.
  expect(text).toContain("github gh-mcp (your connector github is used instead)");
  // Not loaded, and unreadable, as the desktop says.
  expect(text).toContain("Wiki · .mcp.json");
  expect(text).toContain("Not loaded: this project is not trusted");
  expect(text).toContain(".mcp.json is not valid JSON");
  // Read only: a server's row does nothing and the page offers no edit of it.
  const before = documentOf(ctx).version;
  await selectRow(ctx, "lint ");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).input).toBeNull();
  expect(sectionState(ctx).confirm).toBeNull();
  expect(documentOf(ctx).version).toBe(before);
});

// --- Configuring connectors --------------------------------------------------------

step("the MCP connectors can be added, edited, turned off and removed", async (ctx: World) => {
  sealing(ctx);
  mc(ctx).on("mcpConnectors.projectConfigs", () => ({ projects: [] }));
  await openPage(ctx);
  expect(words(pageText(ctx))).toContain("No connectors yet");

  // Added: a name and what it runs.
  await chooseAndFill(ctx, "Add connector", "github");
  await fillField(ctx, "github-mcp");
  expect(connectorsOf(ctx)).toMatchObject([
    { name: "github", transport: "stdio", command: "github-mcp", enabled: true },
  ]);
  const id = connectorsOf(ctx)[0].id;
  expect(words(pageText(ctx))).toContain("github");
  // `hal-c2` is HAL-C2's own server, and the name is taken: nothing is saved.
  await pressKey(ctx, "Escape");
  await settle(ctx);
  await chooseAndFill(ctx, "Add connector", "hal-c2");
  expect(connectorsOf(ctx)).toHaveLength(1);
  await chooseRow(ctx, "github");

  // Edited: its command, its arguments (one with a space stays one), a secret variable.
  await chooseAndFill(ctx, "Command", "gh-mcp");
  await chooseAndFill(ctx, "Arguments", '--root "/home/me/My Projects"');
  expect(connectorsOf(ctx)[0]).toMatchObject({
    command: "gh-mcp",
    args: ["--root", "/home/me/My Projects"],
  });
  await chooseAndFill(ctx, "Add variable", "TOKEN");
  expect(connectorsOf(ctx)[0].env).toEqual([{ name: "TOKEN", value: "" }]);
  await chooseRow(ctx, "TOKEN is a secret");
  expect(connectorsOf(ctx)[0].env[0]).toMatchObject({ name: "TOKEN", sensitive: true });
  await chooseAndFill(ctx, "Variable TOKEN", TOKEN);
  // The MC keeps the token; the document and the page say only that it is set.
  expect(connectorsOf(ctx)[0].env).toEqual([
    { name: "TOKEN", value: "", sensitive: true, valueRedacted: true },
  ]);
  expect(ctx.secrets!.get(`${id}/TOKEN`)).toBe(TOKEN);
  expect(words(pageText(ctx))).toContain("Variable TOKEN Secret · set");
  expect(JSON.stringify(documentOf(ctx).settings)).not.toContain(TOKEN);
  expect(pageText(ctx)).not.toContain(TOKEN);
  // A secret left blank stays as it is.
  await chooseAndFill(ctx, "Variable TOKEN", "");
  expect(ctx.secrets!.get(`${id}/TOKEN`)).toBe(TOKEN);

  // Turned off, and on again.
  await chooseRow(ctx, "Enabled");
  expect(connectorsOf(ctx)[0].enabled).toBe(false);
  expect(words(pageText(ctx))).toContain("Enabled Off");
  await chooseRow(ctx, "Enabled");
  expect(connectorsOf(ctx)[0].enabled).toBe(true);
  await chooseRow(ctx, "Enabled");

  // The way out of the page lists it as off.
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(words(pageText(ctx))).toContain("github Off · gh-mcp");

  // Removed, once confirmed.
  await chooseRow(ctx, "github");
  await chooseRow(ctx, "Remove connector");
  expect(sectionState(ctx).confirm?.lines.join(" ")).toContain("Remove the connector github?");
  await pressKey(ctx, "n");
  await settle(ctx);
  expect(connectorsOf(ctx)).toHaveLength(1);
  await chooseRow(ctx, "Remove connector");
  await pressKey(ctx, "y");
  await settle(ctx);
  expect(connectorsOf(ctx)).toEqual([]);
  expect(ctx.secrets!.has(`${id}/TOKEN`)).toBe(false);
  expect(words(pageText(ctx))).toContain("No connectors yet");

  // An http(s) address makes an HTTP connector: a URL and headers, no command.
  await chooseAndFill(ctx, "Add connector", "docs");
  await fillField(ctx, "https://mcp.example.test/v1");
  expect(connectorsOf(ctx)).toMatchObject([
    { name: "docs", transport: "http", url: "https://mcp.example.test/v1", headers: [] },
  ]);
  expect(connectorsOf(ctx)[0].command).toBeUndefined();
  const httpId = connectorsOf(ctx)[0].id;
  // The URL must stay an http(s) address; one that is not is refused and nothing is saved.
  await chooseAndFill(ctx, "URL", "ftp://mcp.example.test");
  expect(connectorsOf(ctx)[0].url).toBe("https://mcp.example.test/v1");
  await chooseAndFill(ctx, "URL", "http://mcp.example.test/v2");
  expect(connectorsOf(ctx)[0].url).toBe("http://mcp.example.test/v2");
  // A header is an entry like a variable, and a secret one is sealed the same way.
  await chooseAndFill(ctx, "Add header", "Authorization");
  await chooseRow(ctx, "Authorization is a secret");
  await chooseAndFill(ctx, "Header Authorization", TOKEN);
  expect(connectorsOf(ctx)[0].headers).toEqual([
    { name: "Authorization", value: "", sensitive: true, valueRedacted: true },
  ]);
  expect(ctx.secrets!.get(`${httpId}/Authorization`)).toBe(TOKEN);
  expect(words(pageText(ctx))).toContain("Header Authorization Secret · set");
  expect(JSON.stringify(documentOf(ctx).settings)).not.toContain(TOKEN);
  expect(pageText(ctx)).not.toContain(TOKEN);
});
