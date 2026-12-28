import type { QmlObject } from "opentui-qml";

interface PromptEditor {
  readonly plainText: string;
  readonly cursorOffset: number;
  setText(text: string): void;
  gotoBufferEnd(): void;
  getTextRange(from: number, to: number): string;
  handlePaste(event: { readonly bytes: Uint8Array }): void;
}

function promptEditor(root: QmlObject): PromptEditor | null {
  const queue: QmlObject[] = [root];
  while (queue.length > 0) {
    const object = queue.shift()!;
    if (object.get("objectName") === "composerInput")
      return (object as unknown as { renderable?: PromptEditor }).renderable ?? null;
    queue.push(...object.children);
  }
  return null;
}

/** Paste `text` where the prompt's cursor is; returns the text ahead of it. */
export function pasteAtPromptCursor(root: QmlObject, text: string): string | null {
  const editor = promptEditor(root);
  if (!editor) return null;
  editor.handlePaste({ bytes: new TextEncoder().encode(text) });
  const ahead = editor.getTextRange(0, editor.cursorOffset);
  return ahead.endsWith(text) ? ahead.slice(0, ahead.length - text.length) : ahead;
}

/**
 * Put the prompt's cursor after its text. QML's TextArea has no cursor
 * property and starts over at the first cell when its text is set, so after
 * the host completes what the user typed (a picked "@file") typing would
 * otherwise carry on in front of it. The entry binds this to the shell's root.
 */
export function movePromptCursorToEnd(root: QmlObject, text: string): void {
  const editor = promptEditor(root);
  if (!editor) return;
  // The brick follows the host's text on its next binding pass; set it now so
  // the cursor lands after the completed text, not after the old one.
  if (editor.plainText !== text) editor.setText(text);
  editor.gotoBufferEnd();
}
