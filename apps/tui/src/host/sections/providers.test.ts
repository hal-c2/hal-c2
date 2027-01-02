import { describe, expect, it } from "bun:test";

import { fakeClient } from "../../../features/support/fakeClient.ts";
import type { TuiClient } from "../../connection.ts";
import { createHost } from "../host.ts";
import type { TuiSettingsSectionState } from "../settingsSections.ts";
import { manifestFields } from "./providers.ts";

describe("providers settings", () => {
  it("orders the manifest's fields and leaves hidden ones out", () => {
    const fields = manifestFields({
      instanceSettings: [
        { key: "b", type: "secret", order: 1 },
        { key: "a", label: "A", order: 0 },
        { key: "h", hidden: true },
        { key: "c" },
      ],
    });
    expect(fields.map((field) => [field.key, field.kind])).toEqual([
      ["a", "text"],
      ["b", "secret"],
      ["c", "text"],
    ]);
  });

  it("keeps to the machines the latest read found, whichever answers last", async () => {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
    const studio = { id: "env-studio", label: "Studio", addresses: [], connected: true };
    fake.cluster.members = [studio];
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const words = () => (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join();
    fake.connect();
    host.dispatch("section.open", { id: "providers" });
    await host.settled();

    // Studio leaves while a read that still saw it is out.
    const asked = Promise.withResolvers<void>();
    const late = Promise.withResolvers<Awaited<ReturnType<typeof fake.client.clusterStatus>>>();
    const before = await fake.client.clusterStatus();
    const now = fake.override("clusterStatus", () => {
      asked.resolve();
      return late.promise;
    });
    host.dispatch("section.close");
    host.dispatch("section.open", { id: "providers" });
    await asked.promise;
    host.dispatch("section.close");
    fake.override("clusterStatus", now);
    fake.cluster.members = [{ ...studio, connected: false }];
    host.dispatch("section.open", { id: "providers" });
    while (!words().includes("Studio is offline.")) await Promise.resolve();
    const followed: Array<string | undefined> = [];
    const follow: TuiClient["subscribeProviders"] = fake.override(
      "subscribeProviders",
      (listener, environmentId) => {
        followed.push(environmentId);
        return follow!(listener, environmentId);
      },
    );
    late.resolve(before);
    await host.settled();
    expect(followed).toEqual([]);
    expect(words()).toContain("Studio is offline.");
    host.destroy();
  });

  it("saves a typed value under the instance's config, keeping other settings", async () => {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [
          {
            instanceId: "grok",
            driver: "grok",
            displayName: "Grok",
            enabled: true,
            instanceSettings: [{ key: "binaryPath", label: "Grok binary", type: "text" }],
          },
        ],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    const document = { settings: { theme: "dark" } as Record<string, unknown>, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    fake.connect();
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    host.dispatch("section.activate", { id: "field-binaryPath" });
    await host.settled();
    host.dispatch("section.input.submit", { text: "/opt/grok" });
    await host.settled();
    expect(document.settings).toEqual({
      theme: "dark",
      providerInstances: { grok: { driver: "grok", config: { binaryPath: "/opt/grok" } } },
    });
    expect(page().lines.join("\n")).toContain("/opt/grok");
    host.destroy();
  });

  it("names the CLI a provider runs, and why another was skipped", async () => {
    const codex = (binary: object) =>
      fakeClient({
        getServerConfig: (async () => ({
          settings: {},
          providers: [
            { instanceId: "codex", driver: "codex", displayName: "Codex", enabled: true, binary },
          ],
          environment: { environmentId: "here", label: "Here", capabilities: {} },
        })) as never,
      });
    const shown = async (binary: object) => {
      const fake = codex(binary);
      fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
      const host = createHost({
        client: fake.client,
        size: { columns: 200, rows: 40 },
        log: () => {},
      });
      fake.connect();
      host.dispatch("section.open", { id: "providers" });
      await host.settled();
      host.dispatch("section.activate", { id: "provider-codex" });
      await host.settled();
      const { lines } = host.state.get("settingsSection") as TuiSettingsSectionState;
      host.destroy();
      return lines.join("\n");
    };
    const skipped = "/opt/homebrew/bin/codex: Missing optional dependency. Using mise codex 1.0.0.";
    const both = await shown({ path: "/mise/bin/codex", skipped });
    expect(both).toContain("Runs /mise/bin/codex");
    expect(both).toContain(skipped);
    expect(await shown({ path: "/usr/bin/codex" })).toContain("Runs /usr/bin/codex");
  });

  /** A host on a fake MC whose one provider is grok, with `fields`, and the settings document it writes. */
  function grokHost(settings: Record<string, unknown>, fields: unknown[], capabilities = {}) {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [
          {
            instanceId: "grok",
            driver: "grok",
            displayName: "Grok",
            enabled: true,
            instanceSettings: fields,
          },
        ],
        environment: { environmentId: "here", label: "Here", capabilities },
      })) as never,
    });
    const document = { settings, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    return { host, document, fake };
  }

  /** Two Codex instances, neither signed in, whose sign-ins the test counts. */
  function codexHost() {
    const codex = (instanceId: string) => ({
      instanceId,
      driver: "codex",
      displayName: instanceId,
      enabled: true,
      auth: { status: "unauthenticated" },
      models: [],
    });
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [codex("codex"), codex("codex-work")],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    const document = { settings: {} as Record<string, unknown>, version: 1 };
    fake.settings.on("hal-c2.readSettings", () => ({ ...document }));
    fake.settings.on("hal-c2.writeSettings", (payload) => {
      document.settings = payload.settings;
      document.version += 1;
      return { version: document.version };
    });
    fake.settings.on("provider.auth.start", () => ({}));
    let signIns = 0;
    fake.settings.providerAuth = () => {
      signIns += 1;
      return () => {};
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 120, rows: 40 },
      log: () => {},
    });
    fake.connect();
    const page = () =>
      (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join("\n");
    // Starts connecting `codex`, and leaves for `codex-work` while its save is in flight.
    const connectThenLeave = async (error?: Error) => {
      host.dispatch("section.open", { id: "providers" });
      await host.settled();
      host.dispatch("section.activate", { id: "provider-codex" });
      await host.settled();
      const save = fake.settings.hold("hal-c2.writeSettings");
      host.dispatch("section.activate", { id: "connect-chatgpt" });
      await save.arrived;
      host.dispatch("section.back", {});
      host.dispatch("section.activate", { id: "provider-codex-work" });
      save.release(error);
      await host.settled();
    };
    return { host, fake, page, document, connectThenLeave, signIns: () => signIns };
  }

  it("starts no sign-in whose save lands after the page left the provider", async () => {
    const { host, fake, connectThenLeave, signIns } = codexHost();
    await connectThenLeave();
    expect(fake.settings.callsTo("provider.auth.start")).toHaveLength(0);
    expect(signIns()).toBe(0);
    host.destroy();
  });

  it("shows a sign-in's failure only on the provider it started on", async () => {
    const { host, page, connectThenLeave } = codexHost();
    await connectThenLeave(new Error("The settings could not be saved."));
    expect(page()).toContain("codex-work");
    expect(page()).not.toContain("could not be saved");
    host.destroy();
  });

  /** Opens `codex`'s page; a sign-in subscribes through `streams`, whose states a test pushes. */
  async function openCodex() {
    const world = codexHost();
    const streams: Array<{ push: (state: Record<string, unknown>) => void; open: () => boolean }> =
      [];
    world.fake.settings.providerAuth = (_id, onState) => {
      let open = true;
      streams.push({ push: (state) => open && onState(state as never), open: () => open });
      return () => {
        open = false;
      };
    };
    world.host.dispatch("section.open", { id: "providers" });
    await world.host.settled();
    world.host.dispatch("section.activate", { id: "provider-codex" });
    await world.host.settled();
    const waiting = {
      instanceId: "codex",
      phase: "waiting",
      flowId: "flow-1",
      authorizationUrl: "https://auth.example/x",
      interaction: {
        type: "browser",
        id: "flow-1",
        url: "https://auth.example/x",
        requiresConsent: false,
        acceptsCallback: true,
      },
    };
    return { ...world, streams, waiting };
  }

  it("names Cursor, not OpenAI, in a Cursor sign-in's link", async () => {
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [
          {
            instanceId: "cursor",
            driver: "cursor",
            displayName: "Cursor",
            enabled: true,
            auth: { status: "unauthenticated" },
            models: [],
          },
        ],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
    fake.settings.on("provider.auth.start", () => ({}));
    let push: (state: Record<string, unknown>) => void = () => {};
    fake.settings.providerAuth = (_id, onState) => {
      push = (state) => onState(state as never);
      return () => {};
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 160, rows: 40 },
      log: () => {},
    });
    fake.connect();
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-cursor" });
    await host.settled();
    host.dispatch("section.activate", { id: "connect-cursor" });
    await host.settled();
    push({
      instanceId: "cursor",
      phase: "waiting",
      flowId: "flow-1",
      authorizationUrl: "https://cursor.example/login",
    });
    await host.settled();
    const page = (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join(" ");
    expect(page.replace(/\s+/g, " ")).toContain(
      "Open https://cursor.example/login to sign in with Cursor.",
    );
    expect(page).not.toContain("OpenAI");
    // An address that is not the web's is refused, and nothing on the page offers it.
    for (const authorizationUrl of [
      "javascript:alert(1)",
      " file:///etc/passwd",
      "vscode://x",
      "https://cursor.example/login\nOpen_https://evil.example",
      "https://cursor.example/\u202egnol",
      "https://cursor.example/\u001b]8;;x",
    ]) {
      push({ instanceId: "cursor", phase: "waiting", flowId: "flow-1", authorizationUrl });
      await host.settled();
      const refused = (host.state.get("settingsSection") as TuiSettingsSectionState).lines.join(
        " ",
      );
      expect(refused.replace(/\s+/g, " ")).toContain("is not a web address");
      expect(refused).not.toContain(authorizationUrl.trim());
    }
    host.destroy();
  });

  /** The page of `driver`'s one instance, signed out, whose sign-in's states a test pushes. */
  async function openAccount(driver: string, auth: Record<string, unknown> = {}) {
    const entry = {
      instanceId: driver,
      driver,
      displayName: driver,
      enabled: true,
      installed: true,
      auth: { status: "unauthenticated", ...auth },
      models: [],
    };
    const fake = fakeClient({
      getServerConfig: (async () => ({
        settings: {},
        providers: [entry],
        environment: { environmentId: "here", label: "Here", capabilities: {} },
      })) as never,
    });
    fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
    fake.settings.on("hal-c2.writeSettings", () => ({ version: 2 }));
    for (const what of ["start", "cancel", "complete"])
      fake.settings.on(`provider.auth.${what}`, () => ({}));
    let told: (state: Record<string, unknown>) => void = () => {};
    fake.settings.providerAuth = (_id, onState) => {
      told = (state) => onState(state as never);
      return () => {};
    };
    const host = createHost({
      client: fake.client,
      size: { columns: 160, rows: 50 },
      log: () => {},
    });
    const section = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    const press = async (id: string) => {
      host.dispatch("section.activate", { id });
      await host.settled();
    };
    fake.connect();
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    await press(`provider-${driver}`);
    return {
      fake,
      host,
      press,
      entry,
      page: () => section().lines.join(" ").replace(/\s+/g, " "),
      offered: () =>
        section().rows.flatMap(({ id }) => (/sign|connect|paste/.test(id) ? [id] : [])),
      push: async (state: Record<string, unknown>) => {
        told(state);
        await host.settled();
      },
    };
  }

  const RUNNING = { flowId: "flow-1", interaction: null };
  const BROWSER = {
    ...RUNNING,
    authorizationUrl: "https://accounts.google.com/x",
    interaction: { type: "browser", acceptsCallback: true },
  };

  // Review of #4466: Cancel was offered only while the browser was out, and never for an API key.
  const ACCESS = [
    {
      way: "a Google account",
      auth: {},
      start: "Sign in to Antigravity",
      cancel: "Cancel the sign-in",
      phases: [
        { phase: "starting", ...RUNNING },
        { phase: "waiting", ...BROWSER },
        { phase: "verifying", ...RUNNING },
      ],
    },
    {
      way: "an API key",
      auth: { type: "gemini-api-key", label: "Gemini API key" },
      start: "Connect with Gemini API key",
      cancel: "Cancel",
      phases: [
        { phase: "starting", ...RUNNING },
        { phase: "verifying", ...RUNNING },
      ],
    },
  ];
  for (const { way, auth, start, cancel, phases } of ACCESS) {
    it(`can cancel an Antigravity sign-in with ${way} at each step of it`, async () => {
      const { fake, host, press, entry, page, offered, push } = await openAccount(
        "antigravity",
        auth,
      );
      const cancels = () => fake.settings.callsTo("provider.auth.cancel");
      for (const ending of ["cancelled", "failed"]) {
        expect(offered()).toEqual(["connect-antigravity"]);
        expect(page()).toContain(start);
        await press("connect-antigravity");
        for (const state of phases) {
          await push(state);
          const paste = state.phase === "waiting" ? ["paste-callback"] : [];
          expect([state.phase, offered()]).toEqual([state.phase, ["cancel-sign-in", ...paste]]);
          expect(page()).toContain(cancel);
          if (cancel === "Cancel") expect(page()).not.toMatch(/sign[ -]in/i);
          const before = cancels().length;
          await press("cancel-sign-in");
          expect(
            cancels()
              .slice(before)
              .map(({ payload }) => payload),
          ).toEqual([{ instanceId: "antigravity", flowId: "flow-1" }]);
        }
        // The MC keeps the id of a flow that is over.
        await push({ phase: ending, ...RUNNING, message: "Over." });
      }

      // Signed in: the way out takes its place.
      Object.assign(entry, { auth: { ...auth, status: "authenticated" } });
      await push({ phase: "succeeded", ...RUNNING, message: "Done." });
      expect(offered()).toEqual(["sign-out"]);
      host.destroy();
    });
  }

  it("shows an Antigravity sign-in's link, and no way to cancel another client's", async () => {
    const { host, press, page, offered, push } = await openAccount("antigravity");
    await press("connect-antigravity");
    await push({ phase: "waiting", ...BROWSER });
    expect(page()).toContain("Open https://accounts.google.com/x to sign in with Google.");
    await push({ phase: "starting", flowId: null, message: "In progress in another client." });
    expect(offered()).toEqual(["connect-antigravity"]);
    host.destroy();
  });

  for (const [driver, connect, pastes] of [
    ["codex", "connect-chatgpt", ["paste-callback"]],
    ["cursor", "connect-cursor", []],
  ] as const) {
    it(`keeps ${driver}'s rows as they are while it signs in, but to paste an address`, async () => {
      const { host, press, offered, push } = await openAccount(driver);
      await press(connect);
      for (const phase of ["starting", "waiting", "verifying", "cancelled"]) {
        await push({ phase, ...(phase === "waiting" ? BROWSER : RUNNING) });
        expect([phase, offered()]).toEqual([
          phase,
          [connect, ...(phase === "waiting" ? pastes : [])],
        ]);
      }
      host.destroy();
    });
  }

  it("lets only the latest Connect press's sign-in report", async () => {
    const { host, fake, streams } = await openCodex();
    const save = fake.settings.hold("hal-c2.writeSettings");
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await save.arrived;
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    save.release();
    await host.settled();
    expect(streams.filter((stream) => stream.open())).toHaveLength(1);
    host.destroy();
  });

  it("shows the account, not Connect, once the sign-in succeeds", async () => {
    const { host, fake, page, streams, waiting } = await openCodex();
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    expect(page()).toContain("Connect ChatGPT");
    const signedIn = {
      instanceId: "codex",
      driver: "codex",
      displayName: "codex",
      enabled: true,
      auth: { status: "authenticated", type: "chatgpt", email: "a@b.c" },
      models: [],
    };
    fake.settings.on("hal-c2.readSettings", () => ({ settings: {}, version: 1 }));
    fake.override("getServerConfig", (async () => ({
      settings: {},
      providers: [signedIn],
      environment: { environmentId: "here", label: "Here", capabilities: {} },
    })) as never);
    streams[0]!.push(waiting);
    streams[0]!.push({ instanceId: "codex", phase: "succeeded", flowId: null, message: "Done." });
    await host.settled();
    expect(page()).toContain("Account");
    expect(page()).not.toContain("Connect ChatGPT");
    host.destroy();
  });

  it("cancels the running sign-in before saving the Codex CLI's login", async () => {
    const { host, fake, document, streams, waiting } = await openCodex();
    fake.settings.on("provider.auth.cancel", () => ({}));
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    streams[0]!.push(waiting);
    await host.settled();
    host.dispatch("section.activate", { id: "use-codex-cli" });
    await host.settled();
    const methods = fake.settings.calls.map((call: { method: string }) => call.method);
    expect(fake.settings.callsTo("provider.auth.cancel")[0]!.payload).toEqual({
      instanceId: "codex",
      flowId: "flow-1",
    });
    expect(streams[0]!.open()).toBe(false);
    expect(methods.lastIndexOf("provider.auth.cancel")).toBeLessThan(
      methods.lastIndexOf("hal-c2.writeSettings"),
    );
    expect(JSON.stringify(document.settings)).toContain('"existing"');
    host.destroy();
  });

  it("cancels a sign-in still starting before saving the Codex CLI's login", async () => {
    const { host, fake, document } = await openCodex();
    // A first press saved the managed mode, so the CLI's login is offered while the next starts.
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    fake.settings.on("provider.auth.start", () => ({ instanceId: "codex", flowId: "flow-2" }));
    fake.settings.on("provider.auth.cancel", () => ({}));
    const start = fake.settings.hold("provider.auth.start");
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await start.arrived;
    // The stream has said nothing yet, so only the start's reply names the sign-in.
    host.dispatch("section.activate", { id: "use-codex-cli" });
    start.release();
    await host.settled();
    expect(fake.settings.callsTo("provider.auth.cancel")[0]?.payload).toEqual({
      instanceId: "codex",
      flowId: "flow-2",
    });
    expect(JSON.stringify(document.settings)).toContain('"existing"');
    host.destroy();
  });

  it("keeps the ChatGPT login when its sign-in cannot be cancelled", async () => {
    const { host, fake, document, streams, waiting } = await openCodex();
    fake.settings.on("provider.auth.cancel", () => {
      throw new Error("The MC is busy.");
    });
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    streams[0]!.push(waiting);
    await host.settled();
    host.dispatch("section.activate", { id: "use-codex-cli" });
    await host.settled();
    expect(fake.settings.callsTo("provider.auth.cancel")).toHaveLength(1);
    expect(JSON.stringify(document.settings)).not.toContain('"existing"');
    host.destroy();
  });

  it("keeps the account when the sign-in finished before the switch to the CLI's login", async () => {
    const { host, fake, document, streams, waiting } = await openCodex();
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    streams[0]!.push(waiting);
    await host.settled();
    fake.override("getServerConfig", (async () => ({
      settings: {},
      providers: [{ instanceId: "codex", driver: "codex", auth: { status: "authenticated" } }],
      environment: { environmentId: "here", label: "Here", capabilities: {} },
    })) as never);
    host.dispatch("section.activate", { id: "use-codex-cli" });
    await host.settled();
    expect(JSON.stringify(document.settings)).not.toContain('"existing"');
    host.destroy();
  });

  it("completes the sign-in from a pasted address", async () => {
    const { host, fake, streams, waiting } = await openCodex();
    fake.settings.on("provider.auth.complete", () => ({}));
    host.dispatch("section.activate", { id: "connect-chatgpt" });
    await host.settled();
    streams[0]!.push(waiting);
    await host.settled();
    host.dispatch("section.activate", { id: "paste-callback" });
    host.dispatch("section.input.submit", { text: " http://localhost:1455/auth/callback?code=1 " });
    await host.settled();
    expect(fake.settings.callsTo("provider.auth.complete")[0]!.payload).toEqual({
      instanceId: "codex",
      flowId: "flow-1",
      callbackUrl: "http://localhost:1455/auth/callback?code=1",
    });
    host.destroy();
  });

  it("turns off a built-in still held in providers.<driver>, carrying its settings over", async () => {
    const { host, document } = grokHost(
      { providers: { grok: { enabled: true, binaryPath: "/usr/bin/grok" } } },
      [{ key: "binaryPath", type: "text" }],
    );
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    // The form reads the old slot until the instance has its own entry.
    const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
    expect(page().lines.join("\n")).toContain("/usr/bin/grok");
    host.dispatch("section.activate", { id: "enabled" });
    await host.settled();
    expect(document.settings.providerInstances).toEqual({
      grok: { driver: "grok", enabled: false, config: { binaryPath: "/usr/bin/grok" } },
    });
    host.destroy();
  });

  it("clears a number field kept when empty by removing it", async () => {
    const { host, document } = grokHost(
      { providerInstances: { grok: { driver: "grok", config: { timeout: 30 } } } },
      [{ key: "timeout", type: "number", clearWhenEmpty: "persist" }],
    );
    host.dispatch("section.open", { id: "providers" });
    await host.settled();
    host.dispatch("section.activate", { id: "provider-grok" });
    await host.settled();
    host.dispatch("section.activate", { id: "field-timeout" });
    await host.settled();
    host.dispatch("section.input.submit", { text: "" });
    await host.settled();
    expect(document.settings.providerInstances).toEqual({ grok: { driver: "grok" } });
    host.destroy();
  });

  describe("a setting kept as a secret", () => {
    const FIELDS = [
      { key: "apiKey", label: "API key", type: "secret", clearWhenEmpty: "persist" },
      { key: "binaryPath", label: "Binary path", type: "text" },
    ];
    // What the MC sends in place of a stored secret, and a reference to one it reads elsewhere.
    const STORED = "••••••";
    const REFERENCE = { provider: "work", reference: "op://vault/item/field" };
    const ways = [
      { way: "typed on the form", apiKey: STORED, secretReferences: false },
      { way: "typed on its own page", apiKey: STORED, secretReferences: true },
      { way: "read from a secret provider", apiKey: REFERENCE, secretReferences: true },
    ];

    async function openGrok(settings: Record<string, unknown>, secretReferences: boolean) {
      const { host, document, fake } = grokHost(settings, FIELDS, { secretReferences });
      const act = async (action: string, args: object = {}) => {
        host.dispatch(action, args);
        await host.settled();
      };
      const page = () => host.state.get("settingsSection") as TuiSettingsSectionState;
      const rows = () => page().rows.map((row) => row.id);
      await act("section.open", { id: "providers" });
      await act("section.activate", { id: "provider-grok" });
      return { host, document, fake, act, page, rows };
    }

    const held = (apiKey: unknown) => ({
      secretProviders: { work: { kind: "one_password", label: "Work", config: {} } },
      providerInstances: { grok: { driver: "grok", config: { apiKey, binaryPath: "/bin/grok" } } },
    });

    for (const { way, apiKey, secretReferences } of ways) {
      it.each(["", "  "])(`keeps its value when "%s" is entered over it (${way})`, async (text) => {
        const { host, document, act } = await openGrok(held(apiKey), secretReferences);
        await act("section.activate", { id: "field-apiKey" });
        if (secretReferences) await act("section.activate", { id: "source-typed" });
        await act("section.input.submit", { text });
        expect(document).toEqual({ settings: held(apiKey), version: 1 });
        expect(JSON.stringify(host.state.get("status"))).toContain("API key was not changed.");
        host.destroy();
      });

      it(`is removed once the user agrees (${way})`, async () => {
        const { host, document, act, page, rows } = await openGrok(held(apiKey), secretReferences);
        const remove = async () => {
          if (secretReferences) await act("section.activate", { id: "field-apiKey" });
          await act("section.activate", { id: "remove-field-apiKey" });
        };
        await remove();
        expect(page().confirm?.lines.join(" ")).toContain("Remove API key?");
        await act("section.confirm.no");
        expect(document.version).toBe(1);
        if (secretReferences) await act("section.back");
        await remove();
        await act("section.confirm.yes");
        expect(document.settings.providerInstances).toEqual({
          grok: { driver: "grok", config: { binaryPath: "/bin/grok" } },
        });
        // Back on the form, which has nothing left to remove.
        expect(page().selectedId).toBe("field-apiKey");
        expect(page().rows.find((row) => row.id === "field-apiKey")?.text).toContain("not set");
        expect(rows()).not.toContain("remove-field-apiKey");
        host.destroy();
      });
    }

    it("is removed from a built-in's old slot too, which the MC falls back to", async () => {
      const { host, document, act } = await openGrok(
        {
          providers: { grok: { apiKey: STORED, enabled: true }, codex: { enabled: true } },
          providerInstances: { grok: { driver: "grok", config: { apiKey: STORED } } },
        },
        false,
      );
      await act("section.activate", { id: "remove-field-apiKey" });
      await act("section.confirm.yes");
      expect(document.settings).toEqual({
        providers: { grok: { enabled: true }, codex: { enabled: true } },
        providerInstances: { grok: { driver: "grok" } },
      });
      host.destroy();
    });

    // The MC falls back to the slot where the instance has none of its own, or a blank one.
    for (const own of [{}, { config: { apiKey: " " } }]) {
      for (const { way, apiKey, secretReferences } of ways) {
        it(`is shown and removed from an old slot under ${JSON.stringify(own)} (${way})`, async () => {
          const { host, document, act, page } = await openGrok(
            {
              providers: { grok: { apiKey } },
              providerInstances: { grok: { driver: "grok", ...own } },
            },
            secretReferences,
          );
          const shown = () => page().rows.find((row) => row.id === "field-apiKey")?.text;
          expect(shown()).toContain(apiKey === REFERENCE ? REFERENCE.reference : "set");
          expect(shown()).not.toContain("not set");
          if (secretReferences) await act("section.activate", { id: "field-apiKey" });
          await act("section.activate", { id: "remove-field-apiKey" });
          await act("section.confirm.yes");
          expect(document.settings).toEqual({
            providers: { grok: {} },
            providerInstances: { grok: { driver: "grok" } },
          });
          expect(shown()).toContain("not set");
          host.destroy();
        });
      }
    }

    it("a change that saved still shows when reading the settings back fails", async () => {
      const { host, document, fake, act, page } = await openGrok(held(STORED), false);
      const readBack = fake.settings.hold("hal-c2.writeSettings");
      await Promise.all([
        act("section.activate", { id: "add-variable" })
          .then(() => act("section.input.submit", { text: "ENDPOINT" }))
          .then(() => act("section.input.submit", { text: "https://example.test" })),
        readBack.arrived.then(() => {
          fake.override("getServerConfig", async () => {
            throw new Error("connection lost");
          });
          readBack.release();
        }),
      ]);
      const row = page().rows.find((each) => each.id === "env-ENDPOINT")?.text;
      expect(row).toContain("https://example.test");
      expect(row).not.toContain("saving");
      expect(page().lines.join("\n")).toContain("connection lost");
      expect(fake.settings.callsTo("hal-c2.writeSettings")).toHaveLength(1);
      expect(document.version).toBe(2);
      host.destroy();
    });

    it("resetting the provider forgets a secret that failed to save", async () => {
      const { host, fake, act, page, rows } = await openGrok(held(STORED), false);
      const failing = fake.settings.hold("hal-c2.writeSettings");
      await Promise.all([
        act("section.activate", { id: "add-secret-variable" })
          .then(() => act("section.input.submit", { text: "TOKEN" }))
          .then(() => act("section.input.submit", { text: "s3cret" })),
        failing.arrived.then(() => failing.release(new Error("disk full"))),
      ]);
      expect(page().rows.find((row) => row.id === "env-TOKEN")?.text).toContain("disk full");
      await act("section.activate", { id: "remove-instance" });
      await act("section.confirm.yes");
      expect(rows()).not.toContain("env-TOKEN");
      host.destroy();
    });

    it("still clears a setting that is no secret when it is emptied", async () => {
      const { host, document, act } = await openGrok(held(STORED), false);
      await act("section.activate", { id: "field-binaryPath" });
      await act("section.input.submit", { text: "" });
      expect(document.settings.providerInstances).toEqual({
        grok: { driver: "grok", config: { apiKey: STORED } },
      });
      host.destroy();
    });
  });
});
