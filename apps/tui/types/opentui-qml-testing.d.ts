// See opentui-qml.d.ts: the slice of `opentui-qml/testing` the TUI uses.
import type { CapturedFrame, CliRenderer } from "@opentui/core";
import type { KeyInput } from "@opentui/core/testing";
import type { QmlApp, QmlEngine, QmlObject, RunQmlOptions } from "opentui-qml";

export interface KeyModifiers {
  shift?: boolean;
  ctrl?: boolean;
  meta?: boolean;
  super?: boolean;
  hyper?: boolean;
}

export interface TestQmlOptions extends Omit<RunQmlOptions, "renderer" | "rendererConfig"> {
  width?: number;
  height?: number;
  filename?: string;
  render?: boolean;
  /** Runs QML timers and `Qt.callLater`, in place of the app's own manual one. */
  scheduler?: {
    setTimeout(run: () => void, ms: number): unknown;
    clearTimeout(id: unknown): void;
    setInterval(run: () => void, ms: number): unknown;
    clearInterval(id: unknown): void;
  };
  /** Test renderer options (e.g. `kittyKeyboard` to tell Shift+Enter from Enter). */
  renderer?: {
    kittyKeyboard?: boolean;
    otherModifiersMode?: boolean;
    /** Where the frames go: with `bufferedOutput: "stdout"`, the bytes a terminal would get. */
    stdout?: NodeJS.WritableStream;
    bufferedOutput?: "stdout" | "memory";
  };
}

export interface QmlTestApp {
  app: QmlApp;
  engine: QmlEngine;
  root: QmlObject;
  proxy: any;
  /** The underlying test renderer (span capture for colour asserts). */
  setup: { captureSpans(): CapturedFrame };
  /** Raw stdin: `pressKeys(["\x1b]11;..."])` writes the bytes as the terminal would. */
  mockInput: { pressKeys(keys: KeyInput[], delayMs?: number): Promise<void> };
  renderer: CliRenderer;
  warnings: string[];
  errors: unknown[];
  renderer: {
    keyInput: {
      processPaste(bytes: Uint8Array, metadata?: { mimeType?: string }): void;
    };
  };
  renderOnce(): Promise<void>;
  captureCharFrame(): string;
  snapshot(): Promise<string>;
  pressKey(key: KeyInput, modifiers?: KeyModifiers): Promise<void>;
  typeText(text: string): Promise<void>;
  pressEnter(modifiers?: KeyModifiers): Promise<void>;
  pressEscape(modifiers?: KeyModifiers): Promise<void>;
  pressTab(modifiers?: KeyModifiers): Promise<void>;
  pressArrow(direction: "up" | "down" | "left" | "right", modifiers?: KeyModifiers): Promise<void>;
  paste(text: string): Promise<void>;
  click(x: number, y: number): Promise<void>;
  /** Raw mouse driver (right-click, press/hold/release); call renderOnce() after. */
  mockMouse: ReturnType<typeof import("@opentui/core/testing").createMockMouse>;
  resize(width: number, height: number): Promise<void>;
  advance(ms: number): Promise<void>;
  destroy(): void;
}

export function testQml(
  source: string | { file: string },
  options?: TestQmlOptions,
): Promise<QmlTestApp>;
