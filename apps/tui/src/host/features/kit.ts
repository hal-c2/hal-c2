import type { AssistantCitation, KnownComposerContextRecord } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import type { TuiClient } from "../../connection.ts";
import type { TuiProjectShell } from "../../orchestrationV2Adapter.ts";
import type { StatusKind, Store } from "../../store.ts";
import type { MachineList } from "../sections/shared.ts";
import type { AskSpec } from "../askState.ts";
import type { PickRequest, PickUpdate } from "../composerState.ts";
import type { CopiedImages } from "../copiedImages.ts";
import type { DraftCitation } from "../draft.ts";
import type { HostPlugin } from "../hostPlugins.ts";
import type { TuiMode } from "../layoutState.ts";
import type { MachineFacts } from "../machineFacts.ts";
import type { PaletteCommand } from "../paletteState.ts";
import type { TuiSettingsExtraGroup } from "../settingsState.ts";
import type { ActionRun } from "../terminalState.ts";
import type { DiffReview } from "../threadView.ts";
import { type KeyNameOf } from "../../keymap.ts";

/** The open thread's workspace: its worktree, else the project root. */
export interface FeatureWorkspace {
  readonly threadId: string;
  readonly projectId: string | null;
  /** The project is this MC's own, not another machine's in the cluster. */
  readonly home: boolean;
  /** The thread works in a worktree, not the project's own folder. */
  readonly worktree: boolean;
  readonly cwd: string;
}

/**
 * What a feature area gets from the host: the client and store, the picker
 * (`menu`) and the one-line question (`ask`) to talk to the user with, and the
 * status line. Features hold no UI of their own.
 */
export interface FeatureKit {
  readonly client: TuiClient;
  readonly store: Store;
  /** This machine and the rest of its cluster, followed as they come and go. */
  readonly machines: MachineList;
  /** What each machine's MC says of itself: a thread's own machine decides what it can do. */
  readonly facts: MachineFacts;
  /** The plugin that serves the open thread's pull requests, when its machine has it off. */
  readonly hostPluginOff: () => HostPlugin | null;
  /** The connection to this environment is lost: what it would have to do is refused here. */
  readonly offline: () => boolean;
  /** The MC that has the project keeps its pin and archive. */
  readonly keepsOrganization: (project: TuiProjectShell) => boolean;
  readonly state: PropertyMap;
  readonly mode: () => TuiMode;
  readonly setMode: (mode: TuiMode) => void;
  /** Open a picker; the returned function replaces its options while it is still open. */
  readonly menu: (spec: PickRequest) => PickUpdate;
  readonly closeMenu: (title?: string) => void;
  /** The cells a `menu` option's label holds before it is clipped. */
  readonly textWidth: () => number;
  readonly ask: (spec: AskSpec) => void;
  readonly status: (text: string, kind?: StatusKind) => void;
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName: KeyNameOf;
  /** keymap.json as it stands, over every layer: a rebind changes it in place. */
  readonly keymapOverrides: Record<string, unknown>;
  /** A new try takes back the error `key`'s last one left; the result says why this one failed. */
  readonly attempt: (key: string) => (error: string) => void;
  /** Put text on the clipboard; false when the terminal cannot. */
  readonly copy: (text: string) => boolean;
  /** Put a message's images on the clipboard, for a prompt to take back; false as `copy` is. */
  readonly copyImages: CopiedImages["copyImages"];
  readonly workspace: () => FeatureWorkspace | null;
  /** The open terminal's screen as text, or null with none open. */
  readonly terminalText: () => string | null;
  /** Follow the project actions run in a terminal, however the user ran them. */
  readonly onActionRun: (listener: (run: ActionRun) => void) => void;
  /** Attach a context record (terminal output, a diff note) to the open thread's prompt. */
  readonly addContext: (record: KnownComposerContextRecord) => "answer" | "prompt" | false;
  /** Quote a part of a reply in the open thread's prompt; false without a thread. */
  readonly addCitation: (citation: AssistantCitation) => boolean;
  /** What the open thread's prompt quotes. */
  readonly citations: () => ReadonlyArray<DraftCitation>;
  /** Set (or with "" clear) the comment on a quote. */
  readonly commentCitation: (id: string, comment: string) => void;
  /** Open the diff viewer on a diff that is not one of the thread's checkpoints. */
  readonly showDiff: (review: DiffReview) => void;
  /** The host's clock (tests pin it). */
  readonly nowMs: () => number;
  /** Run `run` after `ms`, returning its cancel (tests fire it by hand). */
  readonly after: (ms: number, run: () => void) => () => void;
  /** Run another host action (a palette command, a chord's action). */
  readonly dispatch: (action: string, payload?: unknown) => boolean;
  /** Keep a request in `host.settled()` until it lands. */
  readonly track: <T>(promise: Promise<T>) => Promise<T>;
  /** The palette's entries changed. */
  readonly commandsChanged: () => void;
  /** A settings group this feature lists changed. */
  readonly settingsChanged: () => void;
}

export interface Feature {
  readonly commands?: () => ReadonlyArray<PaletteCommand>;
  /** Groups for the settings page (never an empty one). */
  readonly settingsGroups?: () => ReadonlyArray<TuiSettingsExtraGroup>;
  /** True when the action was this feature's. */
  readonly dispatch: (action: string, payload: unknown) => boolean;
  /** The store changed (shell, selection, detail). */
  readonly sync?: () => void;
  readonly dispose?: () => void;
}

export const payloadField = (payload: unknown, name: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[name]
    : undefined;

export const errorText = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);
