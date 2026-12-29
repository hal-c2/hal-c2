import type { ImagePreview } from "@hal-c2/opentui-image";

import { fitImageToCells } from "./imageViewer.ts";
import { type CellPixels, FALLBACK_CELL_PIXELS } from "./timelineState.ts";

/** An image the user asked to see, drawn in the Space pane; `source` is null until it is here. */
export interface TuiSpaceImage {
  readonly source: Uint8Array | null;
  readonly columns: number;
  readonly rows: number;
}

export interface SpaceImageView {
  /** Fetches and shows the image at the address `url` resolves to; the last one asked for wins. */
  readonly show: (name: string, url: () => Promise<string>) => void;
  /** Forgets it: a reply still to come is dropped. */
  readonly close: () => void;
  readonly name: () => string;
  /** What the pane says while there is nothing to draw. */
  readonly message: () => string;
  readonly fitted: (columns: number, rows: number) => TuiSpaceImage | null;
}

/** An address a page's image may be fetched from: the web's, never a file or a script. */
export function webImageUrl(url: string): string | null {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" || parsed.protocol === "http:" ? parsed.href : null;
  } catch {
    return null;
  }
}

/** The path of a relative address as the file is named, or as written when it does not decode. */
function pathOf(url: string): string {
  const path = url.split(/[?#]/, 1)[0]!;
  try {
    return decodeURIComponent(path);
  } catch {
    return path;
  }
}

/**
 * What an image's address in a page's Markdown leads to: the web, a file beside the page's own
 * (`inFile`), which the MC finds and checks, or nothing this client can show, and why.
 */
export function pageImageAddress(
  url: string,
  inFile: boolean,
): { readonly web: string } | { readonly beside: string } | { readonly refused: string } {
  const web = webImageUrl(url);
  if (web) return { web };
  // Of the machine or of another scheme: never a file of the project, so nobody is asked.
  if (!inFile || /^([a-z][a-z0-9+.-]*:|[/\\])/i.test(url)) {
    return {
      refused: inFile
        ? "Only an image from the web or from the project can be shown here."
        : "Only an image from the web can be shown here.",
    };
  }
  // The MC serves no SVG, which can hold a script, and does not say that was the reason.
  if (/\.svgz?$/i.test(pathOf(url))) {
    return { refused: "An SVG image of the project cannot be shown here; open its file instead." };
  }
  return { beside: url };
}

/** One image of a page at a time, fetched only by `show`. */
export function createSpaceImageView(options: {
  /** Why an address could not be had, as the MC says it. */
  readonly explain: (error: unknown) => string;
  readonly load: (url: string) => Promise<ImagePreview | null>;
  readonly cellPixels: () => CellPixels | null;
  readonly changed: () => void;
}): SpaceImageView {
  let asked = 0;
  let name = "";
  let image: ImagePreview | "loading" | "unavailable" = "loading";
  let why = "";
  return {
    show: (called, url) => {
      asked += 1;
      const mine = asked;
      name = called;
      image = "loading";
      const settle = (next: ImagePreview | null, reason = "This image could not be loaded") => {
        if (mine !== asked) return;
        image = next ?? "unavailable";
        why = reason;
        options.changed();
      };
      url().then(
        (address) =>
          options.load(address).then(
            (loaded) => settle(loaded),
            () => settle(null),
          ),
        (error: unknown) => settle(null, options.explain(error)),
      );
    },
    close: () => {
      asked += 1;
      image = "loading";
    },
    name: () => name,
    message: () =>
      image === "loading" ? "Loading image…" : image === "unavailable" ? `${why} · esc back` : "",
    fitted: (columns, rows) => {
      if (typeof image === "string") return null;
      const cell = options.cellPixels() ?? FALLBACK_CELL_PIXELS;
      return {
        source: image.source,
        ...fitImageToCells({
          imageWidth: image.imageWidth,
          imageHeight: image.imageHeight,
          maxColumns: columns,
          maxRows: rows,
          cellWidth: cell.width,
          cellHeight: cell.height,
        }),
      };
    },
  };
}
