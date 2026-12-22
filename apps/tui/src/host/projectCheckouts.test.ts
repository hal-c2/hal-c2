import { expect, test } from "bun:test";

import type { TuiClient } from "../connection.ts";
import {
  checkoutsOf,
  removeCheckouts,
  renameCheckouts,
  type CheckoutRow,
} from "./projectCheckouts.ts";

const row = (id: string, key?: string, title = "notes", machine = "laptop"): CheckoutRow => ({
  id,
  title,
  workspaceRoot: `/work/${id}`,
  machine,
  repositoryIdentity: key === undefined ? null : { canonicalKey: key },
});

const ids = (rows: CheckoutRow[]) => rows.map((r) => r.id);

test("rows with no repository identity are never each other's checkouts, even with one title", () => {
  const a = row("a");
  const b = row("b", undefined, "notes", "server");
  expect(ids(checkoutsOf([a, b], a))).toEqual(["a"]);
});

test("an empty canonical key is no identity", () => {
  const a = row("a", "");
  const b = row("b", "");
  expect(ids(checkoutsOf([a, b], a))).toEqual(["a"]);
});

test("one repository on two machines is one project", () => {
  const a = row("a", "github.com/acme/shop", "shop", "laptop");
  const b = row("b", "github.com/acme/shop", "Shop", "server");
  const other = row("c", "github.com/acme/other", "shop");
  expect(ids(checkoutsOf([a, b, other], a))).toEqual(["a", "b"]);
});

test("subfolders of one repository group as one project, as the desktop's default mode does", () => {
  const root = row("a", "github.com/acme/mono");
  const sub = { ...row("b", "github.com/acme/mono"), workspaceRoot: "/work/a/pkg" };
  expect(ids(checkoutsOf([root, sub], root))).toEqual(["a", "b"]);
});

/** A client whose project calls refuse on `refusing`, recording each call it was asked. */
const say = (refusing: string) => {
  const asked: string[] = [];
  const said: Array<[string, string | undefined]> = [];
  const answer = (id: string) => {
    asked.push(id);
    return id === refusing ? Promise.reject(new Error("no")) : Promise.resolve();
  };
  const client = {
    updateProject: (id: string) => answer(id),
    deleteProject: (id: string) => answer(id),
  } as unknown as TuiClient;
  return {
    asked,
    said,
    say: { client, status: (text: string, kind?: string) => said.push([text, kind]) },
  };
};

const shop = [
  row("a", "github.com/acme/shop", "shop", "laptop"),
  row("b", "github.com/acme/shop", "shop", "server"),
];

test("a rename the second machine refuses names it, leaves the first renamed and claims no success", async () => {
  const { asked, said, say: s } = say("b");
  await renameCheckouts(s, shop, "Shop web", () => "refused");
  expect(asked).toEqual(["a", "b"]);
  expect(said).toEqual([["Rename failed on server: refused", "error"]]);
});

test("a removal the first machine refuses names it and stops before the second", async () => {
  const { asked, said, say: s } = say("a");
  await removeCheckouts(s, shop, "shop", () => "refused");
  expect(asked).toEqual(["a"]);
  expect(said).toEqual([["Failed to remove project on laptop: refused", "error"]]);
});

test("a lone checkout's failure names no machine", async () => {
  const { said, say: s } = say("a");
  await renameCheckouts(s, [shop[0]!], "Shop web", () => "refused");
  expect(said).toEqual([["Rename failed: refused", "error"]]);
});
