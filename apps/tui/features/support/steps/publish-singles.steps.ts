// A publish that created the repository and its remote, and then could not push
// (repository-discovery-clone-publish.feature). The MC's half (HalC2.SourceControl.Publish: the
// remote it keeps, its words, the status and identity it reads again) is proven by its own
// steps; here the client must stop offering to publish, and treat the project as a checkout of
// the new repository.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { env } from "../environment.ts";
import { project, shell } from "../fakeClient.ts";
import { focusPanel, gitState, ready, setCheckout, settle, vcsStatus } from "../gitWorld.ts";
import { palette } from "../threadUi.ts";
import { pressKey, typeText, type World } from "../world.ts";
import { select } from "./controls.steps.ts";
import { answer, command, pick, serveProviders } from "./slice-repository.steps.ts";

const REFUSED =
  'acme/notes was created on GitHub at https://github.com/acme/notes and is the remote "origin", ' +
  "but the first push failed: git@github.com: Permission denied (publickey). " +
  "Push again rather than publish again.";

const repositoryIdentity = { canonicalKey: "github.com/acme/notes" };

/** The project on this machine, `published` or not, beside a colleague's checkout of it. */
const projects = (published: boolean) =>
  shell([scmThread], [
    { ...project, title: "notes", ...(published ? { repositoryIdentity } : {}) },
    { ...project, id: "p2", title: "acme-notes", workspaceRoot: "/w/n", repositoryIdentity },
  ] as never);

const scmThread = { id: "t1", projectId: "p1", title: "Thread one", latestTurn: null } as never;

/** What removing the project would remove: every checkout it is grouped with. */
async function removal(ctx: World, name: string): Promise<string> {
  await command(ctx, `Remove project ${name}…`);
  const title = select(ctx).title;
  await pressKey(ctx, "Esc");
  await settle(ctx);
  return title;
}

const offersToPublish = async (ctx: World) => {
  await pressKey(ctx, "Ctrl+K");
  const titles = palette(ctx).commands.map((entry) => entry.title);
  await pressKey(ctx, "Esc");
  await settle(ctx);
  return titles.includes("Publish repository…");
};

/** The open thread's project has no remote, and GitHub is signed in. */
async function unpublished(ctx: World): Promise<void> {
  setCheckout(
    ctx,
    vcsStatus({ refName: "main", isDefaultRef: true, hasPrimaryRemote: false, hasUpstream: false }),
  );
  await ready(ctx);
  // The projects here are this file's, not the ones the feature's background lists.
  env(ctx).connected = true;
  ctx.fake!.emitShell(projects(false));
  serveProviders(ctx);
  await settle(ctx);
}

step("the user publishes {string} to GitHub over SSH", async (ctx: World, name: string) => {
  await unpublished(ctx);
  expect(await offersToPublish(ctx)).toBe(true);
  expect(gitState(ctx).actions.map((action) => action.label)).toContain("Publish repository");
  expect(await removal(ctx, name)).toBe(`remove ${name}? its files on disk are kept`);

  // The MC adds the remote, reads the checkout and its repository again, and then answers.
  ctx.fake!.override("publishRepository", async () => {
    setCheckout(
      ctx,
      vcsStatus({ refName: "main", isDefaultRef: true, hasUpstream: false, aheadCount: 1 }),
    );
    ctx.fake!.emitShell(projects(true));
    throw new Error(REFUSED);
  });
  await command(ctx, "Publish repository…");
  await answer(ctx, `acme/${name}`);
  await pick(ctx, "Private");
});

step(
  "the repository is created and added as {string} but the first push fails",
  async (ctx: World, _remote: string) => {
    await pick(ctx, "SSH");
    expect(ctx.fake!.calls.filter((call) => call.method === "publishRepository")).toMatchObject([
      { args: [{ repository: "acme/notes", protocol: "ssh" }, "p1"] },
    ]);
    // The MC's own words, so the user knows the repository exists.
    expect(ctx.host!.state.get("status")).toMatchObject({
      kind: "error",
      text: `Publish failed: ${REFUSED}`,
    });
  },
);

step(
  "the project's Git actions offer to push to {string} rather than to publish",
  async (ctx: World, _remote: string) => {
    expect(await offersToPublish(ctx)).toBe(false);
    await focusPanel(ctx);
    const { actions } = gitState(ctx);
    expect(actions.filter((action) => /publish/i.test(action.label))).toEqual([]);
    expect(actions[0]).toMatchObject({ label: "Push", action: "push", disabled: false });
    expect(await settle(ctx)).toContain("Push");
    await pressKey(ctx, "Esc");
  },
);

step(
  "{string} is grouped with other checkouts of its new repository",
  async (ctx: World, name: string) => {
    expect(await removal(ctx, name)).toBe(`remove ${name} everywhere? its files on disk are kept`);
  },
);

// An input method hands the terminal the text it settled on; the Enter that accepts a candidate
// may come along with it. At worst that Enter takes the path to the questions before publishing.
step("the user is composing a repository path with an input method", async (ctx: World) => {
  await unpublished(ctx);
  await command(ctx, "Publish repository…");
  await typeText(ctx, "acme/");
});

step("the user presses Enter to accept a candidate", async (ctx: World) => {
  await typeText(ctx, "ノート");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the path is updated and publishing waits for a separate confirmation", async (ctx: World) => {
  const published = () => ctx.fake!.calls.filter(({ method }) => method === "publishRepository");
  expect(select(ctx)).toMatchObject({ title: "publish acme/ノート" });
  expect(await settle(ctx)).toContain("publish acme/ノート");
  expect(published()).toEqual([]);
  await pick(ctx, "Private");
  expect(published()).toEqual([]);
  await pick(ctx, "SSH");
  expect(published()).toMatchObject([
    { args: [{ repository: "acme/ノート", visibility: "private", protocol: "ssh" }, "p1"] },
  ]);
});
