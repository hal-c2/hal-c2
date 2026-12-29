import { describe, expect, test } from "bun:test";
import type { ImagePreview } from "@hal-c2/opentui-image";

import { createSpaceImageView, pageImageAddress, webImageUrl } from "./spaceImageView.ts";

const picture = (byte: number) =>
  ({ source: Uint8Array.of(byte), imageWidth: 80, imageHeight: 80 }) as unknown as ImagePreview;

function setup() {
  const loads = new Map<string, PromiseWithResolvers<ImagePreview | null>>();
  let changes = 0;
  const view = createSpaceImageView({
    explain: (error) => (error as Error).message,
    load: (url) => {
      const load = Promise.withResolvers<ImagePreview | null>();
      loads.set(url, load);
      return load.promise;
    },
    cellPixels: () => ({ width: 8, height: 16 }),
    changed: () => {
      changes += 1;
    },
  });
  return { view, loads, changes: () => changes };
}
const settle = async () => {
  for (let turn = 0; turn < 5; turn += 1) await Promise.resolve();
};

describe("an image of a page", () => {
  test("is only ever fetched from the web", () => {
    expect(webImageUrl("https://example.com/a.png")).toBe("https://example.com/a.png");
    for (const url of [
      "file:///etc/passwd",
      "../a.png",
      "/a.png",
      "data:image/png,x",
      "javascript:1",
    ]) {
      expect(webImageUrl(url)).toBeNull();
    }
  });

  test("of a project file is asked of the MC only when it is an image beside the file", () => {
    expect(pageImageAddress("https://example.com/a.svg", true)).toEqual({
      web: "https://example.com/a.svg",
    });
    for (const url of ["a.png", "../img/a%20b.png?raw=1", "svg.png#x.svg", "100%.png"]) {
      expect(pageImageAddress(url, true)).toEqual({ beside: url });
      expect(pageImageAddress(url, false)).toHaveProperty("refused");
    }
    for (const url of ["a.svg", "a.SVG?x", "a.svgz#y", "/etc/a.png", "\\\\host\\a.png"]) {
      expect(pageImageAddress(url, true)).toHaveProperty("refused");
    }
    for (const url of ["plan%2Esvg", "plan.%73vg?raw=1", "plan.svg%7a#preview", "100%.svg"]) {
      expect(pageImageAddress(url, true)).toHaveProperty("refused");
    }
    for (const url of ["file:///etc/a.png", "data:image/png,x", "javascript:1"]) {
      expect(pageImageAddress(url, true)).toHaveProperty("refused");
    }
  });

  test("an address that is refused says why, and one that does not load says that", async () => {
    const { view, loads } = setup();
    view.show("A", async () => {
      throw new Error("There is no image to show there.");
    });
    await settle();
    expect(view.message()).toBe("There is no image to show there. · esc back");
    view.show("B", async () => "b");
    await settle();
    loads.get("b")!.reject(new Error("HTTP 500 from somewhere"));
    await settle();
    expect(view.message()).toBe("This image could not be loaded · esc back");
  });

  test("a late reply never replaces the image asked for after it", async () => {
    const { view, loads } = setup();
    view.show("A", async () => "a");
    view.show("B", async () => "b");
    await settle();
    loads.get("b")!.resolve(picture(2));
    await settle();
    loads.get("a")!.resolve(picture(1));
    await settle();
    expect(view.name()).toBe("B");
    expect(view.fitted(40, 20)!.source).toEqual(Uint8Array.of(2));
  });

  test("one left before it came is dropped", async () => {
    const { view, loads, changes } = setup();
    view.show("A", async () => "a");
    await settle();
    view.close();
    loads.get("a")!.resolve(picture(1));
    await settle();
    expect([view.fitted(40, 20), changes()]).toEqual([null, 0]);
  });

  test("says when it could not be loaded, whichever step failed", async () => {
    const { view, loads } = setup();
    view.show("A", async () => "a");
    expect(view.message()).toBe("Loading image…");
    await settle();
    loads.get("a")!.resolve(null);
    await settle();
    expect(view.message()).toContain("could not be loaded");
    view.show("B", () => Promise.reject(new Error("The MC went away.")));
    await settle();
    expect(view.message()).toContain("The MC went away.");
  });
});
