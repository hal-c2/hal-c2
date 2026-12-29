// The one place every text a brick, a user's shell or a plugin draws passes on its way to
// OpenTUI, which writes the characters it is given to the terminal unchanged. The QML types that
// draw text are replaced by ones that clean it (controlCharacters.ts) as it is set, so nothing
// is read again per frame.
//
// Not covered: a `Window`'s title, which goes to the terminal by another way (no brick sets one).
import {
  OptimizedBuffer,
  RGBA,
  type Renderable,
  type SelectOption,
  type StyledText,
  type TextareaRenderable,
  type TextTableContent,
} from "@opentui/core";
import { createQmlEngine, type Item, type QmlEngine, type QmlTypeFactory } from "opentui-qml";
import {
  hasControls,
  printable,
  printableChunks,
  printableContent,
  printableSource,
} from "../controlCharacters.ts";
import { forgetUndo, undoByAction } from "./editorUndo.ts";
import { keyedRepeater } from "./keyedRepeater.ts";
import { markedDiff } from "./markedDiff.ts";
import { timelineText } from "./timelineRuns.ts";

type Guard = (renderable: Renderable) => void;
type ItemType = new (engine: QmlEngine, typeName: string) => Item;

/** Run what `name` of a renderable is set to through `clean`. */
function cleanSet<Value>(name: string, clean: (value: Value) => Value): Guard {
  return (renderable) => {
    let owner: object | null = renderable;
    let accessor: PropertyDescriptor | undefined;
    while (owner !== null && accessor === undefined) {
      accessor = Object.getOwnPropertyDescriptor(owner, name);
      owner = Object.getPrototypeOf(owner) as object | null;
    }
    const { get, set } = accessor ?? {};
    // An OpenTUI that renamed it would draw the text uncleaned: say so rather than let it.
    if (!get || !set) throw new Error(`${renderable.constructor.name} has no ${name} to clean`);
    Object.defineProperty(renderable, name, {
      configurable: true,
      get: () => get.call(renderable) as Value,
      set(value: Value) {
        set.call(renderable, clean(value));
      },
    });
  };
}

const cleanOptions = (options: SelectOption[]): SelectOption[] =>
  options.map((option) => ({
    ...option,
    name: printable(option.name),
    description: printable(option.description),
  }));

const cleanTable = (rows: TextTableContent): TextTableContent =>
  rows.map((row) => row.map((cell) => (cell ? printableChunks(cell) : cell)));

const cleanTitle = (title: string | undefined) =>
  title === undefined ? undefined : printable(title);

// How a cell of OpenTUI's buffer holds a one-column character that is not one plain code point:
// a control character other than DEL, or a letter with combining marks.
const CELL_KIND = 0xf0000000;
const NARROW_GRAPHEME = 0x80000000;
const DEL = 0x7f;

/** U+2400–U+2421 picture the control characters: `␛` for an escape. */
const picture = (control: string): string => {
  const code = control.codePointAt(0)!;
  return code < 0x20 ? String.fromCodePoint(0x2400 + code) : code === 0x7f ? "␡" : "�";
};

/**
 * A text field's value is the user's to edit and send, so it is never changed: its control
 * characters are drawn as their pictures instead. This reads only the cells the field drew,
 * however long the value is, and plain text costs no more than looking at them.
 */
const pictureControls: Guard = (renderable) => {
  const field = renderable as Renderable & { renderSelf(buffer: OptimizedBuffer): void };
  const draw = field.renderSelf;
  field.renderSelf = (buffer) => {
    draw.call(field, buffer);
    const { char, fg, bg, attributes } = buffer.buffers;
    const right = Math.min(buffer.width, field.screenX + field.width);
    const bottom = Math.min(buffer.height, field.screenY + field.height);
    const suspects: Array<readonly [x: number, y: number]> = [];
    for (let y = Math.max(0, field.screenY); y < bottom; y += 1) {
      for (let x = Math.max(0, field.screenX); x < right; x += 1) {
        const held = char[y * buffer.width + x]!;
        if (held === DEL || (held & CELL_KIND) >>> 0 === NARROW_GRAPHEME) {
          suspects.push([x, y]);
        }
      }
    }
    if (suspects.length === 0) return;
    const decoder = new TextDecoder();
    if (!hasControls(decoder.decode(buffer.getRealCharBytes()))) return;
    // The buffer has no way to ask for one cell's character, so each is copied out to read it.
    const cell = OptimizedBuffer.create(1, 1, buffer.widthMethod);
    try {
      for (const [x, y] of suspects) {
        cell.drawFrameBuffer(0, 0, buffer, x, y, 1, 1);
        const drawn = decoder.decode(cell.getRealCharBytes());
        if (!hasControls(drawn)) continue;
        const at = y * buffer.width + x;
        const colour = (channel: Uint16Array) => RGBA.fromArray(channel.slice(at * 4, at * 4 + 4));
        buffer.setCell(x, y, picture(drawn), colour(fg), colour(bg), attributes[at]);
      }
    } finally {
      cell.destroy();
    }
  };
};

const MASK = "•";

/**
 * A field whose `masked` is true draws a dot for each cell of its text. The value stays in the
 * field, so typing, pasting and undoing work as in any other, and nothing on the screen (which
 * a screen reader reads out) says what it is.
 */
function maskWhen(field: TextareaRenderable, masked: () => boolean): void {
  const drawn = field as unknown as { renderSelf(buffer: OptimizedBuffer): void };
  const draw = drawn.renderSelf;
  drawn.renderSelf = (buffer) => {
    draw.call(field, buffer);
    if (!masked() || field.plainText === "") return;
    const { char, fg, bg } = buffer.buffers;
    // The cells of its spaces too, and every cell drawn: OpenTUI measures some as nothing.
    const measured = Bun.stringWidth(field.plainText) - field.editorView.getViewport().offsetX;
    const right = Math.min(buffer.width, field.screenX + field.width);
    for (let x = Math.max(0, field.screenX); x < right; x += 1) {
      const at = field.screenY * buffer.width + x;
      if (x >= field.screenX + measured && (char[at] === 0 || char[at] === 0x20)) continue;
      const colour = (channel: Uint16Array) => RGBA.fromArray(channel.slice(at * 4, at * 4 + 4));
      buffer.setCell(x, field.screenY, MASK, colour(fg), colour(bg));
    }
  };
}

const content = cleanSet<string | StyledText>("content", printableContent);
const field = [
  cleanSet<string | StyledText | null>("placeholder", (text) => text && printableContent(text)),
  pictureControls,
];

/** Each QML type that draws text, and what of its renderable carries it. */
const GUARDS: Readonly<Record<string, ReadonlyArray<Guard>>> = {
  Text: [content],
  Label: [content],
  Markdown: [cleanSet("content", printable)],
  Code: [cleanSet("content", printableSource)],
  Diff: [cleanSet("diff", printableSource)],
  TextTable: [cleanSet("content", cleanTable)],
  AsciiText: [cleanSet("text", printable)],
  BigText: [cleanSet("text", printable)],
  ListView: [cleanSet("options", cleanOptions)],
  TabBar: [
    (renderable) => {
      const tabs = renderable as Renderable & { setOptions(options: SelectOption[]): void };
      const setOptions = tabs.setOptions;
      tabs.setOptions = (options) => setOptions.call(tabs, cleanOptions(options));
    },
  ],
  Rectangle: [cleanSet("title", cleanTitle), cleanSet("bottomTitle", cleanTitle)],
  TextInput: field,
  TextField: field,
  TextArea: [...field, (renderable) => undoByAction(renderable as TextareaRenderable)],
};

/** The one-line fields, which can hold a secret: they take `masked`. */
const MASKABLE: ReadonlySet<string> = new Set(["TextInput", "TextField"]);

/**
 * The `types` of the QML app (`runShell`, `testQml`): OpenTUI's own, cleaning what they draw
 * (an editor that undoes by action, within its `document`, and a diff that marks a line), and the app's `KeyedRepeater` and `TimelineText`.
 */
export const drawnTypes: Readonly<Record<string, QmlTypeFactory>> = (() => {
  // opentui-qml does not export its text types; an engine knows them by name.
  const engine = createQmlEngine();
  const drawn = (name: string, guards: ReadonlyArray<Guard>): ItemType => {
    const Base = engine.getType(name) as unknown as ItemType;
    return class extends Base {
      constructor(owner: QmlEngine, typeName: string) {
        super(owner, typeName);
        // Whose text it edits: an undo stays within one `document`.
        if (name === "TextArea")
          this.defineProperty("document", {
            type: "var",
            onChange: () => forgetUndo(this.renderable as TextareaRenderable),
          });
        if (name === "TextInput")
          this.defineProperty("document", {
            type: "var",
            onChange: () => (this.renderable as TextareaRenderable).editBuffer.clearHistory(),
          });
        if (!MASKABLE.has(name)) return;
        this.defineProperty("masked", {
          type: "var",
          onChange: () => this.renderable.requestRender(),
        });
        maskWhen(this.renderable as TextareaRenderable, () => this.peek("masked") === true);
      }

      protected override createRenderable(owner: QmlEngine, typeName: string): Renderable {
        const renderable = super.createRenderable(owner, typeName);
        for (const guard of guards) guard(renderable);
        return renderable;
      }
    };
  };
  const types = Object.fromEntries(
    Object.entries(GUARDS).map(([name, guards]) => [
      name,
      drawn(name, guards) as unknown as QmlTypeFactory,
    ]),
  );
  const TimelineText = timelineText(drawn("Text", GUARDS.Text!));
  const Diff = markedDiff(drawn("Diff", GUARDS.Diff!)) as unknown as QmlTypeFactory;
  engine.destroy();
  return { ...types, Diff, KeyedRepeater: keyedRepeater, TimelineText };
})();
