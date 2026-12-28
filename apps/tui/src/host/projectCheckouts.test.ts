import { expect, test } from "bun:test";

import type { TuiClient } from "../connection.ts";
import {
  checkoutsOf,
  machinesOf,
  organizeActions,
  organizeCheckouts,
  organizeProjects,
  projectScopes,
  removeCheckouts,
  renameCheckouts,
  scopeNames,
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
  const changes: unknown[] = [];
  const answer = (id: string, change?: unknown) => {
    asked.push(id);
    changes.push(change);
    return id === refusing ? Promise.reject(new Error("no")) : Promise.resolve();
  };
  const client = {
    updateProject: (id: string, change: unknown) => answer(id, change),
    deleteProject: (id: string) => answer(id),
  } as unknown as TuiClient;
  return {
    asked,
    changes,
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

const AT = "2026-07-15T12:00:00.000Z";
const pinned = (of: CheckoutRow): CheckoutRow => ({ ...of, pinnedAt: AT });
const archived = (of: CheckoutRow): CheckoutRow => ({ ...of, archivedAt: AT });

test("pinned projects come first and archived ones are left out, each in the user's order", () => {
  const {
    pickable,
    pinned: marked,
    archived: left,
  } = organizeProjects([
    row("d"),
    pinned(row("c")),
    archived(row("e")),
    row("a"),
    pinned(row("b")),
    pinned(archived(row("f"))),
  ]);
  expect(ids(pickable)).toEqual(["c", "b", "d", "a"]);
  expect(ids(left)).toEqual(["e", "f"]);
  expect([...marked].sort()).toEqual(["b", "c", "f"]);
});

test("one machine's pin pins the project on every machine; its archive alone hides nothing", () => {
  const [laptop, server] = shop as [CheckoutRow, CheckoutRow];
  const other = row("c", "github.com/acme/other");
  const rows = [other, pinned(archived(laptop)), server];
  expect(ids(organizeProjects(rows).pickable)).toEqual(["a", "b", "c"]);
  expect(organizeProjects(rows).archived).toEqual([]);

  const both = organizeProjects([other, archived(laptop), archived(server)]);
  expect(ids(both.pickable)).toEqual(["c"]);
  expect(ids(both.archived)).toEqual(["a", "b"]);
});

test("rows with no repository identity are organized one by one", () => {
  const { pickable } = organizeProjects([row("a"), row("b", ""), pinned(row("c", ""))]);
  expect(ids(pickable)).toEqual(["c", "a", "b"]);
  expect(ids(organizeProjects([archived(row("a")), row("b")]).pickable)).toEqual(["b"]);
});

const offers = (rows: CheckoutRow[], keeps: (row: CheckoutRow) => boolean = () => true) =>
  organizeActions(rows, keeps).map(
    ({ label, checkouts }) => `${label} ${ids([...checkouts]).join()}`,
  );

test("an action changes only the checkouts that are not there yet, and has its way back", () => {
  const [a, b] = shop as [CheckoutRow, CheckoutRow];
  expect(offers([a, b])).toEqual(["Pin a,b", "Archive a,b"]);
  expect(offers([pinned(a), archived(b)])).toEqual(["Unpin a", "Archive a"]);
  expect(offers([archived(a), archived(b)])).toEqual(["Pin a,b", "Unarchive a,b"]);
});

test("a machine that cannot keep them offers no pin of its own and no archive of the project", () => {
  const [a, b] = shop as [CheckoutRow, CheckoutRow];
  expect(offers([a, b], (row) => row.id === "a")).toEqual(["Pin a"]);
  expect(offers([a, b], () => false)).toEqual([]);
});

test("an archive the second machine refuses names it and claims no success", async () => {
  const { asked, changes, said, say: s } = say("b");
  const [, archive] = organizeActions(shop, () => true);
  await organizeCheckouts(s, archive!, "shop", () => "refused");
  expect(asked).toEqual(["a", "b"]);
  expect(changes).toEqual([{ archived: true }, { archived: true }]);
  expect(said).toEqual([["Archive failed on server: refused", "error"]]);
});

test("a pin every machine takes says so", async () => {
  const { changes, said, say: s } = say("none");
  const [pin] = organizeActions(shop, () => true);
  await organizeCheckouts(s, pin!, "shop", () => "refused");
  expect(changes).toEqual([{ pinned: true }, { pinned: true }]);
  expect(said).toEqual([["Project shop pinned.", "success"]]);
});

test("the filter offers a project on several machines as one, before its checkouts", () => {
  const rows = [
    row("a", "github.com/acme/shop", "shop", "laptop"),
    row("docs", undefined, "docs", "laptop"),
    row("b", "github.com/acme/shop", "Shop", "server"),
  ];
  expect(projectScopes(rows).map(({ label, ids: of }) => [label, of])).toEqual([
    ["shop", ["a", "b"]],
    ["shop · laptop", ["a"]],
    ["Shop · server", ["b"]],
    ["docs · laptop", ["docs"]],
  ]);
});

test("two folders of one repository on one machine are offered apart only", () => {
  const rows = [row("a", "github.com/acme/shop", "shop"), row("b", "github.com/acme/shop", "two")];
  expect(projectScopes(rows).map(({ label }) => label)).toEqual(["shop · laptop", "two · laptop"]);
  expect(scopeNames(rows, ["a", "b"])).toEqual(["shop · laptop", "two · laptop"]);
});

test("two machines of one name are still two machines", () => {
  const rows = [
    { ...row("a", "github.com/acme/shop", "shop", "server"), machineId: "one" },
    { ...row("b", "github.com/acme/shop", "shop", "server"), machineId: "two" },
  ];
  expect(projectScopes(rows)[0]).toMatchObject({ label: "shop", ids: ["a", "b"] });
  expect(scopeNames(rows, ["a", "b"])).toEqual(["shop"]);
  expect(machinesOf(rows)).toEqual(["server", "server"]);
  expect(machinesOf([rows[0]!, { ...rows[0]!, id: "c" }])).toEqual(["server"]);
});

test("a filter names a project once when it holds every checkout, else by machine", () => {
  const rows = [
    row("a", "github.com/acme/shop", "shop", "laptop"),
    row("b", "github.com/acme/shop", "shop", "server"),
    row("docs", undefined, "docs", "laptop"),
  ];
  expect(scopeNames(rows, ["b", "docs", "a"])).toEqual(["shop", "docs · laptop"]);
  expect(scopeNames(rows, ["b"])).toEqual(["shop · server"]);
  // One its machine no longer lists goes by its id.
  expect(scopeNames(rows, ["gone"])).toEqual(["gone"]);
});

test("a group is called what its checkouts agree on, else after its repository", () => {
  const checkout = (id: string, title: string, names: { displayName?: string; name?: string }) => ({
    ...row(id, "github.com/acme/app", title, id),
    machineId: id,
    repositoryIdentity: { canonicalKey: "github.com/acme/app", ...names },
  });
  const label = (...rows: CheckoutRow[]) => projectScopes(rows)[0]!.label;
  const named = { displayName: "acme/App", name: "App" };

  expect(label(checkout("a", "Shop", named), checkout("b", "shop", named))).toBe("Shop");
  expect(label(checkout("a", "design", named), checkout("b", "App", named))).toBe("acme/App");
  // One machine spells it otherwise, or an older one does not say.
  const other = { displayName: "ACME/app" };
  expect(label(checkout("a", "design", other), checkout("b", "App", named))).toBe("ACME/app");
  expect(label(checkout("a", "design", {}), checkout("b", "App", { name: "App" }))).toBe("App");
  expect(label(checkout("a", "design", {}), checkout("b", "App", {}))).toBe("design");
});
