// What the last frame drew of the approvals, which is all that may be approved: whatever the
// state says by now, the user answers the screen.
import type { CliRenderer, OptimizedBuffer, Renderable } from "@opentui/core";

interface Frame {
  /** The frame `drawing` is of. */
  id: number;
  drawing: Set<string>;
  drawn: ReadonlySet<string>;
  /** The terminal `drawn` was drawn for. */
  size: string;
}

const frames = new WeakMap<object, Frame>();

const sizeOf = (renderer: CliRenderer) => `${renderer.width}x${renderer.height}`;
const NONE: ReadonlySet<string> = new Set();

/**
 * The approvals (`askKey`) the last frame drew whole; null where nothing draws any. In a terminal
 * of another size by now, nothing of that frame is known to be seen.
 */
export const drawnAsks = (renderer: CliRenderer): ReadonlySet<string> | null => {
  const frame = frames.get(renderer);
  if (!frame) return null;
  return frame.size === sizeOf(renderer) ? frame.drawn : NONE;
};

/** No row of `text` is outside the terminal or what clips it. */
function isWhole(text: Renderable, renderer: CliRenderer): boolean {
  const top = text.screenY;
  const bottom = top + text.height;
  if (text.height < 1 || top < 0 || bottom > renderer.height) return false;
  for (let box = text.parent; box !== null; box = box.parent) {
    if (box.overflow === "visible") continue;
    const clip = box["getScissorRect"]();
    if (top < clip.y || bottom > clip.y + clip.height) return false;
  }
  return true;
}

/** Counts `ask()` as drawn in each frame that draws `text` whole; "" is no approval's text. */
export function drawsAsk(text: Renderable, ask: () => string): void {
  const renderer = text.ctx as CliRenderer;
  let frame = frames.get(renderer);
  if (!frame) {
    const made: Frame = { id: -1, drawing: new Set(), drawn: NONE, size: "" };
    frames.set(renderer, made);
    renderer.on("frame", () => {
      made.drawn = made.id === renderer.frameId ? made.drawing : NONE;
      made.size = sizeOf(renderer);
      made.drawing = new Set();
    });
    frame = made;
  }
  // OpenTUI's texts draw themselves past its `renderAfter`.
  const drawing = text as unknown as { renderSelf(buffer: OptimizedBuffer): void };
  const draw = drawing.renderSelf;
  drawing.renderSelf = (buffer) => {
    draw.call(text, buffer);
    const key = ask();
    if (key === "" || !isWhole(text, renderer)) return;
    // A frame that never reached the terminal leaves nothing to the next.
    if (frame.id !== renderer.frameId) frame.drawing = new Set();
    frame.id = renderer.frameId;
    frame.drawing.add(key);
  };
}
