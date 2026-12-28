/**
 * The numbers a list reads with, as Markdown counts them: its first item's own, and one more for
 * each item after it, whatever they were written with ("1." on every item reads 1, 2, 3). A list
 * under an item counts by itself, and another mark after the number starts another list.
 *
 * Call `marker` for each item in order, with its indent, and `end` where the lists around end.
 */
export function listNumbers(): {
  readonly marker: (indent: number, written: string) => string;
  readonly end: () => void;
} {
  const lists: { readonly indent: number; readonly mark: string; next: number }[] = [];
  return {
    end: () => {
      lists.length = 0;
    },
    marker: (indent, written) => {
      // An item one column further in or out than the others is still one of them.
      while (lists.length > 0 && lists.at(-1)!.indent > indent + 1) lists.pop();
      const mark = written.at(-1)!;
      const number = Number.parseInt(written, 10);
      const around = lists.at(-1);
      if (around && around.indent + 1 >= indent) {
        if (around.mark === mark) return Number.isNaN(number) ? written : `${around.next++}${mark}`;
        lists.pop();
      }
      lists.push({ indent, mark, next: number + 1 });
      return Number.isNaN(number) ? written : `${number}${mark}`;
    },
  };
}
