import { expect, test } from "bun:test";

import { checkoutsOf, type CheckoutRow } from "./projectCheckouts.ts";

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
