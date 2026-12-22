// Steps for the Slack scenarios of settings/integrations.feature (@tui): the Slack page
// connects the environment to one Slack workspace through the MC's `slack.*` calls.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fillField,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

/** What the scenario's MC holds of Slack, as `slack.status` answers it. */
interface FakeSlack {
  status: Record<string, unknown>;
  reachable: boolean;
  calls: string[];
  connectPayloads: Array<Record<string, unknown>>;
}

type SlackWorld = SettingsWorld & { slack?: FakeSlack };

const OFF = { state: "off", team: null, bot: null, error: null, tokensSet: false };
const CONNECTED = {
  state: "connected",
  team: "acme",
  bot: "HAL",
  error: null,
  tokensSet: true,
};
const MANIFEST = [
  "oauth_config:",
  "  scopes:",
  "    bot:",
  "      - app_mentions:read",
  "      - chat:write",
  "      - commands",
  "settings:",
  "  event_subscriptions:",
  "    bot_events:",
  "      - app_mention",
  "  socket_mode_enabled: true",
].join("\n");

const words = (text: string) => text.replace(/\s+/g, " ");

/** The fake MC's Slack, installed once per scenario. */
function slack(ctx: SlackWorld): FakeSlack {
  if (ctx.slack) return ctx.slack;
  const fake: FakeSlack = { status: { ...OFF }, reachable: true, calls: [], connectPayloads: [] };
  ctx.slack = fake;
  const answer = (method: string, handler: (payload: any) => unknown) =>
    mc(ctx).on(method, (payload) => {
      fake.calls.push(method);
      if (!fake.reachable) throw new Error("MC unavailable: noconnection");
      return handler(payload);
    });
  answer("slack.status", () => fake.status);
  answer("slack.connect", (payload) => {
    fake.connectPayloads.push(payload);
    if (payload.botToken === "xoxb-refused") {
      fake.status = {
        ...OFF,
        state: "failed",
        error: "Slack refused the bot token: invalid_auth",
      };
      throw new Error("Slack refused the bot token: invalid_auth");
    }
    fake.status = { ...CONNECTED };
    return fake.status;
  });
  answer("slack.disconnect", () => {
    fake.status = { ...OFF };
    return fake.status;
  });
  answer("slack.manifest", () => ({ manifest: MANIFEST }));
  return fake;
}

async function openSlack(ctx: SlackWorld): Promise<void> {
  slack(ctx);
  if (sectionState(ctx).id === "slack") return;
  await runPaletteCommand(ctx, "Integrations: Slack");
  expect(sectionState(ctx).id).toBe("slack");
}

step("the user has opened the Integrations settings", async (ctx: SlackWorld) => {
  fixture(ctx);
  slack(ctx);
  await connected(ctx);
});

step("Slack is connected", (ctx: SlackWorld) => {
  slack(ctx).status = { ...CONNECTED };
});

step("the MC cannot reach the environment's Slack connection", (ctx: SlackWorld) => {
  slack(ctx).reachable = false;
});

step("the user opens the Slack section", async (ctx: SlackWorld) => {
  await openSlack(ctx);
});

async function enterTokens(ctx: SlackWorld, bot: string, app: string): Promise<void> {
  await openSlack(ctx);
  await chooseRow(ctx, "Connect");
  await fillField(ctx, bot);
  await fillField(ctx, app);
}

step("the user enters a Slack bot token and app token and connects", async (ctx: SlackWorld) => {
  await enterTokens(ctx, "xoxb-good", "xapp-good");
  expect(slack(ctx).connectPayloads).toEqual([{ botToken: "xoxb-good", appToken: "xapp-good" }]);
});

step("the user connects Slack with a bot token Slack refuses", async (ctx: SlackWorld) => {
  await enterTokens(ctx, "xoxb-refused", "xapp-good");
});

step("the user disconnects Slack", async (ctx: SlackWorld) => {
  await openSlack(ctx);
  await chooseRow(ctx, "Disconnect");
});

step(
  "Slack shows as connected to the workspace {string} as the bot {string}",
  (ctx: SlackWorld, team: string, bot: string) => {
    expect(words(pageText(ctx))).toContain(`Status Connected to ${team} as ${bot}`);
  },
);

step("the tokens show as set but are never shown again", (ctx: SlackWorld) => {
  const text = words(pageText(ctx));
  expect(text).toContain("Tokens set");
  expect(text).not.toContain("xoxb-");
  expect(text).not.toContain("xapp-");
});

step(
  "Slack shows as not connected with Slack's reason {string}",
  (ctx: SlackWorld, reason: string) => {
    const text = words(pageText(ctx));
    expect(text).toContain("Status Not connected");
    expect(text).toContain(reason);
    expect(text).toContain("Tokens not set");
  },
);

step("Slack shows as not connected", (ctx: SlackWorld) => {
  expect(words(pageText(ctx))).toContain("Status Not connected");
});

step("the tokens are forgotten", (ctx: SlackWorld) => {
  expect(words(pageText(ctx))).toContain("Tokens not set");
});

step("plugins are told Slack is not connected", (ctx: SlackWorld) => {
  expect(slack(ctx).calls).toContain("slack.disconnect");
  expect(slack(ctx).status.state).toBe("off");
});

step(
  "it offers to copy a Slack app manifest with the scopes, events and Socket Mode HAL-C2 needs",
  async (ctx: SlackWorld) => {
    await chooseRow(ctx, "Copy app manifest");
    const copied = (ctx.clipboard ?? []).join("\n");
    for (const needle of [
      "app_mentions:read",
      "chat:write",
      "commands",
      "app_mention",
      "socket_mode_enabled: true",
    ]) {
      expect(copied).toContain(needle);
    }
  },
);

step("the user is told Slack could not load, and why", (ctx: SlackWorld) => {
  const text = words(pageText(ctx));
  expect(text).toContain("Could not load Slack");
  expect(text).toContain("MC unavailable: noconnection");
});

step("the MC can reach it again and the user tries again", async (ctx: SlackWorld) => {
  slack(ctx).reachable = true;
  await chooseRow(ctx, "Try again");
});
