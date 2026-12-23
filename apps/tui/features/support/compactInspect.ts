// A failing expectation over an OpenTUI or QML object names the object instead of
// printing it. The object reaches its renderer and the whole scene, so printing
// one is a gigabyte of text, built synchronously: the scenario timeout cannot
// interrupt it (#3622). Import this before any object is created.
//
// Bun formats values two ways. `toBe…`, `.not` and `toThrow` messages call
// `inspect.custom`. The `toEqual` diff ignores it and walks properties, except
// for what it takes for a React element (an own `$$typeof`), which it prints as
// one tag. So each object gets both.
import { BaseRenderable, Renderable } from "@opentui/core";
import { QmlObject } from "opentui-qml";

const INSPECT = Symbol.for("nodejs.util.inspect.custom");
const ELEMENT = Symbol.for("react.element");

/** What names an object: its type, and its objectName or id. */
type Name = (object: any) => [type: string, name: string | undefined];

function describeAs(prototype: object, name: Name) {
  // What the element tag reads; a subclass or instance may still assign its own.
  const accessor = (key: string, part: 0 | 1): PropertyDescriptor => ({
    configurable: true,
    get() {
      return name(this)[part];
    },
    set(value) {
      Object.defineProperty(this, key, {
        value,
        writable: true,
        enumerable: true,
        configurable: true,
      });
    },
  });
  Object.defineProperties(prototype, {
    [INSPECT]: {
      configurable: true,
      value(this: object) {
        const [type, id] = name(this);
        return id ? `[${type} ${id}]` : `[${type}]`;
      },
    },
    type: accessor("type", 0),
    key: accessor("key", 1),
  });
}

/** Marks an instance for the `toEqual` diff; hidden from keys, equality and spreads. */
function markElement(object: object) {
  if (!Object.hasOwn(object, "$$typeof"))
    Object.defineProperty(object, "$$typeof", { value: ELEMENT });
}

/** Run `mark` on each instance, from a method its constructor calls. */
function onConstruction(prototype: any, method: string, mark: (object: any) => void) {
  const original = prototype[method];
  prototype[method] = function (this: object, ...args: unknown[]) {
    mark(this);
    return original.apply(this, args);
  };
}

describeAs(BaseRenderable.prototype, (object) => [object.constructor.name, object.id]);
onConstruction(Renderable.prototype, "setupYogaProperties", markElement);

describeAs((QmlObject as any).prototype, (object) => [
  object.typeName,
  object.peek("objectName") || object.id,
]);
onConstruction((QmlObject as any).prototype, "defineProperty", (object) => {
  markElement(object);
  // The engine and renderer every object leads to.
  for (const shared of [object.engine, object.engine.renderer]) {
    if (!shared || Object.hasOwn(shared, "$$typeof")) continue;
    describeAs(shared, () => [shared.constructor.name, undefined]);
    markElement(shared);
  }
});
