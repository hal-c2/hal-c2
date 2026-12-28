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

/** One image of a page at a time, fetched only by `show`. */
export function createSpaceImageView(options: {
  readonly load: (url: string) => Promise<ImagePreview | null>;
  readonly cellPixels: () => CellPixels | null;
  readonly changed: () => void;
}): SpaceImageView {
  let asked = 0;
  let name = "";
  let image: ImagePreview | "loading" | "unavailable" = "loading";
  return {
    show: (called, url) => {
      asked += 1;
      const mine = asked;
      name = called;
      image = "loading";
      const settle = (next: ImagePreview | null) => {
        if (mine !== asked) return;
        image = next ?? "unavailable";
        options.changed();
      };
      url()
        .then(options.load)
        .then(settle, () => settle(null));
    },
    close: () => {
      asked += 1;
      image = "loading";
    },
    name: () => name,
    message: () =>
      image === "loading"
        ? "Loading image…"
        : image === "unavailable"
          ? "This image could not be loaded · esc back"
          : "",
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
