// providers/provider-setup.feature: a sign-in address that is not the web's. A terminal client
// opens nothing itself: it shows the address, which the terminal opens on a click and the user
// copies. Refusing one is therefore never putting it on screen or on the clipboard.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { settle, snapshot } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

const SCRIPT = "javascript:alert(document.cookie)";
const WEB = "https://auth.example/start";

/** The accounts a user signs in to from the Providers page, by their page and its button. */
const SIGN_INS = [
  { id: "codex", page: "Codex", button: "Connect ChatGPT", account: "OpenAI" },
  { id: "cursor", page: "Cursor", button: "Sign in to Cursor", account: "Cursor" },
] as const;

interface SignInWorld extends SettingsWorld {
  /** Sends a sign-in address on the instance's sign-in stream, as the MC does. */
  sendAddress?: (instanceId: string, address: string) => void;
}

const page = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");

step("an environment supplies a sign-in address with a script scheme", async (ctx: SignInWorld) => {
  fixture(ctx).local.providers = SIGN_INS.map(({ id, page: displayName }) => ({
    instanceId: id,
    driver: id,
    displayName,
    enabled: true,
    auth: { status: "unauthenticated" },
    models: [],
  }));
  const watchers = new Map<string, (state: never) => void>();
  mc(ctx).providerAuth = (instanceId, onState) => {
    watchers.set(instanceId, onState);
    return () => watchers.delete(instanceId);
  };
  ctx.sendAddress = (instanceId, authorizationUrl) => {
    const push = watchers.get(instanceId);
    expect(push, `nothing follows the sign-in of ${instanceId}`).toBeDefined();
    push!({ instanceId, phase: "waiting", flowId: "flow-1", authorizationUrl } as never);
  };
  mc(ctx).on("provider.auth.start", (input) => {
    ctx.sendAddress!((input as { instanceId: string }).instanceId, SCRIPT);
    return { flowId: "flow-1" };
  });
  await connected(ctx);
});

// Each account's sign-in is started in turn; the Then looks at both.
step("the user tries to open it", async (ctx: SignInWorld) => {
  await signIn(ctx, SIGN_INS[0]);
});

async function signIn(ctx: SignInWorld, { page: name, button }: (typeof SIGN_INS)[number]) {
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, name);
  await chooseRow(ctx, button);
  await settle(ctx);
}

step("the client refuses the address without executing it", async (ctx: SignInWorld) => {
  for (const account of SIGN_INS) {
    if (account !== SIGN_INS[0]) {
      ctx.host!.dispatch("section.close");
      await signIn(ctx, account);
    }
    expect(page(ctx)).toContain(
      `The sign-in address for ${account.account} is not a web address (HTTP or HTTPS)`,
    );
    expect(page(ctx)).not.toContain("javascript:");
    expect(await snapshot(ctx)).not.toContain("javascript:");
    expect(ctx.clipboard ?? []).toEqual([]);
    // The page still offers a real one, so it was the address that was refused.
    ctx.sendAddress!(account.id, WEB);
    await settle(ctx);
    expect(page(ctx)).toContain(`Open ${WEB} to sign in with ${account.account}.`);
  }
});
