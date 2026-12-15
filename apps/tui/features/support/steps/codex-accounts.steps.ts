// Steps for providers/codex.feature's ChatGPT account scenarios on the terminal:
// a Codex instance's page in Settings → Providers connects a ChatGPT account
// (`provider.auth.*`), hides its email until asked, and switches a signed-out
// managed instance to the Codex CLI's own login (`setupMode` "existing").
import type { ProviderAuthState } from "@hal-c2/contracts";
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  documentOf,
  fixture,
  mc,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

const EMAIL = "ada@example.com";
const FIRST_CONNECTION =
  "Signed in with ChatGPT. Using Codex counts against your ChatGPT plan's usage limits.";

interface AccountWorld extends SettingsWorld {
  codexAuth?: { state: ProviderAuthState; watchers: Set<(state: ProviderAuthState) => void> };
}

/** The `provider.auth` state the MC pushes for the "codex" instance. */
const authState = (
  phase: ProviderAuthState["phase"],
  email: string | null,
  extra: Partial<ProviderAuthState> = {},
): ProviderAuthState =>
  ({
    instanceId: "codex",
    phase,
    methods: [
      {
        id: "chatgpt",
        name: "Sign in with ChatGPT",
        type: "agent",
        ...(email ? { accountEmail: email } : {}),
      },
    ],
    ...extra,
  }) as unknown as ProviderAuthState;

/** A Codex the MC lists, signed in or not, its email apart from every shown text. */
function codexProvider(ctx: AccountWorld, signedIn: boolean, email: string | null) {
  fixture(ctx).local.providers = [
    {
      instanceId: "codex",
      driver: "codex",
      displayName: "Codex",
      enabled: true,
      status: signedIn ? "ready" : "error",
      auth: {
        status: signedIn ? "authenticated" : "unauthenticated",
        ...(signedIn ? { label: "ChatGPT" } : {}),
        ...(signedIn && email ? { email } : {}),
      },
      instanceSettings: [],
    },
  ];
}

/** The MC follows `provider.auth.subscribe` for the instance, starting from `state`. */
function followAuth(ctx: AccountWorld, state: ProviderAuthState) {
  const watchers = new Set<(state: ProviderAuthState) => void>();
  ctx.codexAuth = { state, watchers };
  mc(ctx).providerAuth = (instanceId, onState, onError) => {
    if (instanceId !== "codex") {
      onError?.("This provider does not sign in here.");
      return () => {};
    }
    watchers.add(onState);
    onState(ctx.codexAuth!.state);
    return () => watchers.delete(onState);
  };
}

function emitAuth(ctx: AccountWorld, state: ProviderAuthState) {
  ctx.codexAuth!.state = state;
  for (const watcher of ctx.codexAuth!.watchers) watcher(state);
}

const setupMode = (ctx: AccountWorld, mode: string) => {
  documentOf(ctx).settings = { providers: { codex: { setupMode: mode } } };
};

async function openCodex(ctx: AccountWorld) {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, "Codex");
}

const instanceConfig = (ctx: AccountWorld) =>
  documentOf(ctx).settings.providerInstances?.codex?.config ?? {};

// --- A signed-out managed Codex switches to the CLI's own login (#23160)

step("a Codex instance whose ChatGPT account was connected through HAL-C2", (ctx: AccountWorld) => {
  setupMode(ctx, "managed");
  codexProvider(ctx, true, EMAIL);
  followAuth(ctx, authState("idle", EMAIL));
});

step("its account is remembered but no longer signed in", (ctx: AccountWorld) => {
  codexProvider(ctx, false, null);
});

step(
  "the user chooses to use the existing Codex CLI in its provider settings",
  async (ctx: AccountWorld) => {
    await openCodex(ctx);
    const text = pageText(ctx);
    expect(text).toContain("signed out");
    expect(text).toContain("Reconnect ChatGPT");
    await chooseRow(ctx, "Use the Codex CLI's own login");
  },
);

step("the instance uses the Codex CLI's own login from then on", async (ctx: AccountWorld) => {
  await paneWords(ctx);
  expect(instanceConfig(ctx).setupMode).toBe("existing");
  // The page no longer follows HAL-C2's sign-in: it offers to connect one again.
  expect(ctx.codexAuth!.watchers.size).toBe(0);
  const text = pageText(ctx);
  expect(text).toContain("Connect ChatGPT");
  expect(text).not.toContain("Use the Codex CLI's own login");
});

// --- The email stays hidden until asked for

step("Codex is connected with a ChatGPT account", (ctx: AccountWorld) => {
  setupMode(ctx, "managed");
  codexProvider(ctx, true, EMAIL);
  followAuth(ctx, authState("idle", EMAIL));
});

step("the account's email is not shown", async (ctx: AccountWorld) => {
  await openCodex(ctx);
  const drawn = await paneWords(ctx);
  expect(pageText(ctx)).toContain("signed in");
  expect(pageText(ctx)).not.toContain(EMAIL);
  expect(drawn).not.toContain(EMAIL);
});

step("the user asks to show it", async (ctx: AccountWorld) => {
  await chooseRow(ctx, "Email");
});

step("the email is shown", async (ctx: AccountWorld) => {
  expect(await paneWords(ctx)).toContain(EMAIL);
});

// --- The first connection explains plan usage

step("the user has never connected a ChatGPT account", (ctx: AccountWorld) => {
  // The Codex CLI's own login until the user connects one through HAL-C2.
  setupMode(ctx, "existing");
  codexProvider(ctx, false, null);
  followAuth(ctx, authState("idle", null));
  mc(ctx).on("provider.auth.start", (payload) => {
    expect(payload.methodId).toBe("chatgpt");
    expect(instanceConfig(ctx).setupMode).toBe("managed");
    const waiting = authState("waiting", null, {
      flowId: "flow-1",
      interaction: {
        type: "browser",
        url: "https://auth.openai.com/oauth/authorize?state=flow-1",
        acceptsCallback: true,
      },
    } as Partial<ProviderAuthState>);
    emitAuth(ctx, waiting);
    return waiting;
  });
});

step("the user connects one", async (ctx: AccountWorld) => {
  await openCodex(ctx);
  await chooseRow(ctx, "Connect ChatGPT");
  expect(pageText(ctx)).toContain("https://auth.openai.com/oauth/authorize?state=flow-1");
  // The user finishes signing in in the browser.
  codexProvider(ctx, true, EMAIL);
  emitAuth(ctx, authState("succeeded", EMAIL, { flowId: "flow-1", message: FIRST_CONNECTION }));
});

step(
  "HAL-C2 explains that using Codex counts against the ChatGPT plan's usage",
  async (ctx: AccountWorld) => {
    expect(await paneWords(ctx)).toContain(
      "Using Codex counts against your ChatGPT plan's usage limits.",
    );
    expect(pageText(ctx)).toContain("signed in");
  },
);
