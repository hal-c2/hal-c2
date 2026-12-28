// `KeyedRepeater { model: [...]; delegate: Item {} }`: a Repeater that keeps the rows it has
// drawn. OpenTUI-QML's `Repeater` destroys and creates every instance whenever its model
// changes, so a reply being written redrew the whole timeline with each piece of it. Here an
// instance stays while its place holds the same `key` (or an element without one), its
// `modelData` follows the model, and an equal element changes nothing.
import {
  createSignal,
  Repeater,
  resolveModel,
  toComponentObject,
  untrack,
  unwrapStore,
  type ComponentObject,
  type ModelEntry,
  type QmlObject,
  type QmlTypeFactory,
} from "opentui-qml";

interface Row {
  readonly key: unknown;
  readonly item: QmlObject;
  readonly set: (value: unknown) => void;
}

const keyOf = (value: unknown) => (value as { readonly key?: unknown } | null)?.key;

class KeyedRepeater extends Repeater {
  private rows: Row[] = [];
  private drawnBy: ComponentObject | null = null;
  private drawnIn: QmlObject | null = null;

  override get instances(): readonly QmlObject[] {
    return this.rows.map((row) => row.item);
  }

  protected override onCompleted(): void {
    this.defineMethod(
      "itemAt",
      (i: number) => (this.get("count"), this.rows[i]?.item.proxy ?? null),
    );
    this.watch(() => {
      const entries = resolveModel(this.get("model"));
      const delegate = toComponentObject(this.get("delegate"));
      const parent = this.trackParent();
      untrack(() => this.follow(entries, delegate, parent));
    });
  }

  private follow(
    entries: ModelEntry[],
    delegate: ComponentObject | null,
    parent: QmlObject | null,
  ): void {
    if (delegate !== this.drawnBy || parent !== this.drawnIn) this.drop(0);
    this.drawnBy = delegate;
    this.drawnIn = parent;
    if (!delegate || !parent || this.isDestroyed) return;
    let kept = 0;
    while (
      kept < this.rows.length &&
      kept < entries.length &&
      this.rows[kept]!.key === keyOf(entries[kept]!.modelData)
    ) {
      this.rows[kept]!.set(entries[kept]!.modelData);
      kept += 1;
    }
    this.drop(kept);
    const base = parent.children.indexOf(this) + 1;
    for (let i = kept; i < entries.length; i += 1) {
      const [value, setValue] = createSignal<unknown>(entries[i]!.modelData, {
        // Through the store's proxies every field compared would become a signal of its own.
        equals: (a, b) => Bun.deepEquals(unwrapStore(a), unwrapStore(b), true),
      });
      const item = delegate.createInstance({
        parent,
        index: base + i,
        contextProperties: {
          index: i,
          get modelData() {
            return value();
          },
        },
      });
      if (!item) break;
      this.rows.push({
        key: keyOf(entries[i]!.modelData),
        item,
        set: (next) => setValue(() => next),
      });
      this.emit("itemAdded", i, item.proxy);
    }
    this.write("count", this.rows.length);
  }

  /** Destroy the instances from `from` on. */
  private drop(from: number): void {
    for (const [offset, { item }] of this.rows.splice(from).entries()) {
      this.emit("itemRemoved", from + offset, item.proxy);
      item.destroy();
    }
  }

  override destroy(): void {
    this.drop(0);
    super.destroy();
  }
}

export const keyedRepeater = KeyedRepeater as unknown as QmlTypeFactory;
