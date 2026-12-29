import * as NodeBuffer from "node:buffer";
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { PROVIDER_SEND_TURN_MAX_ATTACHMENTS } from "@hal-c2/contracts";

import { prepareComposerImageBytes, type ImageDecoder } from "../composerAttachments.ts";
import type { Store } from "../store.ts";
import { relativeTime } from "../theme.ts";
import type { PickRequest } from "./composerState.ts";
import { attachmentCount, EMPTY_DRAFT, holdsAnything, mergeDrafts, type Draft } from "./draft.ts";

// Prompts set aside for later (`composer.stash`). Every client of this device shares them, so
// none keeps a copy: each reads the folder when it needs the list, and changes one prompt only.

/** A prompt as it was set aside; its images' bytes are asked for by their place (`image`). */
export interface StashedPrompt {
  readonly id: string;
  readonly stashedAt: number;
  /** The MC that holds the draft's `stored` files. */
  readonly environmentId: string | null;
  readonly content: Omit<Draft, "images" | "editing">;
  readonly images: ReadonlyArray<{ readonly name: string; readonly mimeType: string }>;
}

export interface PromptStashStore {
  /** The prompts set aside by any client of this device, the newest first. */
  readonly list: () => ReadonlyArray<StashedPrompt>;
  /** Keeps all of a prompt or throws: no client ever lists one without its images. */
  readonly add: (prompt: Omit<StashedPrompt, "id">, images: ReadonlyArray<Uint8Array>) => void;
  readonly image: (id: string, at: number) => Uint8Array;
  readonly remove: (id: string) => void;
}

const PROMPT_FILE = "prompt.json";
/** When it was set aside, then what tells two of one moment apart: names sort by age. */
const ID = /^\d{15}-\d{6}-[0-9a-f]{8}$/;
let added = 0;

/**
 * A folder for each prompt. It is filled under a name no client lists and renamed once it is
 * whole, so another client has the prompt with its images or not at all, and what that client
 * saves or removes later cannot undo either.
 */
export function filePromptStash(
  dir: string,
  write: (path: string, data: string | Uint8Array) => void = (path, data) =>
    NodeFS.writeFileSync(path, data, { mode: 0o600 }),
): PromptStashStore {
  const load = (id: string): StashedPrompt[] => {
    try {
      const path = NodePath.join(dir, id, PROMPT_FILE);
      const prompt = JSON.parse(NodeFS.readFileSync(path, "utf8")) as StashedPrompt;
      return typeof prompt.content.text === "string" && Array.isArray(prompt.images)
        ? [{ ...prompt, id }]
        : [];
    } catch {
      // Restored or deleted by another client since the folder was read.
      return [];
    }
  };
  return {
    list: () => {
      let names: string[] = [];
      try {
        names = NodeFS.readdirSync(dir);
      } catch {
        // Nothing was ever stashed.
      }
      return names
        .filter((name) => ID.test(name))
        .sort()
        .toReversed()
        .flatMap(load);
    },
    add: (prompt, images) => {
      added += 1;
      const order = String(added % 1_000_000).padStart(6, "0");
      const id = `${String(prompt.stashedAt).padStart(15, "0")}-${order}-${NodeCrypto.randomBytes(4).toString("hex")}`;
      const unfinished = NodePath.join(dir, `.${id}`);
      NodeFS.mkdirSync(unfinished, { recursive: true, mode: 0o700 });
      try {
        images.forEach((bytes, at) => write(NodePath.join(unfinished, `image-${at}`), bytes));
        write(NodePath.join(unfinished, PROMPT_FILE), JSON.stringify(prompt));
        NodeFS.renameSync(unfinished, NodePath.join(dir, id));
      } catch (error) {
        NodeFS.rmSync(unfinished, { recursive: true, force: true });
        throw error;
      }
    },
    image: (id, at) => NodeFS.readFileSync(NodePath.join(dir, id, `image-${at}`)),
    remove: (id) => {
      if (!ID.test(id) || !NodeFS.existsSync(NodePath.join(dir, id))) return;
      // Out of the list first: no client finds it with half its images gone.
      const removed = NodePath.join(dir, `.${id}`);
      NodeFS.renameSync(NodePath.join(dir, id), removed);
      NodeFS.rmSync(removed, { recursive: true, force: true });
    },
  };
}

/** The desktop's limit: the oldest makes room for a new one. */
export const MAX_STASHED = 20;
const LISTED_CHARACTERS = 90;

/** A prompt on one line, or what it holds when it has no words. */
export function stashedLabel({ content, images }: StashedPrompt): string {
  const line = content.text.replace(/\s+/g, " ").trim();
  if (line !== "") {
    const characters = [...line];
    return characters.length > LISTED_CHARACTERS
      ? `${characters.slice(0, LISTED_CHARACTERS).join("")}…`
      : line;
  }
  const files = (content.files?.length ?? 0) + (content.stored?.length ?? 0);
  const count = images.length + files;
  if (count === 0) return "(quotes and context)";
  const kind = files === 0 ? "image" : images.length === 0 ? "file" : "attachment";
  return `(${count} ${kind}${count === 1 ? "" : "s"})`;
}

/** The prompt the stash takes from and gives to: the one open when the user asked. */
export interface StashPrompt {
  readonly draft: () => Draft;
  readonly set: (update: (draft: Draft) => Draft) => void;
  /** Keeps the draft from being sent or stashed until the returned call. */
  readonly hold: () => () => void;
  /** A Space page's prompt, which takes nothing of a thread's: no quotes, terminal or diff. */
  readonly page: boolean;
}

/** `composer.stash` and its list, for one client. */
export function createPromptStash(options: {
  readonly store: PromptStashStore;
  readonly status: Store["setStatus"];
  readonly pick: (request: PickRequest) => void;
  readonly nowMs: () => number;
  readonly environmentId: () => string | null;
  readonly decode?: ImageDecoder | undefined;
  /** The key that stashes, for the text that names it. */
  readonly key: () => string | null;
}) {
  const { store, status } = options;
  const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

  const restore = async (prompt: StashPrompt, id: string): Promise<void> => {
    const entry = store.list().find((candidate) => candidate.id === id);
    if (!entry) return status("That prompt is not in the stash any more.", "info");
    const { stored, files, contexts, citations } = entry.content;
    if (stored?.length && entry.environmentId !== options.environmentId())
      return status(
        "Stashed files belong to another environment: restore this prompt where its files are.",
        "error",
      );
    const threads = contexts?.every(({ kind }) => kind === "thread") ?? true;
    if (prompt.page && (stored?.length || citations?.length || !threads))
      return status(
        "A page's prompt takes files and threads, not what is quoted from one: restore this one in a thread.",
        "warning",
      );
    const count = entry.images.length + (stored?.length ?? 0) + (files?.length ?? 0);
    if (attachmentCount(prompt.draft()) + count > PROVIDER_SEND_TURN_MAX_ATTACHMENTS)
      return status(
        `You can attach up to ${PROVIDER_SEND_TURN_MAX_ATTACHMENTS} files: remove some first.`,
        "warning",
      );
    const release = prompt.hold();
    try {
      const read = await Promise.allSettled(
        entry.images.map(async ({ name, mimeType }, at) =>
          // Its own path: another "clipboard-image-1.png" may be in the draft.
          prepareComposerImageBytes(
            `${id}/${at}/${name}`,
            mimeType,
            store.image(id, at),
            options.decode,
          ),
        ),
      );
      const images = read.flatMap((image) => (image.status === "fulfilled" ? [image.value] : []));
      prompt.set((draft) =>
        mergeDrafts(draft, {
          ...entry.content,
          images,
          // Uploaded again: the MC let go of the first upload with the draft that held it.
          files: (files ?? []).map((file) => ({ ...file, id: NodeCrypto.randomUUID() })),
          citations: (citations ?? []).map((held) => ({ ...held, id: NodeCrypto.randomUUID() })),
        }),
      );
      // Gone from the stash even when an image could not be read: left there, restoring it again
      // would give the draft its words and files twice.
      store.remove(id);
      const lost = entry.images.filter((_, at) => read[at]!.status === "rejected");
      if (lost.length === 0) return status("Restored the stashed prompt.", "success");
      const names = lost.map(({ name }) => name).join(", ");
      status(`Restored the stashed prompt, but could not read ${names}.`, "warning");
    } catch (error) {
      status(`Restored the prompt, but it is still stashed too: ${errorText(error)}`, "error");
    } finally {
      release();
    }
  };

  /** Lists the stash; `restores` or deletes the prompt that is chosen. */
  const open = (prompt: StashPrompt, restores: boolean, track: (work: Promise<void>) => void) => {
    const stashed = store.list();
    if (stashed.length === 0) {
      const key = options.key();
      const how = key ? `Press ${key} with a prompt in the composer to stash it.` : "";
      return status(`Nothing stashed yet. ${how}`.trim(), "info");
    }
    options.pick({
      title: restores ? "Stashed prompts" : "Delete a stashed prompt",
      verbs: { enter: restores ? "restore" : "delete", escape: "cancel" },
      searchable: true,
      options: stashed.map((entry) => ({
        value: entry.id,
        label: stashedLabel(entry),
        description: relativeTime(new Date(entry.stashedAt).toISOString(), options.nowMs()),
      })),
      onChoose: (id) => {
        if (restores) return track(restore(prompt, id));
        try {
          store.remove(id);
          status("Deleted the stashed prompt.", "success");
        } catch (error) {
          status(`Could not delete this prompt: ${errorText(error)}`, "error");
        }
      },
    });
  };

  /** Sets the draft aside, all of it, and leaves an empty one; false when it holds nothing. */
  const stash = (prompt: StashPrompt): boolean => {
    const { images, editing: _editing, ...content } = prompt.draft();
    if (!holdsAnything({ ...content, images })) return false;
    try {
      store.add(
        {
          stashedAt: options.nowMs(),
          environmentId: options.environmentId(),
          content,
          images: images.map(({ upload }) => ({ name: upload.name, mimeType: upload.mimeType })),
        },
        images.map(({ upload }) =>
          NodeBuffer.Buffer.from(upload.dataUrl.slice(upload.dataUrl.indexOf(",") + 1), "base64"),
        ),
      );
    } catch (error) {
      status(`Could not stash this prompt: ${errorText(error)}`, "error");
      return true;
    }
    prompt.set(() => EMPTY_DRAFT);
    try {
      const over = store.list().slice(MAX_STASHED);
      for (const { id } of over) store.remove(id);
      if (over.length === 0) status("Stashed the prompt.", "success");
      else
        status(
          `Oldest stashed prompt discarded: the stash holds ${MAX_STASHED} prompts.`,
          "warning",
        );
    } catch (error) {
      status(
        `Stashed the prompt, but could not discard the oldest one: ${errorText(error)}`,
        "warning",
      );
    }
    return true;
  };

  return { stash, open };
}
