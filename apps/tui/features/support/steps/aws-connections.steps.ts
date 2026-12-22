// Steps for the AWS connection scenarios of flows/capabilities.feature (@tui): the AWS
// connections page over an MC whose `integrations.aws.*` methods and `aws` shape these steps
// fake as aws.ex keeps them: connections and their access keys (the secret store) apart, an
// SSO sign-in waiting on its device code until the scenario confirms it, and the status sent
// to whoever follows it after every change.
import type { AwsConnection } from "@hal-c2/contracts";
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { pressKey, settle } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { chooseRow, connected, fillField, mc, pageText, paneWords } from "../settingsWorld.ts";
import type { World } from "../world.ts";

const ACCOUNT = "111111111111";
const ACCESS_KEY_ID = "AKIATUIEXAMPLE0000001";
const SECRET = "tui-secret-access-key";
const DEVICE_URL = "https://device.sso.us-east-1.amazonaws.com/";
const DEVICE_CODE = "WXYZ-ABCD";

interface Aws {
  /** The secret store's access keys, by connection id. */
  keys: Map<string, { accessKeyId: string; secretAccessKey: string }>;
  /** The SSO profiles in the MC's AWS config. */
  profiles: string[];
  /** Profiles whose SSO session is live. */
  signedIn: Set<string>;
}

const worlds = new WeakMap<World, Aws>();

const idFor = (name: string) =>
  name
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter(Boolean)
    .join("-");

/** HalC2.Aws on the scenario's MC, set up on first use. */
function aws(ctx: World): Aws {
  const known = worlds.get(ctx);
  if (known) return known;
  const state: Aws = { keys: new Map(), profiles: [], signedIn: new Set() };
  worlds.set(ctx, state);
  const fake = mc(ctx);

  const publish = () => {
    fake.aws = {
      ...fake.aws,
      connections: fake.aws.connections.map((each) => ({
        ...each,
        keysSet: state.keys.has(each.id),
      })),
      profiles: state.profiles.map((name) => ({
        name,
        sso: true,
        region: "us-east-1",
        accountId: ACCOUNT,
        role: "ReadOnly",
        sourceProfile: null,
        keys: false,
      })),
    };
    fake.emitAws();
  };
  const find = (id: string) => fake.aws.connections.find((each) => each.id === id);
  const forgetIdentity = (id: string) => {
    fake.aws = {
      ...fake.aws,
      connections: fake.aws.connections.map((each) =>
        each.id === id
          ? { ...each, accountId: null, arn: null, verifiedAt: null, error: null }
          : each,
      ),
    };
  };
  const change = (id: string, fields: Partial<AwsConnection>) => {
    fake.aws = {
      ...fake.aws,
      connections: fake.aws.connections.map((each) =>
        each.id === id ? { ...each, ...fields } : each,
      ),
    };
  };
  /** Who `id` signs in as, kept on it either way, as HalC2.Aws.verify/1. */
  const verify = (id: string) => {
    const found = find(id);
    if (!found) throw new Error(`${id} is not an AWS connection on this MC.`);
    if (found.type === "keys" && !state.keys.has(id)) {
      change(id, { error: `${found.name} has no access key: add one.` });
      throw new Error(`${found.name} has no access key: add one.`);
    }
    const arn =
      found.type === "assumeRole"
        ? `arn:aws:sts::${ACCOUNT}:assumed-role/billing/hal-c2`
        : `arn:aws:iam::${ACCOUNT}:user/${id}`;
    change(id, { accountId: ACCOUNT, arn, verifiedAt: "2026-12-01T12:00:00Z", error: null });
    return { accountId: ACCOUNT, arn };
  };
  const add = (name: string, fields: Partial<AwsConnection>) => {
    const id = idFor(name);
    fake.aws = {
      ...fake.aws,
      connections: [
        ...fake.aws.connections,
        {
          id,
          name,
          type: "default",
          profile: null,
          region: null,
          roleArn: null,
          externalId: null,
          source: null,
          keysSet: false,
          accountId: null,
          arn: null,
          verifiedAt: null,
          error: null,
          ...fields,
        } as AwsConnection,
      ],
    };
    return id;
  };
  fake.on("integrations.aws.status", () => fake.aws);
  fake.on("integrations.aws.save", (payload) => {
    const given = payload.connection as Partial<AwsConnection> & { name: string };
    const { name, ...fields } = given;
    delete (fields as { id?: unknown }).id;
    const id = add(name, fields);
    publish();
    return { id, status: fake.aws };
  });
  fake.on("integrations.aws.saveKeys", (payload) => {
    if (!find(payload.id)) throw new Error(`${payload.id} is not an AWS connection on this MC.`);
    forgetIdentity(payload.id);
    state.keys.set(payload.id, {
      accessKeyId: payload.accessKeyId,
      secretAccessKey: payload.secretAccessKey,
    });
    publish();
    return fake.aws;
  });
  fake.on("integrations.aws.forgetKeys", (payload) => {
    state.keys.delete(payload.id);
    forgetIdentity(payload.id);
    publish();
    return fake.aws;
  });
  fake.on("integrations.aws.remove", (payload) => {
    const users = fake.aws.connections.filter((each) => each.source === payload.id);
    if (users.length > 0) {
      throw new Error(
        `${users.map((each) => each.name).join(", ")} takes on its role with ${payload.id}; change that first.`,
      );
    }
    state.keys.delete(payload.id);
    fake.aws = {
      ...fake.aws,
      connections: fake.aws.connections.filter((each) => each.id !== payload.id),
    };
    publish();
    return fake.aws;
  });
  fake.on("integrations.aws.verify", (payload) => {
    try {
      return verify(payload.id);
    } finally {
      publish();
    }
  });
  fake.on("integrations.aws.signIn", (payload) => {
    const found = find(payload.id);
    const profile = found?.type === "profile" ? found.profile : null;
    if (profile === null || profile === undefined || !state.profiles.includes(profile)) {
      throw new Error(
        `${payload.id} does not sign in with an SSO profile in this MC's AWS config.`,
      );
    }
    const starting = {
      connection: payload.id,
      profile,
      status: "starting" as const,
      url: null,
      code: null,
      error: null,
    };
    // The CLI prints its device code after the call is answered.
    queueMicrotask(() => {
      fake.aws = {
        ...fake.aws,
        signIn: { ...starting, status: "waiting", url: DEVICE_URL, code: DEVICE_CODE },
      };
      fake.emitAws();
    });
    return starting;
  });
  return state;
}

/** Add a connection the MC already knows of, as a Given does. */
function seed(ctx: World, name: string, fields: Partial<AwsConnection>): string {
  aws(ctx);
  const fake = mc(ctx);
  const id = idFor(name);
  fake.aws = {
    ...fake.aws,
    connections: [
      ...fake.aws.connections,
      {
        id,
        name,
        type: "default",
        profile: null,
        region: null,
        roleArn: null,
        externalId: null,
        source: null,
        keysSet: false,
        accountId: null,
        arn: null,
        verifiedAt: null,
        error: null,
        ...fields,
      },
    ],
  };
  return id;
}

/** The page is on a connection's actions (not the list). */
const inDetail = (ctx: World) => pageText(ctx).includes("Check who it signs in as");

/** Back to the list, from a connection's actions. */
async function toList(ctx: World): Promise<void> {
  await settle(ctx);
  if (inDetail(ctx)) {
    await pressKey(ctx, "Escape");
    await settle(ctx);
  }
}

/** Open a connection's actions from the list. */
async function openConnection(ctx: World, name: string): Promise<void> {
  await toList(ctx);
  await chooseRow(ctx, name);
  expect(inDetail(ctx), `the actions of ${name}:\n${pageText(ctx)}`).toBe(true);
  expect(pageText(ctx)).toContain(name);
}

async function openPage(ctx: World): Promise<void> {
  aws(ctx);
  await connected(ctx);
  await runPaletteCommand(ctx, "AWS connections");
  await settle(ctx);
}

step("the user has opened the Integrations settings", async (ctx: World) => {
  await openPage(ctx);
});

step("the AWS config has the SSO profile {string}", async (ctx: World, profile: string) => {
  aws(ctx).profiles.push(profile);
  mc(ctx).aws = {
    ...mc(ctx).aws,
    profiles: [
      ...mc(ctx).aws.profiles,
      {
        name: profile,
        sso: true,
        region: "us-east-1",
        accountId: ACCOUNT,
        role: "ReadOnly",
        sourceProfile: null,
        keys: false,
      },
    ],
  };
  mc(ctx).emitAws();
  await settle(ctx);
});

step(
  "the AWS connection {string} with the MC's own credentials",
  async (ctx: World, name: string) => {
    seed(ctx, name, { type: "default" });
    mc(ctx).emitAws();
    await settle(ctx);
  },
);

step("the AWS connection {string} with an access key", async (ctx: World, name: string) => {
  const id = seed(ctx, name, { type: "keys", keysSet: true });
  aws(ctx).keys.set(id, { accessKeyId: ACCESS_KEY_ID, secretAccessKey: SECRET });
  mc(ctx).emitAws();
  await settle(ctx);
});

step(
  "the user adds the AWS connection {string} with an access key",
  async (ctx: World, name: string) => {
    await toList(ctx);
    await chooseRow(ctx, "Add a connection with access keys");
    await fillField(ctx, name);
    await fillField(ctx, ACCESS_KEY_ID);
    await fillField(ctx, SECRET);
    await settle(ctx);
  },
);

step(
  "the user adds the AWS connection {string} with the profile {string}",
  async (ctx: World, name: string, profile: string) => {
    await toList(ctx);
    await chooseRow(ctx, "Add a connection with an AWS profile");
    await fillField(ctx, name);
    await fillField(ctx, profile);
    await settle(ctx);
  },
);

step(
  "the user adds the AWS connection {string} taking on a role with {string}",
  async (ctx: World, name: string, via: string) => {
    await toList(ctx);
    await chooseRow(ctx, "Add a connection that takes on a role");
    await fillField(ctx, name);
    await fillField(ctx, via);
    await fillField(ctx, `arn:aws:iam::${ACCOUNT}:role/billing`);
    await settle(ctx);
  },
);

step("the user checks the AWS connection {string}", async (ctx: World, name: string) => {
  await openConnection(ctx, name);
  await chooseRow(ctx, "Check who it signs in as");
});

step(
  "the AWS connection {string} shows the account {string} and its ARN",
  async (ctx: World, name: string, account: string) => {
    await openConnection(ctx, name);
    const said = pageText(ctx);
    expect(said).toContain(`Account ${account}`);
    const arn = mc(ctx).aws.connections.find((each) => each.name === name)?.arn;
    expect(arn, "the MC's answer").toMatch(/^arn:aws:/);
    expect(await paneWords(ctx)).toContain(`Account ${account}`);
    expect(said).toContain(arn!);
    expect(said).not.toContain("Not checked yet.");
  },
);

step("its access key shows as set but is never shown again", async (ctx: World) => {
  const held = [...aws(ctx).keys.values()].some(
    (key) => key.accessKeyId === ACCESS_KEY_ID && key.secretAccessKey === SECRET,
  );
  expect(held, "the MC's secret store to hold the access key").toBe(true);
  expect(pageText(ctx)).toContain("Access key: set (never shown)");
  // Neither what the page was typed nor what the screen draws carries the key back.
  const drawn = await paneWords(ctx);
  for (const secret of [ACCESS_KEY_ID, SECRET]) {
    expect(pageText(ctx)).not.toContain(secret);
    expect(drawn).not.toContain(secret);
  }
  expect(JSON.stringify(mc(ctx).aws)).not.toContain(SECRET);
});

step("the user signs in to the AWS connection {string}", async (ctx: World, name: string) => {
  await openConnection(ctx, name);
  await chooseRow(ctx, "Sign in");
});

step("the page shows the device code and where to confirm it", async (ctx: World) => {
  await settle(ctx);
  const said = pageText(ctx);
  expect(said).toContain(DEVICE_CODE);
  expect(said).toContain(DEVICE_URL);
  const drawn = await paneWords(ctx);
  expect(drawn).toContain(DEVICE_CODE);
  expect(drawn).toContain(DEVICE_URL);
});

// Confirming happens in the browser: the MC hears the CLI finish, ends the sign-in and
// checks who it is.
step("the user confirms the code", async (ctx: World) => {
  const fake = mc(ctx);
  const sign = fake.aws.signIn;
  expect(sign, "a sign-in waiting for its code").not.toBeNull();
  aws(ctx).signedIn.add(sign!.profile);
  fake.aws = {
    ...fake.aws,
    signIn: null,
    connections: fake.aws.connections.map((each) =>
      each.id === sign!.connection
        ? {
            ...each,
            accountId: ACCOUNT,
            arn: `arn:aws:iam::${ACCOUNT}:user/${each.id}`,
            verifiedAt: "2026-12-01T12:00:00Z",
            error: null,
          }
        : each,
    ),
  };
  fake.emitAws();
  await settle(ctx);
});

step(
  "the AWS connection {string} cannot be removed while {string} uses it",
  async (ctx: World, name: string, user: string) => {
    await openConnection(ctx, name);
    expect(pageText(ctx)).toContain(`Used by ${user}`);
    await chooseRow(ctx, "Remove the connection");
    await pressKey(ctx, "y");
    await settle(ctx);
    const refusal = `${user} takes on its role with`;
    expect(pageText(ctx)).toContain(refusal);
    expect(await paneWords(ctx)).toContain(refusal);
    expect(
      mc(ctx).aws.connections.some((each) => each.name === name),
      `${name} to stay`,
    ).toBe(true);
    // Still open on the connection it kept.
    expect(pageText(ctx)).toContain(name);
  },
);

step("the user forgets the access key of {string}", async (ctx: World, name: string) => {
  await openConnection(ctx, name);
  await chooseRow(ctx, "Forget the access key");
  await pressKey(ctx, "y");
  await settle(ctx);
});

step("the access key of {string} shows as not set", async (ctx: World, name: string) => {
  await openConnection(ctx, name);
  expect(pageText(ctx)).toContain("Access key: not set");
  expect(await paneWords(ctx)).toContain("Access key: not set");
  expect(mc(ctx).aws.connections.find((each) => each.name === name)?.keysSet).toBe(false);
});

step("the secret store no longer holds it", (ctx: World) => {
  expect(aws(ctx).keys.size).toBe(0);
});
