import { type SpacePageResult, WS_METHODS } from "@hal-c2/contracts";

import type { StatusKind } from "../store.ts";
import type { PickRequest } from "./composerState.ts";

/** The page to copy; `spaceId` is the Space it is in, a project's own for a file's page. */
export interface PageToCopy {
  readonly spaceId: string;
  readonly pageId: string;
  readonly title: string;
}

interface MadePage {
  readonly spaceId: string;
  readonly spaceName: string;
  readonly pageId: string;
  readonly title: string;
}

export interface SpacePageCopy {
  /** Asks which Space, and makes an ordinary page of `page` there; `page` itself is not changed. */
  readonly copy: (page: PageToCopy) => void;
  /** Goes to the page last made. */
  readonly openMade: () => void;
  readonly made: () => MadePage | null;
}

type Offered = ReadonlyArray<{ readonly id: string; readonly name: string }>;

/** Makes ordinary pages of other pages, a project file's page among them. */
export function createSpacePageCopy(options: {
  /**
   * The Spaces a page of the Space `near` can be made in; asked of its machine when that is
   * another one, and null when they could not be had or the user went elsewhere meanwhile.
   */
  readonly spaces: (near: string) => Offered | Promise<Offered | null>;
  readonly menu: (spec: PickRequest) => void;
  readonly status: (text: string, kind?: StatusKind) => void;
  /** Sends the request; null once the refusal was said. */
  readonly send: <T>(method: string, payload: unknown) => Promise<T | null>;
  readonly open: (spaceId: string, pageId: string) => void;
  /** The key that opens the page just made, as it is bound now. */
  readonly openKey: () => string;
  /** There is a page to open now. */
  readonly changed: () => void;
}): SpacePageCopy {
  let made: MadePage | null = null;
  const ask = (page: PageToCopy, spaces: Offered) => {
    if (spaces.length === 0) {
      options.status("There is no Space to make the page in: make one first.", "info");
      return;
    }
    options.menu({
      title: `Make an ordinary page of “${page.title}” in`,
      searchable: true,
      options: spaces.map((space) => ({ label: space.name, value: space.id })),
      onChoose: (toSpaceId) => {
        const spaceName = spaces.find((space) => space.id === toSpaceId)?.name ?? "";
        void options
          .send<SpacePageResult>(WS_METHODS.spacePageCopy, {
            spaceId: page.spaceId,
            pageId: page.pageId,
            toSpaceId,
          })
          .then((result) => {
            if (!result) return;
            const { id, title } = result.page;
            made = { spaceId: toSpaceId, spaceName, pageId: id, title };
            options.status(
              `Made the page “${title}” in “${spaceName}” · ${options.openKey()} opens it`,
              "success",
            );
            options.changed();
          });
      },
    });
  };
  return {
    copy: (page) => {
      const spaces = options.spaces(page.spaceId);
      if (!(spaces instanceof Promise)) ask(page, spaces);
      else void spaces.then((offered) => offered && ask(page, offered));
    },
    openMade: () => {
      if (made) options.open(made.spaceId, made.pageId);
      else options.status("No page was made of another yet.", "info");
    },
    made: () => made,
  };
}
