import { expect, test } from "bun:test";
import type { Space } from "@hal-c2/contracts";

import type { PickRequest } from "./composerState.ts";
import { createSpacePageCopy } from "./spacePageCopy.ts";

function setup(spaces: ReadonlyArray<{ id: string; name: string }>) {
  const menus: PickRequest[] = [];
  const said: string[] = [];
  const sent: unknown[] = [];
  const opened: string[] = [];
  const answers: Array<(result: unknown) => void> = [];
  const copy = createSpacePageCopy({
    spaces: () => spaces as unknown as ReadonlyArray<Space>,
    menu: (spec) => void menus.push(spec),
    status: (text) => void said.push(text),
    send: <T>(method: string, payload: unknown) => {
      sent.push([method, payload]);
      return new Promise<T | null>((resolve) => answers.push(resolve as never));
    },
    open: (space, page) => void opened.push(`${space}/${page}`),
    openKey: () => "O",
    changed: () => {},
  });
  return { copy, menus, said, sent, opened, answers };
}

const page = { spaceId: "ps1", pageId: "g", title: "Guide" };

test("the page asked about is the one copied, and the copy opens", async () => {
  const { copy, menus, said, sent, opened, answers } = setup([
    { id: "s1", name: "Personal" },
    { id: "s2", name: "Research" },
  ]);
  copy.copy(page);
  expect(sent).toEqual([]);
  menus[0]!.onChoose("s2");
  expect(sent).toEqual([["space.page.copy", { spaceId: "ps1", pageId: "g", toSpaceId: "s2" }]]);
  answers[0]!({ page: { id: "new", title: "Guide" } });
  await Promise.resolve();
  expect(said).toEqual(["Made the page “Guide” in “Research” · O opens it"]);
  copy.openMade();
  expect(opened).toEqual(["s2/new"]);
});

test("a refused copy leaves nothing to open, and no Space means no picker", async () => {
  const { copy, menus, said, opened, answers } = setup([{ id: "s1", name: "Personal" }]);
  copy.copy(page);
  menus[0]!.onChoose("s1");
  answers[0]!(null);
  await Promise.resolve();
  expect(copy.made()).toBeNull();
  copy.openMade();
  expect(opened).toEqual([]);
  expect(said).toEqual(["No page was made of another yet."]);

  const none = setup([]);
  none.copy.copy(page);
  expect(none.menus).toEqual([]);
  expect(none.said).toEqual(["There is no Space to make the page in: make one first."]);
});
