// "Your permissions" on the Connections page (features/settings/connections.feature): what
// this session may do, or why the page cannot say. The fake MC describes the session through
// the client's own reader (src/sessionRead.ts); the retry waits on the scenario's clock.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { elapse, type ReconnectWorld, useManualTimers } from "../reconnectWorld.ts";
import { connected, mc, paneWords, sectionState, type SettingsWorld } from "../settingsWorld.ts";
import { settle } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

interface PermissionsWorld extends SettingsWorld, ReconnectWorld {
  /** Ends the state the environment is in; the page then shows the permissions. */
  recover?: () => void;
}

const HELD = ["orchestration:read", "access:write"];
const SHOWN = "Your permissions orchestration:read, access:write";
const MESSAGES = [
  "Connect to check your permissions.",
  "Checking permissions…",
  "Could not verify your permissions. Retrying…",
  "Your session was not accepted. Reconnect to try again.",
];

async function openConnections(ctx: PermissionsWorld): Promise<void> {
  useManualTimers(ctx);
  mc(ctx).sessionScopes = HELD;
  await connected(ctx);
  await runPaletteCommand(ctx, "Connections");
  expect(sectionState(ctx).id).toBe("connections");
}

/** Hold the MC's answers; the host is not idle while they are out. */
function hold(ctx: PermissionsWorld): () => void {
  mc(ctx).session.hold = true;
  ctx.held = (ctx.held ?? 0) + 1;
  return () => {
    mc(ctx).session.hold = false;
    mc(ctx).answerSessions();
    ctx.held = (ctx.held ?? 1) - 1;
  };
}

const connection = (ctx: PermissionsWorld, phase: "reconnecting" | "connected") =>
  ctx.fake!.emitConnection(phase);

step("the environment is not connected", async (ctx: PermissionsWorld) => {
  await openConnections(ctx);
  expect(await paneWords(ctx)).toContain(SHOWN);
  connection(ctx, "reconnecting");
  ctx.recover = () => connection(ctx, "connected");
});

step("the environment is still checking this session", async (ctx: PermissionsWorld) => {
  // An answer that was still out when the connection dropped says nothing about the next one.
  const answerFirst = hold(ctx);
  await openConnections(ctx);
  connection(ctx, "reconnecting");
  connection(ctx, "connected");
  ctx.recover = answerFirst;
});

step("the environment could not be asked and is being retried", async (ctx: PermissionsWorld) => {
  mc(ctx).session.refusal = "The session store is busy.";
  await openConnections(ctx);
  expect(await paneWords(ctx)).toContain("Retrying… This environment refused to describe");
  // While the next try is out, the page still says so.
  const asked = mc(ctx).session.asked;
  const answer = hold(ctx);
  elapse(ctx, 30_000);
  expect(mc(ctx).session.asked).toBe(asked + 1);
  ctx.recover = () => {
    mc(ctx).session.refusal = null;
    answer();
  };
});

step(
  "the environment answered that the session is not signed in",
  async (ctx: PermissionsWorld) => {
    await openConnections(ctx);
    // `authenticated: false` reads as a session that holds nothing.
    mc(ctx).sessionScopes = [];
    connection(ctx, "reconnecting");
    connection(ctx, "connected");
    ctx.recover = () => {
      mc(ctx).sessionScopes = HELD;
      connection(ctx, "reconnecting");
      connection(ctx, "connected");
    };
  },
);

step("the permissions panel says {string}", async (ctx: PermissionsWorld, message: string) => {
  const pane = await paneWords(ctx);
  expect(pane).toContain(`Your permissions ${message}`);
  expect(MESSAGES.filter((each) => pane.includes(each))).toEqual([message]);
  expect(pane).not.toContain(SHOWN);
  // Once that is over the permissions show, without opening the page again.
  ctx.recover!();
  await settle(ctx);
  const after = await paneWords(ctx);
  expect(after).toContain(SHOWN);
  expect(MESSAGES.filter((each) => after.includes(each))).toEqual([]);
});
