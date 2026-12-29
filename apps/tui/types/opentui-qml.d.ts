// The slice of opentui-qml's API the TUI uses. opentui-qml ships TypeScript
// source that does not compile under this repo's stricter flags
// (exactOptionalPropertyTypes, erasableSyntaxOnly, untyped solid-js), so
// tsconfig `paths` points here instead of at that source. Extend it as you
// use more; delete it once opentui-qml ships declarations.
import type { CliRenderer, CliRendererConfig, Renderable } from "@opentui/core";

export interface PropertyMap {
  set(key: string, value: unknown): void;
  insert(key: string, value: unknown): void;
  get(key: string): unknown;
  value(key: string): unknown;
  contains(key: string): boolean;
  clear(key: string): void;
  keys(): string[];
  toJSON(): Record<string, unknown>;
  readonly [key: string]: unknown;
}

export function createPropertyMap(initial?: Record<string, unknown>): PropertyMap;
export function createStore<T extends object>(initial: T): T;
/** The object behind a store's proxy, whose reads are not tracked; any other value as it is. */
export function unwrapStore<T>(value: T): T;
/** solid-js's reactive root and computation, as opentui-qml re-exports them. */
export function createSignal<T>(
  value: T,
  options?: { equals?: false | ((previous: T, next: T) => boolean) },
): [get: () => T, set: (next: (previous: T) => T) => void];
export function untrack<T>(fn: () => T): T;
export function createRoot<T>(fn: (dispose: () => void) => T): T;
export function createComputed(fn: () => void): void;

export interface QmlObject {
  readonly typeName: string;
  readonly children: QmlObject[];
  readonly parent: QmlObject | null;
  readonly proxy: any;
  readonly isDestroyed: boolean;
  readonly component: { readonly ids: Map<string, QmlObject> };
  get(name: string): unknown;
  /** Read without tracking (outside bindings). */
  peek(name: string): unknown;
  set(name: string, value: unknown): void;
  hasProperty(name: string): boolean;
  /** Run one of its functions (`function ask(environment) { … }`). */
  call(name: string, ...args: unknown[]): unknown;
  emit(signal: string, ...args: unknown[]): void;
  destroy(): void;
}

/** The class behind every QML object (tests patch its prototype). */
export const QmlObject: { readonly prototype: QmlObject };

export interface QmlEngine {
  readonly renderer: CliRenderer;
  readonly isDestroyed: boolean;
  /** Drop a file's cached document so the next load reads it from disk. */
  invalidate(path?: string): unknown[];
  /** Read and parse a `.qml` file (cached); throws on a syntax error. */
  loadFile(path: string): Promise<QmlComponent>;
  /** Parse a document from text (not cached); throws on a syntax error. */
  loadSource(source: string, filename?: string): QmlComponent;
  /**
   * Build a document's root under `parent`; `initialProperties` are set before its
   * bindings run. Throws what failed, leaving nothing half built.
   */
  instantiate(
    def: QmlObjectDefinition,
    options: {
      component: QmlComponent;
      parent?: QmlObject | null;
      initialProperties?: Record<string, unknown> | null;
    },
  ): QmlObject;
  reportError(error: unknown, context?: string): void;
  /** The registered type of that name (`Text`), which `types` may extend and replace. */
  getType(name: string): QmlTypeFactory | undefined;
  destroy(): void;
}

/** A native QML type: a class the engine makes its objects from. */
export type QmlTypeFactory = new (engine: QmlEngine, typeName: string) => QmlObject;

/** A `delegate` or `Component {}`, ready to make objects from. */
export interface ComponentObject extends QmlObject {
  createInstance(options: {
    parent: QmlObject;
    index?: number;
    contextProperties?: Record<string, unknown>;
  }): QmlObject | null;
}
export function toComponentObject(value: unknown): ComponentObject | null;
export interface ModelEntry {
  readonly modelData: unknown;
}
/** A `model` (a count, an array, a ListModel) as one entry per row; reads are tracked. */
export function resolveModel(model: unknown): ModelEntry[];

/** The built-in `Repeater`, for a type that changes how its instances are kept. */
// Merged with the interface below, so a subclass sees what it inherits from QmlObject.
// oxlint-disable-next-line typescript/no-unsafe-declaration-merging
export declare class Repeater {
  constructor(engine: QmlEngine, typeName: string);
  get instances(): readonly QmlObject[];
  protected onCompleted(): void;
}
export interface Repeater extends QmlObject {
  trackParent(): QmlObject | null;
  defineMethod(name: string, method: (...args: any[]) => unknown): void;
  /** Run `fn` now and again when what it read changes. */
  watch(fn: () => void): () => void;
  /** Set a property, a read-only one too. */
  write(name: string, value: unknown): void;
}

/** The class of every visual type; it makes its renderable while it is constructed. */
// Merged like Repeater.
// oxlint-disable-next-line typescript/no-unsafe-declaration-merging
export declare class Item {
  constructor(engine: QmlEngine, typeName: string);
  protected createRenderable(engine: QmlEngine, typeName: string): Renderable;
}
export interface Item extends QmlObject {
  readonly renderable: Renderable;
  defineProperty(
    name: string,
    options: { type: "var"; value?: unknown; onChange?: (value: unknown) => void },
  ): void;
  defineMethod(name: string, method: (...args: any[]) => unknown): void;
}

/** An engine with the built-in and OpenTUI types; it needs a renderer only to make objects. */
export function createQmlEngine(): QmlEngine;

/** A parsed QML document. */
export interface QmlComponent {
  readonly filename?: string;
  readonly document: { readonly root: QmlObjectDefinition };
}

/** An object as parsed: its type and members (`property var plugin`, bindings, children). */
export interface QmlObjectDefinition {
  readonly name: string;
  readonly members: ReadonlyArray<{ readonly type: string; readonly name?: string }>;
}

/** Whether a document's root is a `Plugin`. */
export function isPluginDocument(component: QmlComponent): boolean;

export interface PluginInfo {
  readonly id: string;
  readonly order: number;
  readonly kind: "ts" | "qml";
  readonly file?: string;
}

export function listPlugins(engine: QmlEngine): PluginInfo[];
export function unregisterPlugin(engine: QmlEngine, id: string): boolean;
/** Register a plugin spec or load a QML plugin file; failures reach `onError`. */
export function addPlugin(engine: QmlEngine, plugin: object | string): Promise<void>;
export function parseQml(source: string, filename?: string): unknown;
export class QmlSyntaxError extends Error {}

export interface RunQmlOptions {
  renderer?: CliRenderer;
  rendererConfig?: CliRendererConfig;
  context?: Record<string, unknown>;
  plugins?: unknown[];
  pluginDirs?: string[];
  keymap?: Record<string, unknown>;
  basePath?: string;
  importPaths?: string[];
  singletons?: Record<string, unknown>;
  /** Native types, registered after OpenTUI's and replacing those of the same name. */
  types?: Readonly<Record<string, QmlTypeFactory>>;
  onWarning?: (message: string) => void;
  onError?: (error: unknown, context?: string) => void;
}

export interface QmlApp {
  engine: QmlEngine;
  root: QmlObject;
  renderer: CliRenderer;
  destroy(): void;
}

export interface RunShellOptions extends RunQmlOptions {
  appId: string;
  defaultShell: string;
  modules?: Record<string, string>;
  configDir?: string;
  userShell?: string;
  watch?: boolean;
  errorOverlay?: boolean;
}

export interface ShellApp extends QmlApp {
  reload(): Promise<void>;
  readonly usingUserShell: boolean;
  readonly userShellPath: string;
  readonly configDir: string;
  readonly lastError: Error | null;
  readonly generation: number;
  on(event: "generation", cb: (generation: number) => void): () => void;
  on(event: "error", cb: (error: Error) => void): () => void;
}

export function runShell(options: RunShellOptions): Promise<ShellApp>;
