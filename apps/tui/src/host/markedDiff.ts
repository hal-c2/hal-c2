// OpenTUI's diff with one line marked by its file line number, as a link names it. The widget
// numbers its rows its own way (wrapped rows, both sides in step in the split view) and forgets
// the signs it was given whenever it lays itself out again, so the row is found on what it drew.
import type {
  CodeRenderable,
  DiffRenderable,
  LineNumberRenderable,
  LineSign,
  RGBA,
} from "@opentui/core";
import type { Item, QmlEngine } from "opentui-qml";

type ItemType = new (engine: QmlEngine, typeName: string) => Item;

/** The two columns, which OpenTUI does not type as readable; the unified view is the left one. */
interface Columns {
  readonly leftSide: LineNumberRenderable | null;
  readonly rightSide: LineNumberRenderable | null;
  readonly leftCodeRenderable: CodeRenderable | null;
  readonly rightCodeRenderable: CodeRenderable | null;
}

/**
 * `markSide` ("old" for a line that was removed, "new" for any other) and `markLine` name the
 * line: a pointer in `markColor` stands beside its number, in the space before its + or -.
 * `markedRow()` is the row it is drawn at, or -1.
 */
export const markedDiff = (Base: ItemType): ItemType =>
  class extends Base {
    /** The place last found, kept until the widget numbers its lines again or the mark changes. */
    #found: {
      readonly column: LineNumberRenderable;
      readonly numbers: ReadonlyMap<number, number>;
      readonly line: number;
      readonly before: LineSign | undefined;
    } | null = null;

    constructor(engine: QmlEngine, typeName: string) {
      super(engine, typeName);
      const diff = this.renderable as DiffRenderable;
      const changed = () => {
        this.#unmark();
        diff.requestRender();
      };
      this.defineProperty("markSide", { type: "var", onChange: changed });
      this.defineProperty("markLine", { type: "var", onChange: changed });
      this.defineProperty("markColor", { type: "var", onChange: changed });
      this.defineMethod("markedRow", () => {
        const found = this.#find();
        const { rightSide, leftCodeRenderable, rightCodeRenderable } = diff as unknown as Columns;
        const code = found?.column === rightSide ? rightCodeRenderable : leftCodeRenderable;
        return found && code ? code.lineInfo.lineSources.indexOf(found.line) : -1;
      });
      diff.renderBefore = () => void this.#find();
    }

    #unmark() {
      const found = this.#found;
      this.#found = null;
      if (!found || found.column.getLineNumbers() !== found.numbers) return;
      if (found.before) found.column.setLineSign(found.line, found.before);
      else found.column.clearLineSign(found.line);
    }

    #find() {
      const line = this.peek("markLine") as number;
      const color = this.peek("markColor") as RGBA | undefined;
      if (!(line > 0) || !color) return null;
      const old = this.peek("markSide") === "old";
      const diff = this.renderable as DiffRenderable;
      const { leftSide, rightSide } = diff as unknown as Columns;
      const split = diff.view === "split";
      const column = split && !old ? rightSide : leftSide;
      if (!column) return null;
      const numbers = column.getLineNumbers();
      if (this.#found?.column === column && this.#found.numbers === numbers) return this.#found;
      const signs = column.getLineSigns();
      for (const [at, number] of numbers) {
        const removed = signs.get(at)?.after?.includes("-") ?? false;
        if (number !== line || (!split && removed !== old)) continue;
        const before = signs.get(at);
        this.#found = { column, numbers, line: at, before };
        // As wide as the sign it stands on, so the text beside it does not move.
        const after = `▸${before?.after?.trim() || " "}`;
        column.setLineSign(at, { ...before, after, afterColor: color });
        return this.#found;
      }
      return null;
    }
  };
