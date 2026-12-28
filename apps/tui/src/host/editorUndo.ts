// One undo in a text editor takes back one action. OpenTUI's own goes a character at a time,
// and tells nobody: the prompt would show less than the client still holds and sends.
import type { KeyEvent, TextareaRenderable } from "@opentui/core";

type Kind = "typed" | "erased" | "other";

interface Action {
  readonly kind: Kind;
  readonly before: string;
  after: string;
  /** Where the cursor was left: typing elsewhere starts another action. */
  end: number;
}

const kindOf = (key: KeyEvent): Kind => {
  if (key.name === "backspace" || key.name === "delete")
    return key.ctrl || key.meta ? "other" : "erased";
  return key.ctrl || key.meta || key.name === "return" || key.name === "linefeed"
    ? "other"
    : "typed";
};

const forgets = new WeakMap<TextareaRenderable, () => void>();

/** Forget what `editor` could undo: it goes on with another text, which may read the same. */
export const forgetUndo = (editor: TextareaRenderable): void => forgets.get(editor)?.();

/**
 * Make undo and redo of `editor` go by action: a run of typing, a run of erasing, a paste or
 * a new line, or an edit of its lines (`replaceText`). Setting its text (a sent prompt, another thread's draft) forgets them all.
 */
export function undoByAction(editor: TextareaRenderable): void {
  let done: Action[] = [];
  let undone: Action[] = [];
  const { undo, redo, handleKeyPress, handlePaste, setText, replaceText } = editor;
  let steps = 0;

  const edit = <Result>(kind: Kind, run: () => Result): Result => {
    const before = editor.plainText;
    const at = editor.cursorOffset;
    const replaces = editor.hasSelection();
    const stepsBefore = steps;
    const result = run();
    const after = editor.plainText;
    if (steps !== stepsBefore || after === before) return result;
    undone = [];
    const last = done.at(-1);
    const goesOn = last?.kind === kind && kind !== "other" && !replaces;
    if (goesOn && last.after === before && last.end === at)
      Object.assign(last, { after, end: editor.cursorOffset });
    else done.push({ kind, before, after, end: editor.cursorOffset });
    return result;
  };

  const step = (from: Action[], to: Action[], side: "before" | "after") => {
    steps += 1;
    const action = from.pop();
    if (!action) return true;
    const [run, can] =
      side === "before"
        ? [undo, () => editor.editBuffer.canUndo()]
        : [redo, () => editor.editBuffer.canRedo()];
    while (editor.plainText !== action[side] && can()) run.call(editor);
    to.push(action);
    // What an edit says for itself: the text's owner takes it, and the editor is laid out again.
    editor.editBuffer.emit("content-changed");
    return true;
  };

  editor.undo = () => step(done, undone, "before");
  editor.redo = () => step(undone, done, "after");
  editor.handleKeyPress = (key) => edit(kindOf(key), () => handleKeyPress.call(editor, key));
  editor.handlePaste = (event) => edit("other", () => handlePaste.call(editor, event));
  editor.replaceText = (text) => {
    edit("other", () => replaceText.call(editor, text));
    // Done for a key: what the key does around it is this same action.
    steps += 1;
  };
  const forget = () => {
    done = [];
    undone = [];
  };
  forgets.set(editor, forget);
  editor.setText = (text) => {
    forget();
    setText.call(editor, text);
  };
}
